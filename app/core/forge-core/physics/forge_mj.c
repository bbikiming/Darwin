// MuJoCo 를 Rust 에서 쓰기 위한 얇은 C 층.
//
// mjModel·mjData 는 필드가 수백 개인 구조체라 Rust 쪽에 레이아웃을 다시 적으면 MuJoCo 버전이
// 바뀔 때 조용히 어긋난다. 그래서 구조체는 C 에서만 만지고, Rust 에는 핸들과 접근 함수만 내준다.
// 헤더와 라이브러리의 버전이 다르면 fmj_load 가 실패한다.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <mujoco/mujoco.h>

typedef struct { mjModel* m; mjData* d; } fmj;

// MuJoCo 는 경고가 날 때마다 작업 폴더에 MUJOCO_LOG.TXT 를 쓴다. 경고는 횟수로 세고 있으니
// (fmj_warning_count) 파일은 남기지 않는다.
static void fmj_quiet_warning(const char* msg) { (void)msg; }

fmj* fmj_load(const char* path, char* err, int errlen) {
  mju_user_warning = fmj_quiet_warning;
  if (mj_version() != mjVERSION_HEADER) {
    snprintf(err, (size_t)errlen, "MuJoCo header %d != library %d", mjVERSION_HEADER, mj_version());
    return NULL;
  }
  mjModel* m = mj_loadXML(path, NULL, err, errlen);
  if (!m) return NULL;
  // 이 층은 제어·액추에이터·출력의 수가 같은 모델만 다룬다(PID·다자유도 액추에이터는 셋이 달라
  // 배열 길이가 어긋난다). 다르면 싣지 않는다.
  if (m->nu != m->nactuator || m->nu != m->nout) {
    snprintf(err, (size_t)errlen, "unsupported actuators: nu=%lld nactuator=%lld nout=%lld must be equal",
             (long long)m->nu, (long long)m->nactuator, (long long)m->nout);
    mj_deleteModel(m);
    return NULL;
  }
  mjData* d = mj_makeData(m);
  if (!d) { mj_deleteModel(m); snprintf(err, (size_t)errlen, "mj_makeData failed"); return NULL; }
  fmj* h = (fmj*)malloc(sizeof(fmj));
  if (!h) { mj_deleteData(d); mj_deleteModel(m); snprintf(err, (size_t)errlen, "out of memory"); return NULL; }
  h->m = m; h->d = d;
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

void fmj_reset(fmj* h) { mj_resetData(h->m, h->d); }
void fmj_forward(fmj* h) { mj_forward(h->m, h->d); }
void fmj_step(fmj* h, int n) { for (int i = 0; i < n; i++) mj_step(h->m, h->d); }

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
