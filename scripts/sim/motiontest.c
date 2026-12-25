// 공식 모션 페이지를 OP2 MuJoCo 모델에서 재생하는 시험.
//
//   motiontest <scene.xml> <motion_4096.bin> <start> <page> [page ...] [옵션]
//     start : stand  — 직립(모든 관절 2048)에서 시작
//             prone  — 엎드린 자세에서 시작(얼굴이 바닥)
//             supine — 누운 자세에서 시작(등이 바닥)
//     옵션  : --pose <page>   prone/supine 일 때 관절 자세를 이 페이지의 첫 스텝으로(기본 9 walkready)
//             --trace         0.25초마다 상태를 찍는다
//             --kp-scale <x>  위치 게인 배율(민감도 확인용)
//             --force <N·m>   토크 한계 덮어쓰기(민감도 확인용)
//             --joint-friction <N·m>  모든 관절의 마른 마찰 덮어쓰기(식별 전 값이라 범위를 훑는다)
//             --fine-from <t> 이 시각부터 40 ms 마다 찍는다(--trace 와 함께)
//             --seed <n>      모델 값을 흔든다(마찰·영점·질량·게인·감쇠·토크). 같은 n 은 같은 결과
//             --perturb <글자> 흔들 요인만 고른다: f 마찰, o 영점, m 질량, g 게인, d 감쇠, t 토크 (기본 전부)
//             --offset-deg <x> 영점 오차의 범위 ±x° (기본 2.9)
//             --fuzz <초>     마구잡이 목표를 넣어 수치 안정성만 본다(페이지 없이)
//             --dt <초>       시뮬 시간 간격 덮어쓰기(기본은 모델의 0.002)
//             --golden        Rust 이식본 대조용 값을 GOLD 줄로 찍는다(틱 수·목표값 해시·판정 지표)
//             --scan          물리 없이 자세만 넣어 몸 부위 쌍별 최소 거리를 잰다(PAIR 줄 출력)
//
// 재생 로직은 로봇 펌웨어의 Action::Process() 를 그대로 옮긴 것이다
// (Framework/src/motion/modules/Action.cpp, 8 ms 주기, 정수 연산 포함).
// 페이지의 slope 로 정해지는 P 게인((256 >> (slope>>4)) << 2, 기본 32)은 위치 게인 배율로 반영한다.
// 빌드 방법은 models/op2/README.md.
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <mujoco/mujoco.h>

enum { NJ = 21, MAXSTEP = 7, PAGE_BYTES = 512 };
enum { SPEED_BASE_SCHEDULE = 0, TIME_BASE_SCHEDULE = 0x0a, INVALID_BIT = 0x4000 };
enum { PRE_SECTION, MAIN_SECTION, POST_SECTION, PAUSE_SECTION };
enum { ZERO_FINISH, NONE_ZERO_FINISH };

typedef struct {
  char name[14];
  unsigned char repeat, schedule, stepnum, speed, accel, next, exit_;
  unsigned char slope[31];
  unsigned short position[MAXSTEP][31];
  unsigned char pause[MAXSTEP], time[MAXSTEP];
} Page;

static unsigned char g_bin[256 * PAGE_BYTES];

static int load_page(int index, Page* p) {
  memset(p, 0, sizeof *p);
  if (index < 0 || index >= 256) return 0;      // 파일 밖.
  const unsigned char* b = g_bin + index * PAGE_BYTES;
  unsigned char sum = 0;
  for (int i = 0; i < PAGE_BYTES; i++) sum += b[i];
  if (sum != 0xff) return 0;                    // 펌웨어는 체크섬이 틀리면 빈 페이지로 만든다.
  memcpy(p->name, b, 13);
  p->repeat = b[15]; p->schedule = b[16]; p->stepnum = b[20]; p->speed = b[22];
  p->accel = b[24]; p->next = b[25]; p->exit_ = b[26];
  memcpy(p->slope, b + 32, 31);
  for (int s = 0; s < MAXSTEP; s++) {
    const unsigned char* st = b + 64 + s * 64;
    for (int j = 0; j < 31; j++) p->position[s][j] = (unsigned short)(st[2*j] | (st[2*j+1] << 8));
    p->pause[s] = st[62]; p->time[s] = st[63];
  }
  return 1;
}

// ── Action::Process() 이식 ─────────────────────────────────────────────────────
typedef struct {
  Page play, next;
  int playing, first, finished, index, stepCount;
  unsigned short start[NJ], target[NJ];
  short moving[NJ], mainAngle[NJ], accelAngle[NJ], mainSpeed[NJ], lastOut[NJ], goalSpeed[NJ];
  unsigned char finishType[NJ];
  unsigned short unitCount, unitNum, pauseTime, unitTotal, accelStep;
  unsigned char section, repeatCount;
  unsigned short nextPage;
  unsigned short value[NJ];        // m_Joint 의 목표값(원시 0..4095)
  int pgain[NJ];
} Action;

// 재생할 수 있는 페이지인가. 스텝 수 7 초과와 속도 0 은 펌웨어에서 정의되지 않은 동작
// (배열 밖 읽기, 0 나누기)이라 받지 않는다. Rust 재생기(action_player.rs)와 같은 규칙.
static int playable(const Page* p) {
  return p->repeat != 0 && p->stepnum != 0 && p->stepnum <= 7 && p->speed != 0;
}

// JointData::SetValue: 내보내는 값은 0..4095 로 잘린다.
static unsigned short set_value(int v) {
  if (v < 0) return 0;
  if (v >= 4095) return 4095;
  return (unsigned short)v;
}

static int action_start(Action* a, int index) {
  if (index < 1 || a->playing) return 0;        // 펌웨어: 0번 쪽과 재생 중 시작은 거부.
  Page p;
  if (!load_page(index, &p) || !playable(&p)) return 0;
  a->play = p;
  a->index = index; a->first = 1; a->playing = 1;
  return 1;
}

static void action_process(Action* a) {
  if (!a->playing) return;
  if (a->first) {
    a->first = 0; a->finished = 0;
    a->unitCount = 0; a->unitNum = 0; a->pauseTime = 0;
    a->section = PAUSE_SECTION; a->stepCount = 0;
    a->repeatCount = a->play.repeat; a->nextPage = 0;
    for (int id = 1; id < NJ; id++) {
      a->target[id] = a->value[id];             // MotionStatus::m_CurrentJoints
      a->lastOut[id] = 0; a->moving[id] = 0; a->goalSpeed[id] = 0;
    }
  }

  if (a->unitCount < a->unitNum) {
    a->unitCount++;
    if (a->section != PAUSE_SECTION) {
      for (int id = 1; id < NJ; id++) {
        if (a->moving[id] == 0) {
          a->value[id] = set_value(a->start[id]);
        } else if (a->section == PRE_SECTION) {
          short n = (short)(((long)(a->mainSpeed[id] - a->lastOut[id]) * a->unitCount) / a->unitNum);
          a->goalSpeed[id] = (short)(a->lastOut[id] + n);
          a->accelAngle[id] = (short)((((long)(a->lastOut[id] + (n >> 1)) * a->unitCount * 144) / 15) >> 9);
          a->value[id] = set_value(a->start[id] + a->accelAngle[id]);
        } else if (a->section == MAIN_SECTION) {
          a->value[id] = set_value(a->start[id] + (short)(((long)a->mainAngle[id] * a->unitCount) / a->unitNum));
          a->goalSpeed[id] = a->mainSpeed[id];
        } else {                                  // POST_SECTION
          if (a->unitCount == (a->unitNum - 1)) {
            a->value[id] = set_value(a->target[id]);
          } else if (a->finishType[id] == ZERO_FINISH) {
            short n = (short)(((long)(0 - a->lastOut[id]) * a->unitCount) / a->unitNum);
            a->goalSpeed[id] = (short)(a->lastOut[id] + n);
            a->value[id] = set_value(a->start[id] +
                (short)((((long)(a->lastOut[id] + (n >> 1)) * a->unitCount * 144) / 15) >> 9));
          } else {
            a->value[id] = set_value(a->start[id] + (short)(((long)a->mainAngle[id] * a->unitCount) / a->unitNum));
            a->goalSpeed[id] = a->mainSpeed[id];
          }
        }
        a->pgain[id] = (256 >> (a->play.slope[id] >> 4)) << 2;
      }
    }
    return;
  }

  a->unitCount = 0;
  for (int id = 1; id < NJ; id++) { a->start[id] = a->value[id]; a->lastOut[id] = a->goalSpeed[id]; }

  if (a->section == PRE_SECTION) {
    a->section = MAIN_SECTION;
    a->unitNum = (unsigned short)(a->unitTotal - (a->accelStep << 1));
    for (int id = 1; id < NJ; id++) {
      if (a->finishType[id] == NONE_ZERO_FINISH) {
        if ((a->unitTotal - a->accelStep) == 0) a->mainAngle[id] = 0;
        else a->mainAngle[id] = (short)((((long)(a->moving[id] - a->accelAngle[id])) * a->unitNum) / (a->unitTotal - a->accelStep));
      } else {
        a->mainAngle[id] = (short)(a->moving[id] - a->accelAngle[id] -
            (short)((((long)a->mainSpeed[id] * a->accelStep * 12) / 5) >> 8));
      }
    }
  } else if (a->section == MAIN_SECTION) {
    a->section = POST_SECTION;
    a->unitNum = a->accelStep;
    for (int id = 1; id < NJ; id++)
      a->mainAngle[id] = (short)(a->moving[id] - a->mainAngle[id] - a->accelAngle[id]);
  } else if (a->section == POST_SECTION) {
    if (a->pauseTime) { a->section = PAUSE_SECTION; a->unitNum = a->pauseTime; }
    else a->section = PRE_SECTION;
  } else {                                        // PAUSE_SECTION
    a->section = PRE_SECTION;
    for (int id = 1; id < NJ; id++) a->lastOut[id] = 0;
  }

  if (a->section != PRE_SECTION) return;
  if (a->finished) { a->playing = 0; return; }

  a->stepCount++;
  if (a->stepCount > a->play.stepnum) {
    a->play = a->next;
    if (a->index != a->nextPage) a->repeatCount = a->play.repeat;
    a->stepCount = 1;
    a->index = a->nextPage;
  }
  if (a->stepCount == a->play.stepnum) {
    a->repeatCount--;
    a->nextPage = a->repeatCount > 0 ? (unsigned short)a->index : a->play.next;
    if (a->nextPage == 0) a->finished = 1;
    else {
      if (a->index != a->nextPage) load_page(a->nextPage, &a->next);
      else a->next = a->play;
      if (!playable(&a->next)) a->finished = 1;
    }
  }

  int s = a->stepCount - 1;
  a->pauseTime = (unsigned short)((((unsigned short)a->play.pause[s]) << 5) / a->play.speed);
  unsigned short maxSpeed = (unsigned short)(((unsigned short)a->play.time[s] * (unsigned short)a->play.speed) >> 5);
  if (maxSpeed == 0) maxSpeed = 1;
  unsigned short maxAngle = 0;

  for (int id = 1; id < NJ; id++) {
    a->accelAngle[id] = 0;
    unsigned short cur = (a->play.position[s][id] & INVALID_BIT) ? a->target[id] : a->play.position[s][id];
    a->start[id] = a->target[id];
    unsigned short prev = a->target[id];
    a->target[id] = cur;
    a->moving[id] = (short)(a->target[id] - a->start[id]);

    unsigned short nxt;
    if (a->stepCount == a->play.stepnum) {
      if (a->finished) nxt = cur;
      else nxt = (a->next.position[0][id] & INVALID_BIT) ? cur : a->next.position[0][id];
    } else {
      nxt = (a->play.position[s + 1][id] & INVALID_BIT) ? cur : a->play.position[s + 1][id];
    }
    int same = (prev < cur && cur < nxt) || (prev > cur && cur > nxt);
    a->finishType[id] = (!same || a->pauseTime || a->finished) ? ZERO_FINISH : NONE_ZERO_FINISH;

    if (a->play.schedule == SPEED_BASE_SCHEDULE) {   // 펌웨어: 0 일 때만. 그 밖의 값은 최대각 0 으로 남는다.
      unsigned short t = (unsigned short)(a->moving[id] < 0 ? -a->moving[id] : a->moving[id]);
      if (t > maxAngle) maxAngle = t;
    }
  }

  if (a->play.schedule == TIME_BASE_SCHEDULE) a->unitTotal = maxSpeed;
  else a->unitTotal = (unsigned short)((maxAngle * 40) / (maxSpeed * 3));

  a->accelStep = a->play.accel;
  if (a->unitTotal <= (a->accelStep << 1)) {
    if (a->unitTotal == 0) a->accelStep = 0;
    else {
      a->accelStep = (unsigned short)((a->unitTotal - 1) >> 1);
      if (a->accelStep == 0) a->unitTotal = 0;
    }
  }

  unsigned long total = ((unsigned long)a->unitTotal) << 1;
  unsigned long pre = ((unsigned long)a->accelStep) << 1;
  unsigned long mainT = total - pre;
  long div1 = (long)(pre + (mainT << 1)), div2 = (long)(mainT << 1);
  if (div1 == 0) div1 = 1;
  if (div2 == 0) div2 = 1;
  for (int id = 1; id < NJ; id++) {
    long startSpeed = (long)a->lastOut[id] * (long)pre;
    long movingScaled = (((long)a->moving[id]) * 2560L) / 12;
    // 펌웨어는 short 로 먼저 줄인 뒤 ±1023 으로 자른다(순서가 바뀌면 큰 값에서 부호가 달라진다).
    short v = (short)((movingScaled - startSpeed) / (a->finishType[id] == ZERO_FINISH ? div2 : div1));
    if (v > 1023) v = 1023;
    if (v < -1023) v = -1023;
    a->mainSpeed[id] = v;
  }
  a->unitNum = a->accelStep;
}

// ── 시뮬레이션 ────────────────────────────────────────────────────────────────
static double raw2rad(unsigned short raw) { return ((double)raw - 2048.0) * M_PI / 2048.0; }

static double tilt_deg(const mjData* d, int body) {
  double c = d->xmat[9 * body + 8];
  if (c > 1) c = 1;
  if (c < -1) c = -1;
  return acos(c) * 180.0 / M_PI;
}

typedef struct {
  double maxTilt, maxTau, satTime, time; long clipped, ticks; double minZ;
  double maxErr; int maxErrJoint;            // 목표-실제 관절각 차이의 최대(rad)와 그 관절 ID
} Stats;

// --seed: 모델 값을 실제 로봇에서 있을 법한 범위로 흔든다(결정적 난수).
//   바닥 마찰 ×0.5~1.0, 관절 영점 ±2.9°, 링크 질량 ×0.9~1.1, 위치 게인 ×0.8~1.25,
//   감쇠 ×0.8~1.25, 토크 한계 ×0.92~1.0(배터리가 내려간 쪽). 마찰과 ±2.9° 는 OP3 축구 논문의 것, 나머지는 어림.
static unsigned long long g_rng;
static double g_offset[NJ];                  // 관절 영점 오차(rad) — 목표에 더해진다.
static double rnd(double lo, double hi) {
  g_rng = g_rng * 6364136223846793005ULL + 1442695040888963407ULL;
  return lo + (hi - lo) * (double)((g_rng >> 11) & ((1ULL << 53) - 1)) / (double)(1ULL << 53);
}

static double g_kp0[NJ], g_kpScale = 1.0, g_fineFrom = 1e9;

// --scan: 물리를 돌리지 않고 목표 관절각을 그대로 자세로 넣어, 몸 부위 쌍별 최소 거리를 잰다.
// 음수는 볼록 껍질끼리 겹친 깊이다. 공식 모션은 실제 로봇에서 몸이 걸리지 않는 동작이므로,
// 여기서 겹치는 쌍은 "껍질이 실제보다 부풀었거나 실제로 스치는" 쌍이다.
enum { MAXB = 32 };
static int g_scan = 0, g_curPage = 0;
static double g_minDist[MAXB][MAXB];
static int g_minPage[MAXB][MAXB];

static void scan_pose(const mjModel* m, mjData* d, const Action* a) {
  mj_resetData(m, d);
  d->qpos[2] = 1.0;                                // 바닥에서 띄운다.
  for (int id = 1; id < NJ; id++) {
    int act = id - 1, jnt = m->actuator_trnid[2 * act];
    double q = raw2rad(a->value[id]);
    double lo = m->actuator_ctrlrange[2*act], hi = m->actuator_ctrlrange[2*act+1];
    d->qpos[m->jnt_qposadr[jnt]] = q < lo ? lo : (q > hi ? hi : q);
  }
  mj_forward(m, d);
  for (int i = 0; i < d->ncon; i++) {
    int b1 = m->geom_bodyid[d->contact[i].geom[0]], b2 = m->geom_bodyid[d->contact[i].geom[1]];
    if (b1 == 0 || b2 == 0) continue;
    if (b1 > b2) { int t = b1; b1 = b2; b2 = t; }
    if (d->contact[i].dist < g_minDist[b1][b2]) { g_minDist[b1][b2] = d->contact[i].dist; g_minPage[b1][b2] = g_curPage; }
  }
}

// 한 틱(8 ms): 목표를 넣고 시뮬 스텝을 굴린다.
static void tick(const mjModel* m, mjData* d, const Action* a, int torso, Stats* st, int trace) {
  if (g_scan) { scan_pose(m, d, a); st->ticks++; st->time += 0.008; return; }
  int clippedNow = 0;
  for (int id = 1; id < NJ; id++) {
    int act = id - 1;
    double q = raw2rad(a->value[id]) + g_offset[id];
    double lo = m->actuator_ctrlrange[2*act], hi = m->actuator_ctrlrange[2*act+1];
    if (q < lo) { q = lo; clippedNow = 1; }
    if (q > hi) { q = hi; clippedNow = 1; }
    d->ctrl[act] = q;
    double kp = g_kp0[id] * g_kpScale * (a->pgain[id] / 32.0);
    ((mjModel*)m)->actuator_gainprm[mjNGAIN * act] = kp;
    ((mjModel*)m)->actuator_biasprm[mjNBIAS * act + 1] = -kp;
  }
  st->clipped += clippedNow;
  st->ticks++;
  int sub = (int)lround(0.008 / m->opt.timestep);
  for (int i = 0; i < sub; i++) {
    mj_step(m, d);
    double tl = tilt_deg(d, torso), mx = 0;
    int sat = 0;
    for (int act = 0; act < m->nu; act++) {
      double f = fabs(d->actuator_force[act]);
      if (f > mx) mx = f;
      if (f > 0.999 * m->actuator_forcerange[2*act+1]) sat = 1;
    }
    if (tl > st->maxTilt) st->maxTilt = tl;
    if (mx > st->maxTau) st->maxTau = mx;
    if (sat) st->satTime += m->opt.timestep;
    for (int act = 0; act < m->nu; act++) {
      double e = fabs(d->ctrl[act] - d->qpos[m->jnt_qposadr[m->actuator_trnid[2 * act]]]);
      if (e > st->maxErr) { st->maxErr = e; st->maxErrJoint = act + 1; }
    }
    if (d->xpos[3*torso+2] < st->minZ) st->minZ = d->xpos[3*torso+2];
    st->time += m->opt.timestep;
  }
  if (trace && (st->ticks % 31 == 0 || (d->time >= g_fineFrom && st->ticks % 5 == 0))) {
    // 몸통 피치 각속도(전방 +)와 무릎·발목 목표-실제 오차(도)를 같이 찍는다.
    int kn = m->actuator_trnid[2 * 12], an = m->actuator_trnid[2 * 14], hp = m->actuator_trnid[2 * 10];
    printf("    t=%6.2f z=%.3f tilt=%6.1f° vz=%+.2f ncon=%2d | err hip %+5.1f knee %+5.1f ank %+5.1f | tau hip %+.2f knee %+.2f ank %+.2f\n",
           d->time, d->xpos[3*torso+2], tilt_deg(d, torso), d->qvel[2], (int)d->ncon,
           (d->ctrl[10] - d->qpos[m->jnt_qposadr[hp]]) * 57.3, (d->ctrl[12] - d->qpos[m->jnt_qposadr[kn]]) * 57.3,
           (d->ctrl[14] - d->qpos[m->jnt_qposadr[an]]) * 57.3,
           d->actuator_force[10], d->actuator_force[12], d->actuator_force[14]);
  }
}

int main(int argc, char** argv) {
  if (argc < 4) { fprintf(stderr, "usage: motiontest scene.xml motion.bin stand|prone|supine [page...] [options]\n(옵션은 이 파일 머리의 설명 참고)\n"); return 2; }
  int trace = 0, posePage = 9, pages[64], npages = 0;
  double forceOverride = 0, jointFriction = -1;
  unsigned long long seed = 0;
  const char* perturb = "fomgdt";
  double offsetDeg = 2.9, fuzzSeconds = 0, dt = 0;
  int golden = 0;
  for (int i = 4; i < argc; i++) {
    if (!strcmp(argv[i], "--trace")) trace = 1;
    else if (!strcmp(argv[i], "--pose")) posePage = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--kp-scale")) g_kpScale = atof(argv[++i]);
    else if (!strcmp(argv[i], "--force")) forceOverride = atof(argv[++i]);
    else if (!strcmp(argv[i], "--joint-friction")) jointFriction = atof(argv[++i]);
    else if (!strcmp(argv[i], "--fine-from")) g_fineFrom = atof(argv[++i]);
    else if (!strcmp(argv[i], "--scan")) g_scan = 1;
    else if (!strcmp(argv[i], "--seed")) seed = strtoull(argv[++i], NULL, 10);
    else if (!strcmp(argv[i], "--perturb")) perturb = argv[++i];
    else if (!strcmp(argv[i], "--offset-deg")) offsetDeg = atof(argv[++i]);
    else if (!strcmp(argv[i], "--fuzz")) fuzzSeconds = atof(argv[++i]);
    else if (!strcmp(argv[i], "--dt")) dt = atof(argv[++i]);
    else if (!strcmp(argv[i], "--golden")) golden = 1;
    else if (npages < 64) pages[npages++] = atoi(argv[i]);
  }
  FILE* f = fopen(argv[2], "rb");
  if (!f || fread(g_bin, 1, sizeof g_bin, f) != sizeof g_bin) { fprintf(stderr, "motion file read error\n"); return 1; }
  fclose(f);
  char err[1000] = "";
  mjModel* m = mj_loadXML(argv[1], NULL, err, sizeof err);
  if (!m) { fprintf(stderr, "load error: %s\n", err); return 1; }
  if (dt > 0) m->opt.timestep = dt;
  {                                                // 8 ms 틱이 시뮬 스텝의 정수배여야 한다.
    double r = 0.008 / m->opt.timestep;
    if (!(m->opt.timestep > 0) || !isfinite(r) || r < 0.5 || r > 1000 || fabs(r - round(r)) > 1e-6) {
      fprintf(stderr, "시간 간격 %g 초는 쓸 수 없다: 8 ms 를 나누어 떨어지게 해야 한다\n", m->opt.timestep);
      return 2;
    }
  }
  mjData* d = mj_makeData(m);
  int torso = mj_name2id(m, mjOBJ_BODY, "body_link");
  for (int id = 1; id < NJ; id++) g_kp0[id] = m->actuator_gainprm[mjNGAIN * (id - 1)];
  if (forceOverride > 0)
    for (int act = 0; act < m->nu; act++) {
      m->actuator_forcerange[2*act] = -forceOverride; m->actuator_forcerange[2*act+1] = forceOverride;
    }
  if (jointFriction >= 0)
    for (int v = 6; v < m->nv; v++) m->dof_frictionloss[v] = jointFriction;

  if (seed) {
    g_rng = seed * 0x9E3779B97F4A7C15ULL + 1;
    for (int i = 0; i < 4; i++) rnd(0, 1);
    double fr = rnd(0.5, 1.0), kp = rnd(0.8, 1.25), dmp = rnd(0.8, 1.25), frc = rnd(0.92, 1.0);
    // --perturb 에 글자가 없는 요인은 난수는 뽑되 적용하지 않는다(시드별 값이 요인 선택과 무관하게 같도록).
    if (!strchr(perturb, 'f')) fr = 1;
    if (!strchr(perturb, 'g')) kp = 1;
    if (!strchr(perturb, 'd')) dmp = 1;
    if (!strchr(perturb, 't')) frc = 1;
    for (int g = 0; g < m->ngeom; g++) m->geom_friction[3 * g] *= fr;
    for (int id = 1; id < NJ; id++) {
      double off = rnd(-offsetDeg, offsetDeg) * M_PI / 180;
      g_offset[id] = strchr(perturb, 'o') ? off : 0;
      g_kp0[id] *= kp;
    }
    for (int v = 6; v < m->nv; v++) m->dof_damping[v] *= dmp;
    for (int act = 0; act < m->nu; act++) { m->actuator_forcerange[2*act] *= frc; m->actuator_forcerange[2*act+1] *= frc; }
    for (int b = 1; b < m->nbody; b++) {
      double k = rnd(0.9, 1.1);
      if (!strchr(perturb, 'm')) k = 1;
      m->body_mass[b] *= k;
      for (int i = 0; i < 3; i++) m->body_inertia[3 * b + i] *= k;
    }
    mj_setConst(m, d);
    printf("seed=%llu 마찰 x%.2f 게인 x%.2f 감쇠 x%.2f 토크 x%.2f 총질량 %.3f kg\n", seed, fr, kp, dmp, frc, mj_getTotalmass(m));
  }

  if (g_scan) {                                    // 로봇의 모든 형상이 서로 충돌하게 하고 3 cm(여유 1.5 cm × 2)까지 본다.
    for (int g = 0; g < m->ngeom; g++)
      if (m->geom_bodyid[g] != 0 && m->geom_group[g] != 3) { m->geom_contype[g] = 1; m->geom_conaffinity[g] = 1; m->geom_margin[g] = 0.015; }
    for (int i = 0; i < MAXB; i++) for (int j = 0; j < MAXB; j++) g_minDist[i][j] = 1e9;
    // 후보 쌍 걸러내기를 끈다 — 걸러내기 상자는 컴파일 때의 여유(0)로 만들어져 있어, 위에서 여유를 키우면
    // 여유 안의 쌍을 놓친다(63쌍 중 6~7쌍).
    m->opt.disableflags |= mjDSBL_MIDPHASE;
  }

  static Action a;
  for (int id = 1; id < NJ; id++) { a.value[id] = 2048; a.pgain[id] = 32; }

  const char* start = argv[3];
  if (strcmp(start, "stand") != 0) {
    Page p;
    if (!load_page(posePage, &p)) { fprintf(stderr, "bad pose page\n"); return 1; }
    for (int id = 1; id < NJ; id++) {
      if (!(p.position[0][id] & INVALID_BIT)) a.value[id] = p.position[0][id];
      int jnt = m->actuator_trnid[2 * (id - 1)];
      d->qpos[m->jnt_qposadr[jnt]] = raw2rad(a.value[id]);
    }
    // 몸통 x(앞)가 아래를 보면 엎드림(+90° 피치), 위를 보면 누움(−90° 피치).
    double half = (!strcmp(start, "prone") ? 1.0 : -1.0) * M_PI / 4;
    d->qpos[2] = 0.15;
    d->qpos[3] = cos(half); d->qpos[4] = 0; d->qpos[5] = sin(half); d->qpos[6] = 0;
  }
  Stats settle = {0}; settle.minZ = 1e9;
  for (int i = 0; i < 250; i++) tick(m, d, &a, torso, &settle, 0);     // 2초 안정화
  printf("start=%s  after settle: z=%.3f tilt=%.1f°\n", start, d->xpos[3*torso+2], tilt_deg(d, torso));

  if (fuzzSeconds > 0) {
    // 마구잡이 입력: 0.3초마다 모든 관절 목표를 전 범위(0..4095)에서 새로 뽑는다. 넘어져도 된다 —
    // 보는 것은 수치 경고·NaN 이 없는가, 그리고 관절이 범위를 크게 벗어나지 않는가다.
    if (!seed) g_rng = 12345;
    Stats st = {0}; st.minZ = 1e9;
    double worstOver = 0;
    for (long t = 0; t < (long)(fuzzSeconds / 0.008); t++) {
      if (t % 37 == 0) for (int id = 1; id < NJ; id++) a.value[id] = (unsigned short)rnd(0, 4095.99);
      tick(m, d, &a, torso, &st, 0);
      for (int j = 1; j < m->njnt; j++) {
        double q = d->qpos[m->jnt_qposadr[j]], over = fmax(m->jnt_range[2*j] - q, q - m->jnt_range[2*j+1]);
        if (over > worstOver) worstOver = over;
      }
    }
    printf("fuzz %.0fs: 최대 토크 %.2f, 관절 범위 초과 최대 %.1f°, 끝 높이 %.3f\n", fuzzSeconds, st.maxTau,
           worstOver * 180 / M_PI, d->xpos[3*torso+2]);
    if (golden) printf("GOLDFUZZ %.17g %.17g %.17g\n", st.maxTau, worstOver, d->xpos[3*torso+2]);
  }

  int allOk = 1;   // 종료 코드: 마지막 페이지가 서서 끝나면 0, 아니면 3.
  for (int k = 0; k < npages; k++) {
    Page head; load_page(pages[k], &head);
    if (!action_start(&a, pages[k])) { printf("page %3d: 재생할 내용 없음\n", pages[k]); continue; }
    g_curPage = pages[k];
    Stats st = {0}; st.minZ = 1e9;
    double x0 = d->xpos[3*torso], y0 = d->xpos[3*torso+1];
    double yaw0 = atan2(d->xmat[9*torso+3], d->xmat[9*torso]);
    if (trace) printf("  page %d '%s'\n", pages[k], head.name);
    int guard = 0;
    unsigned long long hash = 14695981039346656037ULL;     // FNV-1a: 틱마다 20개 목표값과 게인을 섞는다.
    while (a.playing && guard++ < 20000) {
      action_process(&a);
      for (int id = 1; id < NJ; id++) {
        unsigned char b[4] = { (unsigned char)(a.value[id] & 0xff), (unsigned char)(a.value[id] >> 8),
                               (unsigned char)(a.pgain[id] & 0xff), (unsigned char)(a.pgain[id] >> 8) };
        for (int k = 0; k < 4; k++) { hash ^= b[k]; hash *= 1099511628211ULL; }
      }
      tick(m, d, &a, torso, &st, trace);
    }
    long playTicks = st.ticks;
    double playTime = st.time;
    for (int i = 0; i < 188; i++) tick(m, d, &a, torso, &st, trace);   // 1.5초 유지
    double tl = tilt_deg(d, torso), z = d->xpos[3*torso+2];
    int upright = tl < 20.0 && z > 0.20;
    allOk = upright;                            // 판정은 마지막 페이지의 끝 자세로 한다.
    double drift = hypot(d->xpos[3*torso] - x0, d->xpos[3*torso+1] - y0);
    double dyaw = (atan2(d->xmat[9*torso+3], d->xmat[9*torso]) - yaw0) * 180 / M_PI;
    if (dyaw > 180) dyaw -= 360;
    if (dyaw < -180) dyaw += 360;
    printf("page %3d %-10s %5.2fs  끝: 기울기 %5.1f° 높이 %.3f  | 최대 기울기 %5.1f° 최저 높이 %.3f"
           " 최대 토크 %.2f 포화 %4.1f%% 목표 잘림 %ld틱 | 이동 %4.1fcm 회전 %+5.1f° 추종오차 %4.1f°(ID %d)  => %s\n",
           pages[k], head.name, playTime, tl, z, st.maxTilt, st.minZ, st.maxTau,
           100.0 * st.satTime / st.time, st.clipped, 100 * drift, dyaw,
           st.maxErr * 180 / M_PI, st.maxErrJoint, upright ? "서 있음" : "넘어짐/누움");
    // --golden: Rust 이식본(forge-core 의 sim)이 한 자리까지 같은지 대조할 값.
    if (golden)
      printf("GOLD %d %ld %016llx %.17g %.17g %.17g %.17g %.17g %.17g %ld %.17g %.17g %.17g %d\n", pages[k], playTicks, hash,
             tl, z, st.maxTilt, st.minZ, st.maxTau, st.satTime, st.clipped, drift, dyaw, st.maxErr, st.maxErrJoint);
  }
  if (g_scan)
    for (int i = 1; i < m->nbody && i < MAXB; i++) for (int j = i + 1; j < m->nbody && j < MAXB; j++)
      if (g_minDist[i][j] < 1e8)
        printf("PAIR %s %s %.4f %d\n", mj_id2name(m, mjOBJ_BODY, i), mj_id2name(m, mjOBJ_BODY, j), g_minDist[i][j], g_minPage[i][j]);
  // 수치 불안정(MuJoCo 경고)이나 NaN 이 한 번이라도 있으면 결과를 믿지 않는다 — 종료 코드 4.
  long warnings = 0;
  for (int i = 0; i < mjNWARNING; i++) warnings += d->warning[i].number;
  int finite = 1;
  for (int i = 0; i < m->nq; i++) if (!isfinite(d->qpos[i])) finite = 0;
  if (warnings || !finite) { printf("수치 경고 %ld건, 유한값 %s\n", warnings, finite ? "예" : "아니오"); allOk = -1; }
  mj_deleteData(d);
  mj_deleteModel(m);
  return allOk == 1 ? 0 : (allOk == 0 ? 3 : 4);
}
