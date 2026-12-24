// OP2 MuJoCo 모델 점검: 질량·관성 요약 + "가만히 서 있기" 시험.
//   standtest <scene.xml> [seconds=10] [push_newton=0]
// 모든 관절 목표를 0(직립)으로 두고 굴린다. push 가 있으면 2초 시점에 0.1초 동안
// 몸통을 앞으로 민다. 빌드 방법은 models/op2/README.md.
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <mujoco/mujoco.h>

static double tilt_deg(const mjData* d, int body) {
  // 몸통 z축과 세계 z축 사이의 각.
  const mjtNum* R = d->xmat + 9 * body;
  double c = R[8];
  if (c > 1) c = 1;
  if (c < -1) c = -1;
  return acos(c) * 180.0 / M_PI;
}

int main(int argc, char** argv) {
  if (argc < 2) { fprintf(stderr, "usage: standtest scene.xml [seconds] [push_N]\n"); return 2; }
  double seconds = argc > 2 ? atof(argv[2]) : 10.0;
  double push = argc > 3 ? atof(argv[3]) : 0.0;
  char err[1000] = "";
  mjModel* m = mj_loadXML(argv[1], NULL, err, sizeof err);
  if (!m) { fprintf(stderr, "load error: %s\n", err); return 1; }
  mjData* d = mj_makeData(m);
  int torso = mj_name2id(m, mjOBJ_BODY, "body_link");

  double total = 0;
  for (int b = 1; b < m->nbody; b++) total += m->body_mass[b];
  printf("mujoco %s  nq=%d nv=%d nu=%d nbody=%d ngeom=%d dt=%g\n", mj_versionString(),
         (int)m->nq, (int)m->nv, (int)m->nu, (int)m->nbody, (int)m->ngeom, m->opt.timestep);
  printf("total mass %.4f kg\n", total);
  printf("%-18s %8s  %-30s %s\n", "body", "mass", "com (body frame, m)", "principal inertia (kg m^2)");
  for (int b = 1; b < m->nbody; b++)
    printf("%-18s %8.4f  % .4f % .4f % .4f        %.3e %.3e %.3e\n", mj_id2name(m, mjOBJ_BODY, b),
           m->body_mass[b], m->body_ipos[3*b], m->body_ipos[3*b+1], m->body_ipos[3*b+2],
           m->body_inertia[3*b], m->body_inertia[3*b+1], m->body_inertia[3*b+2]);

  mj_forward(m, d);
  printf("whole-body com at start: % .4f % .4f % .4f\n",
         d->subtree_com[3*torso], d->subtree_com[3*torso+1], d->subtree_com[3*torso+2]);
  printf("\n%6s %8s %8s %8s %6s %9s\n", "t", "base_z", "tilt", "com_x", "ncon", "max|tau|");
  int steps = (int)(seconds / m->opt.timestep);
  int every = (int)(0.5 / m->opt.timestep);
  double worst_tilt = 0;
  for (int i = 0; i <= steps; i++) {
    double t = d->time;
    d->xfrc_applied[6*torso] = (push > 0 && t >= 2.0 && t < 2.1) ? push : 0;
    if (i % every == 0) {
      double mx = 0;
      for (int a = 0; a < m->nu; a++) if (fabs(d->actuator_force[a]) > mx) mx = fabs(d->actuator_force[a]);
      printf("%6.2f %8.4f %7.2f° %8.4f %6d %9.3f\n", t, d->xpos[3*torso+2], tilt_deg(d, torso),
             d->subtree_com[3*torso], (int)d->ncon, mx);
    }
    double tl = tilt_deg(d, torso);
    if (tl > worst_tilt) worst_tilt = tl;
    mj_step(m, d);
  }
  printf("\nworst tilt %.2f°  final base_z %.4f  => %s\n", worst_tilt, d->xpos[3*torso+2],
         worst_tilt < 20 ? "STANDING" : "FELL");
  mj_deleteData(d);
  mj_deleteModel(m);
  return worst_tilt < 20 ? 0 : 3;
}
