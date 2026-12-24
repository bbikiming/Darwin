#!/bin/bash
# 공식 motion_4096.bin 의 모든 모션 사슬을 의도된 시작 자세에서 재생한다.
#   run_reference_motions.sh <motiontest 실행 파일> [motiontest 옵션...]
# init(1) 에서 시작: 제스처·춤·물구나무.  walkready(9) 에서 시작: 킥·패스·앉기/서기·눕기/일어나기.
# 기립 10 은 엎드린 자세, 11 은 누운 자세에서 시작한다.
# 90(lie down)·91(lie up)은 엎드린 채 끝나는 모션이라, 뒤에 기립 10 을 이어 "다시 서는가"로 판정한다.
# 판정은 각 시나리오의 마지막 페이지가 서서 끝나는가(몸통 기울기 20° 미만, 높이 0.20 m 초과).
T="$1"; shift
R="$(cd "$(dirname "$0")/../.." && pwd)"
B="$R/research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin"
M="$R/models/op2/scene.xml"
fail=0
run() { "$T" "$M" "$B" "$@" | grep "^page" | tail -n "$N" || true; "$T" "$M" "$B" "$@" >/dev/null || fail=$((fail+1)); }
N=1
for p in 2 3 4 5 6 17 23 24 27 29 31 38 41 54; do run stand 1 $p "$@"; done
for p in 12 13 70 71; do run stand 9 $p "$@"; done
N=2; run stand 9 15 16 "$@"
N=3; run stand 9 90 91 10 "$@"
N=1; run prone 10 "$@"; run supine 11 "$@"
echo "실패한 시나리오: $fail / 22"
exit $fail
