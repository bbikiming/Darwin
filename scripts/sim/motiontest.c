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
//             --fine-from <t> 이 시각부터 40 ms 마다 찍는다(--trace 와 함께)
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
enum { TIME_BASE_SCHEDULE = 0x0a, INVALID_BIT = 0x4000 };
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
  const unsigned char* b = g_bin + index * PAGE_BYTES;
  unsigned char sum = 0;
  for (int i = 0; i < PAGE_BYTES; i++) sum += b[i];
  memset(p, 0, sizeof *p);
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

static int action_start(Action* a, int index) {
  if (!load_page(index, &a->play)) return 0;
  if (a->play.repeat == 0 || a->play.stepnum == 0) return 0;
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
          a->value[id] = a->start[id];
        } else if (a->section == PRE_SECTION) {
          short n = (short)(((long)(a->mainSpeed[id] - a->lastOut[id]) * a->unitCount) / a->unitNum);
          a->goalSpeed[id] = (short)(a->lastOut[id] + n);
          a->accelAngle[id] = (short)((((long)(a->lastOut[id] + (n >> 1)) * a->unitCount * 144) / 15) >> 9);
          a->value[id] = (unsigned short)(a->start[id] + a->accelAngle[id]);
        } else if (a->section == MAIN_SECTION) {
          a->value[id] = (unsigned short)(a->start[id] + (short)(((long)a->mainAngle[id] * a->unitCount) / a->unitNum));
          a->goalSpeed[id] = a->mainSpeed[id];
        } else {                                  // POST_SECTION
          if (a->unitCount == (a->unitNum - 1)) {
            a->value[id] = a->target[id];
          } else if (a->finishType[id] == ZERO_FINISH) {
            short n = (short)(((long)(0 - a->lastOut[id]) * a->unitCount) / a->unitNum);
            a->goalSpeed[id] = (short)(a->lastOut[id] + n);
            a->value[id] = (unsigned short)(a->start[id] +
                (short)((((long)(a->lastOut[id] + (n >> 1)) * a->unitCount * 144) / 15) >> 9));
          } else {
            a->value[id] = (unsigned short)(a->start[id] + (short)(((long)a->mainAngle[id] * a->unitCount) / a->unitNum));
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
      if (a->next.repeat == 0 || a->next.stepnum == 0) a->finished = 1;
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

    if (a->play.schedule != TIME_BASE_SCHEDULE) {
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
    long v = (movingScaled - startSpeed) / (a->finishType[id] == ZERO_FINISH ? div2 : div1);
    if (v > 1023) v = 1023;
    if (v < -1023) v = -1023;
    a->mainSpeed[id] = (short)v;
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

typedef struct { double maxTilt, maxTau, satTime, time; long clipped, ticks; double minZ; } Stats;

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
    double q = raw2rad(a->value[id]);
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
  if (argc < 5) { fprintf(stderr, "usage: motiontest scene.xml motion.bin stand|prone|supine page...\n"); return 2; }
  int trace = 0, posePage = 9, pages[64], npages = 0;
  double forceOverride = 0;
  for (int i = 4; i < argc; i++) {
    if (!strcmp(argv[i], "--trace")) trace = 1;
    else if (!strcmp(argv[i], "--pose")) posePage = atoi(argv[++i]);
    else if (!strcmp(argv[i], "--kp-scale")) g_kpScale = atof(argv[++i]);
    else if (!strcmp(argv[i], "--force")) forceOverride = atof(argv[++i]);
    else if (!strcmp(argv[i], "--fine-from")) g_fineFrom = atof(argv[++i]);
    else if (!strcmp(argv[i], "--scan")) g_scan = 1;
    else if (npages < 64) pages[npages++] = atoi(argv[i]);
  }
  FILE* f = fopen(argv[2], "rb");
  if (!f || fread(g_bin, 1, sizeof g_bin, f) != sizeof g_bin) { fprintf(stderr, "motion file read error\n"); return 1; }
  fclose(f);
  char err[1000] = "";
  mjModel* m = mj_loadXML(argv[1], NULL, err, sizeof err);
  if (!m) { fprintf(stderr, "load error: %s\n", err); return 1; }
  mjData* d = mj_makeData(m);
  int torso = mj_name2id(m, mjOBJ_BODY, "body_link");
  for (int id = 1; id < NJ; id++) g_kp0[id] = m->actuator_gainprm[mjNGAIN * (id - 1)];
  if (forceOverride > 0)
    for (int act = 0; act < m->nu; act++) {
      m->actuator_forcerange[2*act] = -forceOverride; m->actuator_forcerange[2*act+1] = forceOverride;
    }

  if (g_scan) {                                    // 로봇의 모든 형상이 서로 충돌하게 하고 3 cm 까지 본다.
    for (int g = 0; g < m->ngeom; g++)
      if (m->geom_bodyid[g] != 0) { m->geom_contype[g] = 1; m->geom_conaffinity[g] = 1; m->geom_margin[g] = 0.015; }
    for (int i = 0; i < MAXB; i++) for (int j = 0; j < MAXB; j++) g_minDist[i][j] = 1e9;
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

  int allOk = 1;   // 종료 코드: 마지막 페이지가 서서 끝나면 0, 아니면 3.
  for (int k = 0; k < npages; k++) {
    Page head; load_page(pages[k], &head);
    if (!action_start(&a, pages[k])) { printf("page %3d: 재생할 내용 없음\n", pages[k]); continue; }
    g_curPage = pages[k];
    Stats st = {0}; st.minZ = 1e9;
    if (trace) printf("  page %d '%s'\n", pages[k], head.name);
    int guard = 0;
    while (a.playing && guard++ < 20000) { action_process(&a); tick(m, d, &a, torso, &st, trace); }
    double playTime = st.time;
    for (int i = 0; i < 188; i++) tick(m, d, &a, torso, &st, trace);   // 1.5초 유지
    double tl = tilt_deg(d, torso), z = d->xpos[3*torso+2];
    int upright = tl < 20.0 && z > 0.20;
    allOk = upright;                            // 판정은 마지막 페이지의 끝 자세로 한다.
    printf("page %3d %-10s %5.2fs  끝: 기울기 %5.1f° 높이 %.3f  | 최대 기울기 %5.1f° 최저 높이 %.3f"
           " 최대 토크 %.2f 포화 %4.1f%% 목표 잘림 %ld틱  => %s\n",
           pages[k], head.name, playTime, tl, z, st.maxTilt, st.minZ, st.maxTau,
           100.0 * st.satTime / st.time, st.clipped, upright ? "서 있음" : "넘어짐/누움");
  }
  if (g_scan)
    for (int i = 1; i < m->nbody && i < MAXB; i++) for (int j = i + 1; j < m->nbody && j < MAXB; j++)
      if (g_minDist[i][j] < 1e8)
        printf("PAIR %s %s %.4f %d\n", mj_id2name(m, mjOBJ_BODY, i), mj_id2name(m, mjOBJ_BODY, j), g_minDist[i][j], g_minPage[i][j]);
  mj_deleteData(d);
  mj_deleteModel(m);
  return allOk ? 0 : 3;
}
