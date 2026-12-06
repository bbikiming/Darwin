#!/usr/bin/env bash
# =====================================================================================
# scripts/agent/doctor.sh — 에이전트 진입 진단 (한 방으로 "지금 어디에 서 있는가")
# =====================================================================================
# 이 스크립트가 존재하는 이유:
#
#   이 프로젝트는 **워크트리 8개 · 브랜치 다중 · 정본이 리포별로 갈린** 구조다.
#   새 에이전트가 가장 자주 그리고 가장 비싸게 틀리는 것이 "내가 지금 정본에 있는가"다.
#   실제로 난 사고:
#     · Darwin/firmware-patches 로 작업 → 로봇에 아무 변화 없음(그 사본은 구세대)
#     · 현재 브랜치로 Mac 앱 빌드 → 49커밋 빠진 구앱
#     · fresh worktree 빌드 → 3D 뷰포트에 로봇이 안 보임(STL gitignore)
#   전부 30초짜리 확인으로 막을 수 있었다. 그 30초를 이 스크립트가 대신한다.
#
# **로봇 접근은 기본 OFF.** 로봇은 단일 공유 자원이고 다른 세션이 점유 중일 수 있다.
# 필요할 때만 `--robot` 으로 명시 호출한다(그래도 읽기 전용 프로브만 돈다).
#
# 사용:
#   bash scripts/agent/doctor.sh              # 로컬만 (권장 기본)
#   bash scripts/agent/doctor.sh --robot      # + 로봇 읽기전용 프로브
#   bash scripts/agent/doctor.sh --full       # + 호스트 유닛테스트 실행(느림)
#   bash scripts/agent/doctor.sh --json
#
# 종료코드: 0=정상 / 1=경고 있음 / 2=치명(작업 전 반드시 해결)
# =====================================================================================
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
MAIN="$(cd "$HERE/../.." && pwd)"
# 정본 워크트리는 이 리포의 형제 디렉터리다. 절대경로를 박아 두면 리포를 옮길 때
# (Documents → /Volumes/DATA) 진단 자체가 거짓 FAIL 을 낸다.
FW_REPO="${DF_FW_REPO:-$(dirname "$MAIN")/Darwin-gen2-wireless}"
FW_DIR="$FW_REPO/firmware-patches/walklab-brokerage"

WITH_ROBOT=0; FULL=0; JSON=0
while [ $# -gt 0 ]; do
  case "$1" in
    --robot) WITH_ROBOT=1; shift ;;
    --full)  FULL=1; shift ;;
    --json)  JSON=1; shift ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "알 수 없는 인자: $1" >&2; exit 2 ;;
  esac
done

if [ -t 1 ] && [ "$JSON" = 0 ]; then
  C_OK=$'\033[32m'; C_WARN=$'\033[33m'; C_FAIL=$'\033[31m'; C_DIM=$'\033[2m'; C_HDR=$'\033[1m'; C_0=$'\033[0m'
else C_OK=''; C_WARN=''; C_FAIL=''; C_DIM=''; C_HDR=''; C_0=''; fi

WARN=0; FAIL=0
declare -a ROWS=()
row() {
  local lvl="$1" key="$2" msg="$3"
  case "$lvl" in
    OK)   [ "$JSON" = 0 ] && printf "[ %sOK%s ] %-20s %s\n" "$C_OK" "$C_0" "$key" "$msg" ;;
    WARN) WARN=$((WARN+1)); [ "$JSON" = 0 ] && printf "[%sWARN%s] %-20s %s\n" "$C_WARN" "$C_0" "$key" "$msg" ;;
    FAIL) FAIL=$((FAIL+1)); [ "$JSON" = 0 ] && printf "[%sFAIL%s] %-20s %s\n" "$C_FAIL" "$C_0" "$key" "$msg" ;;
    info) [ "$JSON" = 0 ] && printf "%s[info]%s %-20s %s\n" "$C_DIM" "$C_0" "$key" "$msg" ;;
  esac
  ROWS+=("{\"level\":\"$lvl\",\"key\":\"$key\",\"msg\":$(printf '%s' "$msg" | python3 -c 'import json,sys;print(json.dumps(sys.stdin.read()))')}")
}
hdr() { [ "$JSON" = 0 ] && printf "\n%s── %s%s\n" "$C_HDR" "$1" "$C_0"; }

# =====================================================================================
hdr "1. 워크트리 · 브랜치"
# =====================================================================================
cd "$MAIN" 2>/dev/null || { echo "리포 경로 없음: $MAIN" >&2; exit 2; }
BR="$(git branch --show-current 2>/dev/null || echo '?')"
DEFAULT_BR="$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')"
DEFAULT_BR="${DEFAULT_BR:-claude/robotis-darwin-op-setup-oyzTi}"
row info wt.here "작업 위치 $MAIN (branch=$BR)"
row info wt.default "기본 브랜치 = $DEFAULT_BR  ※ 'main' 이 아니다"

if [ -d "$FW_REPO" ]; then
  FW_BR="$(git -C "$FW_REPO" branch --show-current 2>/dev/null || echo '?')"
  AHEAD_BEHIND="$(git -C "$FW_REPO" rev-list --left-right --count "origin/$DEFAULT_BR...HEAD" 2>/dev/null || echo '? ?')"
  row OK wt.mainline "펌웨어/Mac앱 정본 = $FW_REPO (branch=$FW_BR, default대비 -$(echo $AHEAD_BEHIND | awk '{print $1}')/+$(echo $AHEAD_BEHIND | awk '{print $2}'))"
else
  row FAIL wt.mainline "정본 워크트리 없음: $FW_REPO — 온보드 작업 불가"
fi

WT_COUNT=$(git worktree list 2>/dev/null | wc -l | tr -d ' ')
row info wt.count "워크트리 ${WT_COUNT}개 (.claude/worktrees 세션 트리 포함 — 대부분 오래된 스냅샷이니 참조 금지)"

# =====================================================================================
hdr "2. 정본 판정 — 이게 가장 자주 틀린다"
# =====================================================================================
if [ -d "$MAIN/firmware-patches/walklab-brokerage" ] && [ -d "$FW_DIR" ]; then
  A=$(wc -l < "$MAIN/firmware-patches/walklab-brokerage/WalkLabBrokerage.cpp" 2>/dev/null | tr -d ' ')
  B=$(wc -l < "$FW_DIR/WalkLabBrokerage.cpp" 2>/dev/null | tr -d ' ')
  if [ "${A:-0}" != "${B:-0}" ]; then
    row WARN fw.copy "이 리포의 firmware-patches 는 STALE (${A}줄 vs 정본 ${B}줄) — **편집·배포 금지**"
  else
    row info fw.copy "firmware-patches 사본 라인수 동일 (${A}) — 그래도 정본은 $FW_DIR"
  fi
else
  row info fw.copy "이 리포엔 firmware-patches 사본 없음 (정상)"
fi
row info fw.rule "온보드 C++ 수정은 오직 $FW_DIR — 로봇 md5 와 일치하는 유일한 경로"

# =====================================================================================
hdr "3. 미커밋 상태 — 워킹트리를 읽어라"
# =====================================================================================
for R in "$MAIN" "$FW_REPO"; do
  [ -d "$R" ] || continue
  N=$(git -C "$R" status --porcelain 2>/dev/null | wc -l | tr -d ' ')
  NAME=$(basename "$R")
  if [ "${N:-0}" -gt 0 ]; then
    row WARN "git.$NAME" "미커밋/미추적 ${N}건 — git show·GitHub 는 현실을 반영하지 않는다. 워킹트리가 진실"
  else
    row OK "git.$NAME" "클린"
  fi
done

# =====================================================================================
hdr "4. 하위 체크 위임"
# =====================================================================================
if [ -x "$HERE/fw-sync-check.sh" ]; then
  if bash "$HERE/fw-sync-check.sh" >/tmp/df-doctor-fw.log 2>&1; then
    row OK sub.fwsync "fw-sync-check 통과"
  else
    row WARN sub.fwsync "fw-sync-check 경고/실패 — 상세: bash scripts/agent/fw-sync-check.sh"
  fi
else row info sub.fwsync "fw-sync-check.sh 없음"; fi

if [ -x "$HERE/audio-cues-check.sh" ]; then
  if bash "$HERE/audio-cues-check.sh" >/tmp/df-doctor-audio.log 2>&1; then
    row OK sub.audio "audio-cues-check 통과"
  else
    row WARN sub.audio "audio-cues-check 경고/실패 — 상세: bash scripts/agent/audio-cues-check.sh"
  fi
else row info sub.audio "audio-cues-check.sh 없음"; fi

# =====================================================================================
hdr "5. 빌드·테스트 진입점"
# =====================================================================================
for T in git python3 cargo swift ffmpeg; do
  command -v "$T" >/dev/null 2>&1 || row WARN "tool.$T" "$T 없음 — 일부 작업 불가"
done
[ -d "$FW_DIR/tests" ] \
  && row info test.fw "온보드 호스트 테스트: make -C $FW_DIR/tests  (C++03 게이트, 로봇 불요 — 가장 싼 사전 검증)" \
  || row WARN test.fw "온보드 테스트 디렉터리 없음"
row info test.swift "Swift 테스트는 **serial** 로만: swift test --package-path app/ui/DarwinForge (병렬 시 UserDefaults 오염)"

if [ "$FULL" = 1 ] && [ -d "$FW_DIR/tests" ]; then
  if make -C "$FW_DIR/tests" >/tmp/df-doctor-tests.log 2>&1; then
    row OK test.run "온보드 호스트 테스트 전부 통과"
  else
    row FAIL test.run "온보드 호스트 테스트 실패 — /tmp/df-doctor-tests.log"
  fi
fi

# =====================================================================================
if [ "$WITH_ROBOT" = 1 ]; then
hdr "6. 로봇 (읽기 전용)"
  if [ -x "$HERE/robot-probe.sh" ]; then
    bash "$HERE/robot-probe.sh" || true
  else row WARN sub.robot "robot-probe.sh 없음"; fi
else
  hdr "6. 로봇"
  row info robot.skip "생략 (기본). 로봇은 단일 공유 자원 — 소유권 확인 후 --robot"
fi

# =====================================================================================
if [ "$JSON" = 1 ]; then
  printf '{"warn":%d,"fail":%d,"branch":"%s","mainline":"%s","rows":[%s]}\n' \
    "$WARN" "$FAIL" "$BR" "$FW_REPO" "$(IFS=,; echo "${ROWS[*]}")"
else
  echo
  printf "  %sdoctor: WARN=%d FAIL=%d%s\n" "$C_HDR" "$WARN" "$FAIL" "$C_0"
  printf "  다음 읽을 것: %sdocs/agents/README.md%s\n" "$C_HDR" "$C_0"
fi
[ "$FAIL" -gt 0 ] && exit 2
[ "$WARN" -gt 0 ] && exit 1
exit 0
