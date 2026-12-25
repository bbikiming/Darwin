#!/bin/bash
# 공식 motion_4096.bin 의 모션 사슬 22개를 의도된 시작 자세에서 재생한다(sit down 237·239 는 뺐다 — README).
#   run_reference_motions.sh <motiontest> [motiontest 옵션...]      기준 모델로 22개 시나리오
#   run_reference_motions.sh <motiontest> --golden                   Rust 이식본 대조용 기준값 출력
#   run_reference_motions.sh <motiontest> --golden-options           옵션(흔들기·게인·토크·시간 간격·마구잡이) 대조용 기준값
#   run_reference_motions.sh <motiontest> --seeds N [--perturb fo…]  모델 값을 흔들어 시나리오마다 N 번
#
# init(1) 에서 시작: 제스처·춤·물구나무.  walkready(9) 에서 시작: 킥·패스·앉기/서기·눕기.
# 기립 10 은 엎드린 자세, 11 은 누운 자세에서 시작한다.
# 90(lie down)·91(lie up)은 엎드린 채 끝나는 모션이라, 뒤에 기립 10 을 이어 "다시 서는가"로 판정한다.
# 판정: 시나리오의 마지막 페이지가 서서 끝나고(몸통 기울기 20° 미만, 높이 0.20 m 초과)
#       수치 경고가 없을 것. motiontest 의 종료 코드 0 이 통과다.
T="$1"; shift
R="$(cd "$(dirname "$0")/../.." && pwd)"
B="$R/research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin"
M="$R/models/op2/scene.xml"
SCENARIOS=()
for p in 2 3 4 5 6 17 23 24 27 29 31 38 41 54; do SCENARIOS+=("stand 1 $p"); done
for p in 12 13 70 71; do SCENARIOS+=("stand 9 $p"); done
SCENARIOS+=("stand 9 15 16" "stand 9 90 91 10" "prone 10" "supine 11")

if [ "$1" = "--seeds" ]; then
  N="$2"; shift 2; EXTRA="$*"; total=0; passed=0
  for sc in "${SCENARIOS[@]}"; do
    # 시드마다 종료 코드를 모은다. 0 통과, 3 넘어짐, 4 수치 경고. 8개씩 병렬.
    codes=$(for seed in $(seq 1 "$N"); do
      ( "$T" "$M" "$B" $sc --seed "$seed" $EXTRA >/dev/null 2>&1; echo $? ) &
      [ $((seed % 8)) -eq 0 ] && wait
    done; wait)
    ok=$(echo "$codes" | grep -c '^0$'); bad=$(echo "$codes" | grep -c '^4$')
    printf "%-18s 통과 %3d / %d%s\n" "$sc" "$ok" "$N" "$([ "$bad" -gt 0 ] && echo "  (수치 경고 $bad)")"
    total=$((total + N)); passed=$((passed + ok))
  done
  echo "합계: $passed / $total"
  [ "$passed" -eq "$total" ]; exit $?
fi

if [ "$1" = "--golden" ]; then
  # Rust 이식본 대조용 기준값. app/core/forge-core/tests/data/op2_reference_golden.txt 로 저장한다.
  for sc in "${SCENARIOS[@]}"; do
    echo "SCENARIO $sc"
    "$T" "$M" "$B" $sc --golden | grep "^GOLD"
  done
  exit 0
fi

if [ "$1" = "--golden-options" ]; then
  # 옵션을 준 실행의 기준값. app/core/forge-core/tests/data/op2_options_golden.txt 로 저장한다.
  # 줄 형식: CASE <시작> <쪽…> ; <옵션…>  /  FUZZ <초> ; <옵션…>
  CASES=(
    "stand 9 12 ; --seed 3"
    "stand 1 17 ; --seed 7 --perturb fmgdt"
    "prone 10 ; --seed 11 --offset-deg 1.0"
    "stand 9 70 ; --seed 5 --perturb o"
    "stand 9 13 ; --kp-scale 2"
    "stand 1 23 ; --force 1.5"
    "stand 9 15 16 ; --dt 0.001"
    "stand 9 71 ; --joint-friction 0.4"
    "stand 9 12 ; --seed 6 --joint-friction 0.15"
    "supine 11 ; --seed 2 --perturb m --kp-scale 0.5 --dt 0.004"
  )
  for c in "${CASES[@]}"; do
    echo "CASE $c"
    "$T" "$M" "$B" ${c%% ;*} ${c##*; } --golden | grep "^GOLD"
  done
  for c in "10 ; " "10 ; --seed 4" "6 ; --seed 9 --perturb fg --dt 0.001"; do
    echo "FUZZ $c"
    "$T" "$M" "$B" stand --fuzz ${c%% ;*} ${c##*; } --golden | grep "^GOLDFUZZ"
  done
  exit 0
fi

fail=0
for sc in "${SCENARIOS[@]}"; do
  n=$(($(echo "$sc" | wc -w) - 2)); [ "${sc%% *}" != "stand" ] && n=1
  out=$("$T" "$M" "$B" $sc "$@"); code=$?
  echo "$out" | grep "^page" | tail -n "$n"
  echo "$out" | grep "^수치 경고"
  [ "$code" -ne 0 ] && fail=$((fail + 1))
done
echo "실패한 시나리오: $fail / ${#SCENARIOS[@]}"
exit $fail
