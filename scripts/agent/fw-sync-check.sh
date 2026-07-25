#!/usr/bin/env bash
# =====================================================================================
# scripts/agent/fw-sync-check.sh — 온보드 펌웨어 패치 "정본 판정기"
# =====================================================================================
# 이 체크가 존재하는 이유 (실제로 난 사고):
#
#   온보드 브로커리지 소스가 두 워크트리에 있다.
#     정본  : Darwin-gen2-wireless/firmware-patches/walklab-brokerage/   ← 로봇 md5 와 일치
#     stale : Darwin/firmware-patches/walklab-brokerage/                 ← 2026-06 이전 세대
#   Darwin 사본으로 작업/배포했다가 "고쳤는데 로봇에서 아무 일도 안 일어남"을 겪었다.
#   정량 근거: WalkLabBrokerage.cpp 1550 vs 2147줄, GamepadPilot.cpp 596 vs 957줄,
#   그리고 AudioCue.{h,cpp}·ModeButton.h·BrokerageActions.h·deploy-kick.sh·retime-kick.py
#   가 stale 사본엔 아예 없다.
#
# 이 스크립트가 잡는 것:
#   D1 정본 존재/브랜치 확인 (없으면 즉시 치명 — 다른 경로로 작업하면 안 된다)
#   D2 stale 사본 드리프트 목록 (기대값 = DIFFER. 놀랄 일이 아니라 확인해야 할 사실)
#   D3 ★stale 사본이 정본보다 최근에 수정됨★ → 누군가 틀린 트리에서 작업 중이다
#   D4 정본에만 있는 파일 목록 (= stale 사본이 통째로 모르는 기능)
#   D5 install-onboard.sh 회귀 위험: AudioCue 미배선 + PlayMP3 주입 잔존
#      → 지금 재설치하면 오디오가 깨지고 madplay 좀비가 되살아난다(알려진 미해결 결함)
#   D6 빌드 산출물(Mach-O) git 추적 여부 — 과거 커밋 사고
#   D7 미커밋 정본 경고 — 최신 소스가 git 밖에 있다. `git show`로 읽으면 틀린다.
#   D8 (옵션 --robot) 온보드 md5 대조 — 로봇에서 도는 게 정말 이 코드인가
#
# 의존성: bash 3.2, git, python3(--json 시), md5(macOS). 로봇 md5 는 --robot 일 때만.
# 종료코드: 0=정상, 1=경고, 2=치명
# 부작용 : 없음(읽기 전용). --robot 도 md5sum/ls 만 실행한다.
# =====================================================================================
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${DF_REPO:-$(cd -- "$SCRIPT_DIR/../.." && pwd)}"
GEN2="${DF_GEN2:-$(cd -- "$REPO_ROOT/.." && pwd)/Darwin-gen2-wireless}"

ROBOT_HOST="${DF_ROBOT_HOST:-darwin}"
ROBOT_HOST_FALLBACK="${DF_ROBOT_HOST_FALLBACK:-darwin-wifi}"
ROBOT_DEMO_DIR="${DF_ROBOT_DEMO_DIR:-/robotis/Linux/project/demo}"
SSH_BIN="/usr/bin/ssh"          # ★homebrew ssh 는 UseKeychain 을 거부한다 — 절대경로 고정
CONNECT_TIMEOUT=5

JSON=0; NO_COLOR=0; DO_ROBOT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --json) JSON=1 ;;
    --no-color) NO_COLOR=1 ;;
    --robot) DO_ROBOT=1 ;;
    --gen2) shift; GEN2="${1:-}" ;;
    --host) shift; ROBOT_HOST="${1:-darwin}"; ROBOT_HOST_FALLBACK="" ;;
    -h|--help) sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

CANON="$GEN2/firmware-patches/walklab-brokerage"
STALE="$REPO_ROOT/firmware-patches/walklab-brokerage"

RESULTS="$(mktemp -t df-fwsync)"
trap 'rm -f "$RESULTS" "$RESULTS".* 2>/dev/null || true' EXIT

if [ -t 1 ] && [ "$NO_COLOR" -eq 0 ] && [ "$JSON" -eq 0 ]; then
  C_OK=$'\033[32m'; C_WARN=$'\033[33m'; C_FAIL=$'\033[31m'; C_INFO=$'\033[90m'; C_OFF=$'\033[0m'
else
  C_OK=''; C_WARN=''; C_FAIL=''; C_INFO=''; C_OFF=''
fi
N_OK=0; N_WARN=0; N_FAIL=0; N_INFO=0

_rec() {
  local st="$1" id="$2" detail="$3"
  detail="$(printf '%s' "$detail" | tr '\t\n' '  ')"
  printf '%s\t%s\t%s\n' "$st" "$id" "$detail" >>"$RESULTS"
  [ "$JSON" -eq 1 ] && return 0
  case "$st" in
    OK)   printf '%s[ OK ]%s %-26s %s\n' "$C_OK" "$C_OFF" "$id" "$detail" ;;
    WARN) printf '%s[WARN]%s %-26s %s\n' "$C_WARN" "$C_OFF" "$id" "$detail" ;;
    FAIL) printf '%s[FAIL]%s %-26s %s\n' "$C_FAIL" "$C_OFF" "$id" "$detail" ;;
    INFO) printf '%s[info]%s %-26s %s\n' "$C_INFO" "$C_OFF" "$id" "$detail" ;;
  esac
  return 0
}
ok()   { _rec OK   "$1" "$2"; N_OK=$((N_OK+1)); }
warn() { _rec WARN "$1" "$2"; N_WARN=$((N_WARN+1)); }
fail() { _rec FAIL "$1" "$2"; N_FAIL=$((N_FAIL+1)); }
info() { _rec INFO "$1" "$2"; N_INFO=$((N_INFO+1)); }

md5of() { md5 -q "$1" 2>/dev/null || md5sum "$1" 2>/dev/null | cut -d' ' -f1; }

# ---------- D1. 정본 존재 --------------------------------------------------------
if [ ! -d "$CANON" ]; then
  fail "fw.canonical" "정본 없음: $CANON — DF_GEN2 또는 --gen2 로 경로를 지정하라"
  if [ "$JSON" -eq 0 ]; then printf '\n  fw-sync: 치명 — 정본 경로를 찾지 못했다.\n'; fi
  exit 2
fi
CANON_BRANCH="$(git -C "$GEN2" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
CANON_N=$(ls -1 "$CANON" 2>/dev/null | wc -l | tr -d ' ')
ok "fw.canonical" "정본 확인: $CANON (branch=$CANON_BRANCH, 항목 ${CANON_N}개)"
info "fw.rule" "온보드 소스 수정·배포는 오직 이 경로에서. Darwin/firmware-patches 는 편집 금지."

# ---------- D2/D3/D4. stale 사본 드리프트 ---------------------------------------
if [ ! -d "$STALE" ]; then
  ok "fw.stale_copy" "이 리포에 stale 사본이 없다 — 혼동 위험 없음"
else
  SAME=0; DIFF=0; ONLY_CANON=0; ONLY_STALE=""; NEWER_STALE=""
  DIFF_LIST=""
  for p in "$CANON"/*; do
    [ -f "$p" ] || continue
    f="$(basename "$p")"
    s="$STALE/$f"
    if [ ! -f "$s" ]; then
      ONLY_CANON=$((ONLY_CANON+1))
      continue
    fi
    if [ "$(md5of "$p")" = "$(md5of "$s")" ]; then
      SAME=$((SAME+1))
    else
      DIFF=$((DIFF+1))
      DIFF_LIST="$DIFF_LIST $f"
      # ★핵심: stale 쪽이 더 최근이면 누군가 틀린 트리에서 작업 중이다
      if [ "$s" -nt "$p" ]; then NEWER_STALE="$NEWER_STALE $f"; fi
    fi
  done
  for p in "$STALE"/*; do
    [ -f "$p" ] || continue
    f="$(basename "$p")"
    [ -f "$CANON/$f" ] || ONLY_STALE="$ONLY_STALE $f"
  done

  info "fw.drift" "정본대비 stale 사본: 동일 ${SAME} · 상이 ${DIFF} · 정본에만 ${ONLY_CANON}개(=stale 이 모르는 기능)"
  if [ "$DIFF" -gt 0 ] || [ "$ONLY_CANON" -gt 0 ]; then
    ok "fw.stale_copy" "Darwin 사본은 예상대로 STALE(구세대). 상이:${DIFF_LIST:- 없음} — 읽지도 배포하지도 말 것"
  else
    warn "fw.stale_copy" "두 사본이 완전 동일 — 정본 판정이 무의미해졌다(의도한 동기화인지 확인)"
  fi
  if [ -n "$NEWER_STALE" ]; then
    fail "fw.wrong_tree" "stale 사본이 정본보다 최근 수정됨:$NEWER_STALE → 틀린 워크트리에서 작업 중일 가능성. 변경을 $CANON 으로 옮겨라"
  else
    ok "fw.wrong_tree" "stale 사본에 최신 수정 흔적 없음"
  fi
  [ -n "$ONLY_STALE" ] && warn "fw.orphan_file" "정본에 없는 stale 전용 파일:$ONLY_STALE (삭제된 구파일 잔재)"
fi

# ---------- D5. install-onboard.sh 회귀 위험 ------------------------------------
INST="$CANON/install-onboard.sh"
if [ -f "$INST" ]; then
  MISSING_SRC=""
  for f in AudioCue.cpp AudioCue.h ModeButton.h BrokerageActions.h; do
    [ -f "$CANON/$f" ] || continue
    if ! grep -q -- "$f" "$INST" 2>/dev/null; then MISSING_SRC="$MISSING_SRC $f"; fi
  done
  HAS_AUDIO_O=0
  grep -q 'AudioCue\.o' "$INST" 2>/dev/null && HAS_AUDIO_O=1
  # 주의(2026-07-25): 단순 grep 은 **오탐**을 낸다. install-onboard.sh 는 공장 부팅
  # 안내를 AudioCue 로 치환하는 `sed` 를 담고 있고, 그 치환 **패턴**에 PlayMP3 문자열이
  # 들어 있다. 그건 제거 코드지 호출이 아니다. 실제 주입되는 C++ 호출만 세려면
  # sed 라인과 주석을 빼야 한다.
  MP3_N=$(grep 'PlayMP3' "$INST" 2>/dev/null \
          | grep -v '^[[:space:]]*#' \
          | grep -v 'sed -i' \
          | grep -c 'LinuxActionScript::PlayMP3' || true)
  MP3_N="${MP3_N:-0}"

  if [ -n "$MISSING_SRC" ] || [ "$HAS_AUDIO_O" -eq 0 ]; then
    warn "fw.install_audio" "install-onboard.sh 가 오디오 소스를 모른다 (미참조:${MISSING_SRC:- -}, AudioCue.o 주입=$HAS_AUDIO_O) → 재설치 시 링크 실패/오디오 회귀. 알려진 미해결 결함"
  else
    ok "fw.install_audio" "install-onboard.sh 가 오디오 소스/오브젝트를 배선함"
  fi
  if [ "$MP3_N" -gt 0 ]; then
    warn "fw.install_mp3" "install-onboard.sh 에 PlayMP3 참조 ${MP3_N}건 잔존 → 재설치하면 크래시하는 madplay 경로가 되살아난다(좀비 누적). 현재 배포 정본 main 은 main.cpp.audio-deployed"
  else
    ok "fw.install_mp3" "install-onboard.sh 에 PlayMP3 잔재 없음"
  fi
else
  warn "fw.install_audio" "install-onboard.sh 없음: $INST"
fi

# ---------- D6. 빌드 산출물 git 추적 --------------------------------------------
TRACKED_BIN=""
if git -C "$GEN2" rev-parse --git-dir >/dev/null 2>&1; then
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    abs="$GEN2/$rel"
    [ -f "$abs" ] || continue
    case "$(file -b "$abs" 2>/dev/null)" in
      *Mach-O*|*ELF*) TRACKED_BIN="$TRACKED_BIN $rel" ;;
    esac
  done <<EOF
$(git -C "$GEN2" ls-files 'firmware-patches/walklab-brokerage/tests/*' 2>/dev/null || true)
EOF
fi
if [ -n "$TRACKED_BIN" ]; then
  warn "fw.tracked_binary" "테스트 바이너리가 git 에 추적됨:$TRACKED_BIN — .gitignore 정리 커밋 전이다(과거 Mach-O 커밋 사고)"
else
  ok "fw.tracked_binary" "펌웨어 테스트 바이너리 git 미추적"
fi

# ---------- D7. 미커밋 정본 ------------------------------------------------------
if git -C "$GEN2" rev-parse --git-dir >/dev/null 2>&1; then
  DIRTY_N=$(git -C "$GEN2" status --porcelain -- firmware-patches/walklab-brokerage 2>/dev/null | wc -l | tr -d ' ')
  if [ "$DIRTY_N" -gt 0 ]; then
    warn "fw.uncommitted" "정본 ${DIRTY_N}개 파일이 미커밋/미추적 — 워킹트리를 읽어라. git show/GitHub 는 현실을 반영하지 않는다"
  else
    ok "fw.uncommitted" "정본이 커밋 상태와 일치"
  fi
fi

# ---------- D8. 온보드 md5 대조 (옵션) ------------------------------------------
if [ "$DO_ROBOT" -eq 1 ]; then
  # ★로봇 접속 규약: /usr/bin/ssh + alias(-i 금지: 알고리즘 옵션이 빠져 Permission denied)
  #   + BatchMode(프롬프트 금지) + -n(stdin 분리) + 원격 timeout.
  pick_host() {
    local h
    for h in "$ROBOT_HOST" "$ROBOT_HOST_FALLBACK"; do
      [ -n "$h" ] || continue
      if "$SSH_BIN" -n -o BatchMode=yes -o ConnectTimeout="$CONNECT_TIMEOUT" "$h" 'timeout 5 true' >/dev/null 2>&1; then
        printf '%s' "$h"; return 0
      fi
    done
    return 1
  }
  if ! HOST="$(pick_host)"; then
    warn "fw.robot_md5" "로봇 도달 불가($ROBOT_HOST/$ROBOT_HOST_FALLBACK) — 온보드 md5 대조 건너뜀"
  else
    FILES=""
    for f in WalkLabBrokerage.cpp WalkLabBrokerage.h GamepadPilot.cpp GamepadPilot.h \
             WalkLabTransport.cpp WalkLabTransport.h AudioCue.cpp AudioCue.h \
             ModeButton.h BrokerageActions.h; do
      [ -f "$CANON/$f" ] && FILES="$FILES $f"
    done
    REMOTE_OUT="$("$SSH_BIN" -n -o BatchMode=yes -o ConnectTimeout="$CONNECT_TIMEOUT" "$HOST" \
      "timeout 20 /bin/sh -c 'cd $ROBOT_DEMO_DIR && md5sum$FILES 2>/dev/null'" 2>/dev/null || true)"
    if [ -z "$REMOTE_OUT" ]; then
      warn "fw.robot_md5" "온보드 md5 수집 실패(경로 $ROBOT_DEMO_DIR 확인) — host=$HOST"
    else
      MISMATCH=""; ABSENT=""; MATCH=0
      for f in $FILES; do
        rmd5="$(printf '%s\n' "$REMOTE_OUT" | awk -v n="$f" '$2==n {print $1}' | head -1)"
        if [ -z "$rmd5" ]; then ABSENT="$ABSENT $f"; continue; fi
        if [ "$rmd5" = "$(md5of "$CANON/$f")" ]; then MATCH=$((MATCH+1)); else MISMATCH="$MISMATCH $f"; fi
      done
      if [ -n "$MISMATCH" ]; then
        fail "fw.robot_md5" "온보드≠정본:$MISMATCH (host=$HOST) → 로봇에서 본 거동은 이 코드가 아니다. 재배포+재기동 필요"
      else
        ok "fw.robot_md5" "온보드 소스 ${MATCH}개 정본과 일치 (host=$HOST)"
      fi
      [ -n "$ABSENT" ] && warn "fw.robot_absent" "로봇에 없는 정본 파일:$ABSENT — 미배포 기능"
    fi
  fi
else
  info "fw.robot_md5" "로봇 대조 생략(기본). 필요하면 --robot — 로봇은 단일 공유 자원이니 소유권 확인 후"
fi

# ---------- 종료 -----------------------------------------------------------------
STATUS=0
[ "$N_WARN" -gt 0 ] && STATUS=1
[ "$N_FAIL" -gt 0 ] && STATUS=2

if [ "$JSON" -eq 1 ]; then
  python3 - "$RESULTS" "$STATUS" "$CANON" "$STALE" <<'PY'
import json, sys, time
rows = []
with open(sys.argv[1], encoding='utf-8') as fh:
    for line in fh:
        p = line.rstrip('\n').split('\t')
        if len(p) >= 3:
            rows.append({'status': p[0], 'id': p[1], 'detail': p[2]})
summary = {k: sum(1 for r in rows if r['status'] == k) for k in ('OK', 'WARN', 'FAIL', 'INFO')}
print(json.dumps({
    'schema': 'df-agent-fw-sync-check/1',
    'generated_at': time.strftime('%Y-%m-%dT%H:%M:%S%z'),
    'canonical': sys.argv[3], 'stale_copy': sys.argv[4],
    'exit': int(sys.argv[2]), 'summary': summary, 'checks': rows,
}, ensure_ascii=False, indent=2))
PY
else
  printf '\n  fw-sync: OK=%d WARN=%d FAIL=%d (exit %d)\n' "$N_OK" "$N_WARN" "$N_FAIL" "$STATUS"
  printf '  정본=%s\n' "$CANON"
fi
exit "$STATUS"
