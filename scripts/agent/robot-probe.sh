#!/usr/bin/env bash
# =====================================================================================
# scripts/agent/robot-probe.sh — DARwIn-OP2 실기 상태 **읽기 전용** 덤프
# =====================================================================================
# 이 스크립트가 존재하는 이유 (막으려는 사고):
#
#  1) 에이전트가 로봇 상태를 추측한다. "데모가 돌고 있겠지", "walklab 이겠지" —
#     틀리면 배포/재기동 판단이 통째로 어긋난다. 확인은 싸고 추측은 비싸다.
#  2) ssh 호출 자체가 여러 방식으로 매달린다. 이 스크립트는 그 함정을 전부 흡수한다:
#       · homebrew ssh 는 `UseKeychain` 을 거부 → **/usr/bin/ssh 강제**
#       · 로봇은 OpenSSH 5.9 → `-i key` 직접 지정은 알고리즘 옵션이 빠져 Permission denied.
#         반드시 ~/.ssh/config 의 `darwin` / `darwin-wifi` **alias** 를 쓴다.
#       · 원격 백그라운드 프로세스가 stdout 을 잡으면 ssh 가 안 끝난다 → 여기선 아예
#         백그라운드를 만들지 않고, 모든 원격 명령에 `timeout` 을 씌운다.
#       · `-n` 으로 stdin 을 끊어 대화형 프롬프트 가능성을 제거한다.
#  3) `pkill -f <패턴>` 은 그 패턴을 포함한 **자기 자신의 ssh 명령줄까지** 죽인다.
#     그래서 이 스크립트는 pkill 을 아예 쓰지 않는다(읽기 전용이므로 필요도 없다).
#
# **불변식: 이 스크립트는 로봇 상태를 절대 바꾸지 않는다.**
#   금지 — 재기동, 파일 쓰기, amixer 설정, killall, 모션 재생, 볼륨 변경.
#   허용 — ps / ls / cat / md5sum / df / amixer get / 로그 tail.
#   소리 재생조차 하지 않는다(로봇이 사람 옆에 있을 수 있다).
#
# 로봇은 **단일 공유 자원**이다. 다른 세션이 점유 중일 수 있으니, 이 프로브가
# 성공했다고 해서 배포 권한이 생기는 것은 아니다. 쓰기 작업은 사용자 확인을 받아라.
#
# 사용:
#   bash scripts/agent/robot-probe.sh              # 유선 우선, 실패 시 무선 폴백
#   bash scripts/agent/robot-probe.sh --host darwin-wifi
#   bash scripts/agent/robot-probe.sh --json
#
# 종료코드: 0=도달·정상 / 1=도달했으나 경고 / 2=도달 불가
# =====================================================================================
set -uo pipefail

SSH_BIN=/usr/bin/ssh
SSH_OPTS=(-n -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new)
HOSTS=(darwin darwin-wifi)
JSON=0
CUE_DIR=/robotis/Data/df-audio/cues
DEMO_DIR=/robotis/Linux/project/demo

while [ $# -gt 0 ]; do
  case "$1" in
    --host) HOSTS=("$2"); shift 2 ;;
    --json) JSON=1; shift ;;
    -h|--help) sed -n '2,40p' "$0"; exit 0 ;;
    *) echo "알 수 없는 인자: $1" >&2; exit 2 ;;
  esac
done

if [ -t 1 ] && [ "$JSON" = 0 ]; then
  C_OK=$'\033[32m'; C_WARN=$'\033[33m'; C_FAIL=$'\033[31m'; C_DIM=$'\033[2m'; C_0=$'\033[0m'
else
  C_OK=''; C_WARN=''; C_FAIL=''; C_DIM=''; C_0=''
fi

WARN=0; FAIL=0
declare -a JSON_ROWS=()

row() { # $1=level $2=key $3=msg
  local lvl="$1" key="$2" msg="$3"
  case "$lvl" in
    OK)   [ "$JSON" = 0 ] && printf "[ %sOK%s ] %-22s %s\n" "$C_OK" "$C_0" "$key" "$msg" ;;
    WARN) WARN=$((WARN+1)); [ "$JSON" = 0 ] && printf "[%sWARN%s] %-22s %s\n" "$C_WARN" "$C_0" "$key" "$msg" ;;
    FAIL) FAIL=$((FAIL+1)); [ "$JSON" = 0 ] && printf "[%sFAIL%s] %-22s %s\n" "$C_FAIL" "$C_0" "$key" "$msg" ;;
    info) [ "$JSON" = 0 ] && printf "%s[info]%s %-22s %s\n" "$C_DIM" "$C_0" "$key" "$msg" ;;
  esac
  JSON_ROWS+=("{\"level\":\"$lvl\",\"key\":\"$key\",\"msg\":$(printf '%s' "$msg" | python3 -c 'import json,sys;print(json.dumps(sys.stdin.read()))')}")
}

# --- 도달성: 유선 우선 -----------------------------------------------------------
HOST=""
for h in "${HOSTS[@]}"; do
  if "$SSH_BIN" "${SSH_OPTS[@]}" "$h" 'exit 0' >/dev/null 2>&1; then HOST="$h"; break; fi
done

if [ -z "$HOST" ]; then
  row FAIL robot.reach "도달 불가 (${HOSTS[*]}) — 전원/랜케이블/네트워크 확인. 무선은 유선 대비 ~166배 느리니 유선(darwin)을 우선하라"
  if [ "$JSON" = 1 ]; then printf '{"reachable":false,"rows":[%s]}\n' "$(IFS=,; echo "${JSON_ROWS[*]}")"; fi
  exit 2
fi
[ "$HOST" = "darwin" ] \
  && row OK robot.reach "유선 darwin (192.168.123.1) 도달" \
  || row WARN robot.reach "무선 $HOST 로 폴백 — 유선 대비 ~166배 느리다. 텔레메트리/배포는 유선 권장"

# 원격 명령 1회 왕복으로 전부 수집 (ssh 세션 수를 줄여 지연·실패면을 최소화)
REMOTE=$("$SSH_BIN" "${SSH_OPTS[@]}" "$HOST" "
  echo \"HOSTNAME=\$(hostname)\"
  echo \"UPTIME=\$(cut -d' ' -f1 /proc/uptime 2>/dev/null)\"
  echo \"DEMO_PID=\$(pgrep -x demo | head -1)\"
  echo \"DEMO_ETIME=\$(ps -eo etime,comm 2>/dev/null | grep -w demo | head -1 | awk '{print \$1}')\"
  echo \"DEMO_RSS=\$(ps -eo rss,comm 2>/dev/null | grep -w demo | head -1 | awk '{print \$1}')\"
  echo \"ZOMBIES=\$(ps -eo stat 2>/dev/null | grep -c '^Z')\"
  echo \"ZOMBIE_NAMES=\$(ps -eo stat,comm 2>/dev/null | awk '\$1 ~ /^Z/ {print \$2}' | sort -u | tr '\n' ' ')\"
  echo \"PILOT_MODE=\$(cat /tmp/df-pilot-mode 2>/dev/null)\"
  echo \"PROGRESS=\$(cat /tmp/df-pilot-progress 2>/dev/null)\"
  echo \"ESTOP_FLAG=\$([ -e /tmp/df-walklab-estop ] && echo present || echo absent)\"
  echo \"CUE_COUNT=\$(ls $CUE_DIR/*.wav 2>/dev/null | wc -l | tr -d ' ')\"
  echo \"DEMO_MD5=\$(md5sum $DEMO_DIR/demo 2>/dev/null | cut -d' ' -f1)\"
  echo \"BACKUPS=\$(ls -1 $DEMO_DIR/demo.bak-* 2>/dev/null | wc -l | tr -d ' ')\"
  echo \"DISK_PCT=\$(df -h / 2>/dev/null | tail -1 | awk '{print \$5}')\"
  echo \"MASTER=\$(timeout 5 amixer get Master 2>/dev/null | tail -1 | grep -o '\[[0-9]*%\]' | head -1)\"
  echo \"VOLT_DV=\$(awk '{print \$9}' /tmp/df-walklab-telemetry 2>/dev/null | head -1)\"
  echo \"LOGTAIL=\$(tail -3 /tmp/df-demo.log 2>/dev/null | tr '\n' '|')\"
" 2>/dev/null)

get() { printf '%s\n' "$REMOTE" | sed -n "s/^$1=//p" | head -1; }

row info robot.host "$(get HOSTNAME) via $HOST · uptime $(get UPTIME)s"

# --- demo 프로세스 ---------------------------------------------------------------
if [ -n "$(get DEMO_PID)" ]; then
  row OK robot.demo "demo 실행 중 pid=$(get DEMO_PID) etime=$(get DEMO_ETIME) rss=$(get DEMO_RSS)KB"
else
  row WARN robot.demo "demo 미실행 — walklab 조종/오디오 전부 불가. rc.local 부팅 훅 또는 수동 기동 필요"
fi

# --- 좀비: 공장 madplay 버그의 회귀 지표 ------------------------------------------
Z=$(get ZOMBIES); Z=${Z:-0}
if [ "$Z" = "0" ]; then
  row OK robot.zombies "좀비 0개 (AudioCue reap 정상)"
else
  row FAIL robot.zombies "좀비 ${Z}개 [$(get ZOMBIE_NAMES)] — madplay면 공장 PlayMP3 경로 부활, aplay면 AudioCue reap 회귀"
fi

# --- walklab 모드 ------------------------------------------------------------------
PM=$(get PILOT_MODE); PG=$(get PROGRESS)
if [ -n "$PG" ]; then
  row info robot.mode "progress=$PG pilot-mode='${PM:-(소비됨)}' — walklab 진입 시 /tmp/df-pilot-mode 는 unlink 된다(정상)"
else
  row info robot.mode "walklab progress 기록 없음 — 공식 데모 모드이거나 미기동"
fi

[ "$(get ESTOP_FLAG)" = "present" ] \
  && row WARN robot.estop "E-STOP flag 존재(/tmp/df-walklab-estop) — 로봇은 정지 유지 상태. Y(복구) 또는 rm 필요" \
  || row OK robot.estop "E-STOP flag 없음"

# --- 오디오 에셋 --------------------------------------------------------------------
CC=$(get CUE_COUNT); CC=${CC:-0}
LOCAL_CUES=0
if [ -d "$(dirname "$0")/../../tools/audio-cues/dist" ]; then
  LOCAL_CUES=$(ls "$(dirname "$0")/../../tools/audio-cues/dist"/*.wav 2>/dev/null | wc -l | tr -d ' ')
fi
if [ "$CC" = "0" ]; then
  row FAIL robot.cues "오디오 에셋 0개 — 전 큐 무음. scp tools/audio-cues/dist/*.wav darwin:$CUE_DIR/"
elif [ "$LOCAL_CUES" != "0" ] && [ "$CC" != "$LOCAL_CUES" ]; then
  row WARN robot.cues "로봇 ${CC}개 vs 로컬 dist ${LOCAL_CUES}개 — 배포 누락 가능. 재배포 권장"
else
  row OK robot.cues "오디오 에셋 ${CC}개"
fi

M=$(get MASTER)
case "$M" in
  "[86%]"|"[87%]"|"[88%]") row OK robot.volume "Master $M (~-9dB, 최적)" ;;
  "") row info robot.volume "볼륨 읽기 실패" ;;
  "[100%]") row WARN robot.volume "Master $M — 0dB 는 앰프 포화로 지직거린다. 86% 권장" ;;
  *) row WARN robot.volume "Master $M — 권장 86%. AudioCue::Init 이 매 기동 세팅하나 재부팅 후 미기동이면 66%(공장)" ;;
esac

# --- 배포 안전망 ---------------------------------------------------------------------
B=$(get BACKUPS); B=${B:-0}
[ "$B" -gt 0 ] \
  && row OK robot.backup "demo 백업본 ${B}개 — 롤백 가능" \
  || row WARN robot.backup "demo 백업본 없음 — 재배포 전 `cp -p demo demo.bak-\$(date +%Y%m%d-%H%M%S)` 를 먼저"

row info robot.binmd5 "demo md5=$(get DEMO_MD5 | cut -c1-12) · disk $(get DISK_PCT)"

V=$(get VOLT_DV)
if [ -n "$V" ] && [ "$V" != "0" ] 2>/dev/null; then
  VV=$(python3 -c "print(f'{$V/10:.1f}')" 2>/dev/null || echo "?")
  if python3 -c "import sys; sys.exit(0 if $V < 111 else 1)" 2>/dev/null; then
    row WARN robot.battery "배터리 ${VV}V — LiPo 3셀 저전압(<11.1V). 모션 전 충전/교체"
  else
    row OK robot.battery "배터리 ${VV}V"
  fi
else
  row info robot.battery "전압 미상(텔레메트리 없음 — walklab 미기동이거나 CM730 미주입)"
fi

LT=$(get LOGTAIL)
[ -n "$LT" ] && row info robot.log "$(printf '%s' "$LT" | tr '|' ' ' | cut -c1-150)"

# --- 요약 -----------------------------------------------------------------------------
if [ "$JSON" = 1 ]; then
  printf '{"reachable":true,"host":"%s","warn":%d,"fail":%d,"rows":[%s]}\n' \
    "$HOST" "$WARN" "$FAIL" "$(IFS=,; echo "${JSON_ROWS[*]}")"
else
  echo
  printf "  robot-probe(%s): WARN=%d FAIL=%d\n" "$HOST" "$WARN" "$FAIL"
  printf "  %s읽기 전용 — 로봇 상태를 바꾸지 않았다. 쓰기 작업은 사용자 확인 후.%s\n" "$C_DIM" "$C_0"
fi

[ "$FAIL" -gt 0 ] && exit 1
[ "$WARN" -gt 0 ] && exit 1
exit 0
