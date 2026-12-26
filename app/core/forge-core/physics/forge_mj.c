// MuJoCo 를 Rust 에서 쓰기 위한 얇은 C 층.
//
// mjModel·mjData 는 필드가 수백 개인 구조체라 Rust 쪽에 레이아웃을 다시 적으면 MuJoCo 버전이
// 바뀔 때 조용히 어긋난다. 그래서 구조체는 C 에서만 만지고, Rust 에는 핸들과 접근 함수만 내준다.
// 헤더와 라이브러리의 버전이 다르면 fmj_load 가 실패한다.
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <mujoco/mujoco.h>

typedef struct { mjModel* m; mjData* d; int dead; char msg[300]; } fmj;

// ── 치명 오류 ────────────────────────────────────────────────────────────────
// MuJoCo 는 복구할 수 없는 오류(작업 메모리 부족 등)에서 mju_error 를 부르고, 기본 동작은 프로세스
// 종료다. 앱 안에서 그러면 앱이 통째로 죽으므로, 보호된 호출 안에서 난 오류는 longjmp 로 빠져나와
// 오류 값으로 돌려준다. 그 뒤의 mjData 는 믿을 수 없으므로 핸들을 "죽은" 상태로 두고 더 쓰지 않는다.
// 복귀 지점은 스레드마다 따로 둔다(엔진 여러 개를 스레드별로 돌릴 수 있게).
// setjmp 가 아니라 _setjmp 를 쓴다: macOS 의 setjmp 는 시그널 마스크까지 저장해 호출마다 0.3 µs 가
// 드는데(스텝의 1~2%), 여기서는 마스크를 바꾸지 않으니 필요 없다.
static _Thread_local jmp_buf* fmj_trap;
static _Thread_local char fmj_trap_msg[300];

static void fmj_on_error(const char* msg) {
  if (fmj_trap) {
    snprintf(fmj_trap_msg, sizeof fmj_trap_msg, "%s", msg);
    _longjmp(*fmj_trap, 1);
  }
  fprintf(stderr, "MuJoCo fatal error outside a guarded call: %s\n", msg);
  abort();
}

// h 의 호출을 보호한다. 오류가 나면 h 를 죽은 상태로 만들고 -1 을 돌려준다.
#define FMJ_GUARDED(h, body)                                   \
  do {                                                         \
    if ((h)->dead) return -1;                                  \
    jmp_buf jb;                                                \
    fmj_trap = &jb;                                            \
    if (_setjmp(jb)) {                                         \
      fmj_trap = NULL;                                         \
      (h)->dead = 1;                                           \
      snprintf((h)->msg, sizeof (h)->msg, "%s", fmj_trap_msg); \
      return -1;                                               \
    }                                                          \
    body;                                                      \
    fmj_trap = NULL;                                           \
    return 0;                                                  \
  } while (0)

// 마지막 치명 오류의 설명. 없으면 빈 문자열.
const char* fmj_last_error(const fmj* h) { return h->msg; }

// MuJoCo 는 경고가 날 때마다 작업 폴더에 MUJOCO_LOG.TXT 를 쓴다. 경고는 횟수로 세고 있으니
// (fmj_warning_count) 파일은 남기지 않는다.
static void fmj_quiet_warning(const char* msg) { (void)msg; }

fmj* fmj_load(const char* path, char* err, int errlen) {
  mju_user_warning = fmj_quiet_warning;
  mju_user_error = fmj_on_error;
  if (mj_version() != mjVERSION_HEADER) {
    snprintf(err, (size_t)errlen, "MuJoCo header %d != library %d", mjVERSION_HEADER, mj_version());
    return NULL;
  }
  mjModel* volatile m = NULL;                 // longjmp 뒤에도 값이 남도록 volatile.
  jmp_buf jb;
  fmj_trap = &jb;
  if (_setjmp(jb)) {
    fmj_trap = NULL;
    snprintf(err, (size_t)errlen, "%s", fmj_trap_msg);
    if (m) mj_deleteModel(m);
    return NULL;
  }
  m = mj_loadXML(path, NULL, err, errlen);
  if (!m) { fmj_trap = NULL; return NULL; }
  // 이 층은 제어·액추에이터·출력의 수가 같은 모델만 다룬다(PID·다자유도 액추에이터는 셋이 달라
  // 배열 길이가 어긋난다). 다르면 싣지 않는다.
  if (m->nu != m->nactuator || m->nu != m->nout) {
    snprintf(err, (size_t)errlen, "unsupported actuators: nu=%lld nactuator=%lld nout=%lld must be equal",
             (long long)m->nu, (long long)m->nactuator, (long long)m->nout);
    mj_deleteModel(m);
    fmj_trap = NULL;
    return NULL;
  }
  mjData* d = mj_makeData(m);
  fmj_trap = NULL;
  if (!d) { mj_deleteModel(m); snprintf(err, (size_t)errlen, "mj_makeData failed"); return NULL; }
  fmj* h = (fmj*)malloc(sizeof(fmj));
  if (!h) { mj_deleteData(d); mj_deleteModel(m); snprintf(err, (size_t)errlen, "out of memory"); return NULL; }
  h->m = m; h->d = d; h->dead = 0; h->msg[0] = 0;
  return h;
}

// 이미 실은 모델을 복사해 새 핸들을 만든다(XML 을 다시 읽고 컴파일하지 않는다). base 는 읽기만 한다.
// 복사본의 상태는 mj_makeData 가 만든 초기 상태다 — fmj_load 직후와 같다.
fmj* fmj_clone(const fmj* base, char* err, int errlen) {
  mjModel* volatile m = NULL;
  jmp_buf jb;
  fmj_trap = &jb;
  if (_setjmp(jb)) {
    fmj_trap = NULL;
    snprintf(err, (size_t)errlen, "%s", fmj_trap_msg);
    if (m) mj_deleteModel(m);
    return NULL;
  }
  m = mj_copyModel(NULL, base->m);
  if (!m) { fmj_trap = NULL; snprintf(err, (size_t)errlen, "mj_copyModel failed"); return NULL; }
  mjData* d = mj_makeData(m);
  fmj_trap = NULL;
  if (!d) { mj_deleteModel(m); snprintf(err, (size_t)errlen, "mj_makeData failed"); return NULL; }
  fmj* h = (fmj*)malloc(sizeof(fmj));
  if (!h) { mj_deleteData(d); mj_deleteModel(m); snprintf(err, (size_t)errlen, "out of memory"); return NULL; }
  h->m = m; h->d = d; h->dead = 0; h->msg[0] = 0;
  return h;
}

void fmj_free(fmj* h) {
  if (!h) return;
  mj_deleteData(h->d);
  mj_deleteModel(h->m);
  free(h);
}

int fmj_version(void) { return mj_version(); }
int fmj_nu(const fmj* h) { return (int)h->m->nu; }
int fmj_nq(const fmj* h) { return (int)h->m->nq; }
int fmj_nbody(const fmj* h) { return (int)h->m->nbody; }
double fmj_timestep(const fmj* h) { return h->m->opt.timestep; }
void fmj_set_timestep(fmj* h, double dt) { h->m->opt.timestep = dt; }
double fmj_time(const fmj* h) { return h->d->time; }

// 아래 넷은 0(성공) 또는 -1(치명 오류 — fmj_last_error 참고)을 돌려준다.
int fmj_reset(fmj* h) { FMJ_GUARDED(h, mj_resetData(h->m, h->d)); }
int fmj_forward(fmj* h) { FMJ_GUARDED(h, mj_forward(h->m, h->d)); }
int fmj_step(fmj* h, int n) { FMJ_GUARDED(h, for (int i = 0; i < n; i++) mj_step(h->m, h->d)); }
// 모델 값을 바꾼 뒤(질량 등) 그에 딸린 상수를 다시 계산한다.
int fmj_set_const(fmj* h) { FMJ_GUARDED(h, mj_setConst(h->m, h->d)); }

// 뿌리가 자유 관절이고 그 좌표가 qpos 의 맨 앞 7개인가(위치 3 + 쿼터니언 4).
int fmj_has_free_root(const fmj* h) {
  return h->m->njnt > 0 && h->m->nq >= 7 && h->m->jnt_type[0] == mjJNT_FREE && h->m->jnt_qposadr[0] == 0;
}

// 길이: qpos = nq, ctrl·actuator_force = nu (fmj_load 가 nu = nactuator = nout 을 보장한다), xpos = 3·nbody, xmat = 9·nbody.
double* fmj_qpos(fmj* h) { return h->d->qpos; }
double* fmj_ctrl(fmj* h) { return h->d->ctrl; }
const double* fmj_xpos(const fmj* h) { return h->d->xpos; }
const double* fmj_xmat(const fmj* h) { return h->d->xmat; }
const double* fmj_actuator_force(const fmj* h) { return h->d->actuator_force; }

int fmj_body_id(const fmj* h, const char* name) { return mj_name2id(h->m, mjOBJ_BODY, name); }

// 액추에이터가 움직이는 관절의 qpos 위치. 관절형 전동이 아니면 -1.
int fmj_actuator_qposadr(const fmj* h, int act) {
  if (act < 0 || act >= h->m->nu || h->m->actuator_trntype[act] != mjTRN_JOINT) return -1;
  return (int)h->m->jnt_qposadr[h->m->actuator_trnid[2 * act]];
}
double fmj_actuator_ctrl_min(const fmj* h, int act) { return h->m->actuator_ctrlrange[2 * act]; }
double fmj_actuator_ctrl_max(const fmj* h, int act) { return h->m->actuator_ctrlrange[2 * act + 1]; }
double fmj_actuator_force_max(const fmj* h, int act) { return h->m->actuator_forcerange[2 * act + 1]; }
double fmj_actuator_kp(const fmj* h, int act) { return h->m->actuator_gainprm[mjNGAIN * act]; }
// 액추에이터의 무부하 속도(rad/s): 토크 한계 ÷ 그 관절의 감쇠. 토크-속도 직선의 가로 절편이다
// (마른 마찰은 뺀 이상값 — 마찰이 있으면 실제 무부하 속도는 마찰 ÷ 감쇠만큼 낮다).
// 관절형 전동이 아니거나 감쇠가 0 이면 -1. 토크 한계가 없는 액추에이터(forcerange 0 0)는 0 을 준다
// (actuator_forcelimited 는 보지 않는다) — Rust 쪽이 0 이하를 None 으로 바꾼다. 모델을 읽기만 한다.
double fmj_actuator_no_load_speed(const fmj* h, int act) {
  if (act < 0 || act >= h->m->nu || h->m->actuator_trntype[act] != mjTRN_JOINT) return -1;
  double b = h->m->dof_damping[h->m->jnt_dofadr[h->m->actuator_trnid[2 * act]]];
  if (!(b > 0)) return -1;
  return h->m->actuator_forcerange[2 * act + 1] / b;
}
// 위치 액추에이터의 비례 게인: force = kp·(ctrl − q).
void fmj_set_actuator_kp(fmj* h, int act, double kp) {
  h->m->actuator_gainprm[mjNGAIN * act] = kp;
  h->m->actuator_biasprm[mjNBIAS * act + 1] = -kp;
}

// MuJoCo 가 낸 수치 경고(불안정, 접촉 버퍼 넘침 등)의 누적 횟수.
long fmj_warning_count(const fmj* h) {
  long n = 0;
  for (int i = 0; i < mjNWARNING; i++) n += h->d->warning[i].number;
  return n;
}

// ── 모델 값 흔들기(견고성 시험용) ────────────────────────────────────────────
// 모든 형상의 미끄럼 마찰에 k 를 곱한다.
void fmj_scale_friction(fmj* h, double k) {
  for (int g = 0; g < h->m->ngeom; g++) h->m->geom_friction[3 * g] *= k;
}
// 뿌리(자유 관절 6 자유도) 뒤의 모든 관절 감쇠에 k 를 곱한다.
void fmj_scale_joint_damping(fmj* h, double k) {
  for (int v = 6; v < h->m->nv; v++) h->m->dof_damping[v] *= k;
}
// 뿌리 뒤의 모든 관절의 마른 마찰(N·m)을 f 로 정한다. 서보 감속기의 마찰은 식별하지 못한 값이라
// (models/op2/README.md 「액추에이터 값의 범위」) 범위를 훑어 보는 데 쓴다.
void fmj_set_joint_friction(fmj* h, double f) {
  for (int v = 6; v < h->m->nv; v++) h->m->dof_frictionloss[v] = f;
}
void fmj_set_force_limit(fmj* h, double f) {
  for (int a = 0; a < h->m->nu; a++) { h->m->actuator_forcerange[2 * a] = -f; h->m->actuator_forcerange[2 * a + 1] = f; }
}
void fmj_scale_force_limit(fmj* h, double k) {
  for (int a = 0; a < h->m->nu; a++) { h->m->actuator_forcerange[2 * a] *= k; h->m->actuator_forcerange[2 * a + 1] *= k; }
}
// 몸체 하나의 질량과 관성에 k 를 곱한다. 뒤에 fmj_set_const 를 불러야 한다.
void fmj_scale_body_mass(fmj* h, int body, double k) {
  if (body < 0 || body >= h->m->nbody) return;
  h->m->body_mass[body] *= k;
  for (int i = 0; i < 3; i++) h->m->body_inertia[3 * body + i] *= k;
}
double fmj_total_mass(const fmj* h) { return mj_getTotalmass(h->m); }

// ── 자기충돌 훑기(진단) ────────────────────────────────────────────────────
// 로봇의 모든 형상을 서로 부딪히게 하고 `margin` 거리 안이면 접촉으로 잡는다. 3번 그룹(발바닥 상자 등
// 보조 형상)은 그대로 둔다. 물리를 굴리는 용도가 아니다 — 자세만 넣고 거리를 읽는다.
void fmj_enable_self_scan(fmj* h, double margin) {
  for (int g = 0; g < h->m->ngeom; g++)
    if (h->m->geom_bodyid[g] != 0 && h->m->geom_group[g] != 3) {
      h->m->geom_contype[g] = 1;
      h->m->geom_conaffinity[g] = 1;
      h->m->geom_margin[g] = margin;
    }
  // 후보 쌍 걸러내기(midphase)를 끈다. 걸러내기 상자는 컴파일 때의 여유(0)로 만들어져 있어, 여기서
  // 여유를 키우면 여유 안에 있는 쌍을 놓친다(26쪽 훑기에서 63쌍 중 6~7쌍. 2026-12-25 확인).
  h->m->opt.disableflags |= mjDSBL_MIDPHASE;
}
int fmj_contact_count(const fmj* h) { return (int)h->d->ncon; }
// i 번째 접촉의 두 몸체와 거리(음수면 겹침). 범위를 벗어나면 0.
int fmj_contact(const fmj* h, int i, int* body1, int* body2, double* dist) {
  if (i < 0 || i >= h->d->ncon) return 0;
  *body1 = h->m->geom_bodyid[h->d->contact[i].geom[0]];
  *body2 = h->m->geom_bodyid[h->d->contact[i].geom[1]];
  *dist = h->d->contact[i].dist;
  return 1;
}
// 몸체 이름. 이름이 없거나 범위를 벗어나면 NULL.
const char* fmj_body_name(const fmj* h, int body) {
  if (body < 0 || body >= h->m->nbody) return 0;
  return mj_id2name(h->m, mjOBJ_BODY, body);
}
// 관절이 허용 범위를 벗어난 정도의 최대(rad). 뿌리 관절은 빼고 본다. 벗어나지 않았으면 음수.
double fmj_worst_range_violation(const fmj* h) {
  double worst = -1e9;
  for (int j = 1; j < h->m->njnt; j++) {
    double q = h->d->qpos[h->m->jnt_qposadr[j]];
    double lo = h->m->jnt_range[2 * j] - q, hi = q - h->m->jnt_range[2 * j + 1];
    double over = lo > hi ? lo : hi;
    if (over > worst) worst = over;
  }
  return worst;
}
