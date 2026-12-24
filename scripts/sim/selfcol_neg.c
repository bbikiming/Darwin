// 반대 시험: 관절 하나를 몸 안쪽으로 밀어 넣고, 자기충돌이 막는지 본다.
//   selfcol_neg <scene.xml> <액추에이터 이름> <목표 각도(도)>
// 예: selfcol_neg models/op2/scene.xml r_hip_roll_act -40  → 무릎끼리 닿아 -9° 에서 멈춘다.
#include <stdio.h>
#include <stdlib.h>
#include <mujoco/mujoco.h>
int main(int argc, char** argv) {
  char err[500]; mjModel* m = mj_loadXML(argv[1], NULL, err, 500); if (!m) { puts(err); return 1; }
  mjData* d = mj_makeData(m);
  int act = mj_name2id(m, mjOBJ_ACTUATOR, argv[2]); double target = atof(argv[3]) * 3.14159265 / 180;
  int j = m->actuator_trnid[2 * act];
  d->ctrl[act] = target;
  for (int i = 0; i < 1500; i++) mj_step(m, d);
  int self = 0; double deep = 0;
  for (int i = 0; i < d->ncon; i++) {
    int b1 = m->geom_bodyid[d->contact[i].geom[0]], b2 = m->geom_bodyid[d->contact[i].geom[1]];
    if (b1 && b2) { self++; if (d->contact[i].dist < deep) deep = d->contact[i].dist;
      printf("  접촉 %s ↔ %s  %.1f mm\n", mj_id2name(m, mjOBJ_BODY, b1), mj_id2name(m, mjOBJ_BODY, b2), d->contact[i].dist * 1000); }
  }
  printf("%s 목표 %+.0f° → 실제 %+.1f°, 자기접촉 %d개, 토크 %.2f\n", argv[2], atof(argv[3]), d->qpos[m->jnt_qposadr[j]] * 57.2958, self, d->actuator_force[act]);
  return 0;
}
