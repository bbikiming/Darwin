#!/usr/bin/env bash
# =====================================================================================
# scripts/agent/audio-cues-check.sh — OP2 음성 큐 카탈로그/에셋 무결성 검사
# =====================================================================================
# 이 체크가 존재하는 이유 (막으려는 사고):
#
#  1) cue_id 중복 → 렌더 산출물이 조용히 덮어써진다. 실제로 `oops` id 충돌로
#     카탈로그 49행이 dist 48파일이 된 적이 있다(현재는 `oops_motion`으로 분리).
#  2) 카탈로그↔dist 비대칭 → 로봇에서 런타임 "asset missing"으로 무음.
#     로봇엔 TTS 엔진이 없다. 사전 렌더 WAV가 전부다. 없으면 그냥 안 들린다.
#  3) 피크 > -2dBFS → OP2 앰프 포화(찢어지는 소리). render.sh 의 불변식이며
#     `alimiter level=0` 을 빠뜨리면 오토레벨이 0dBFS까지 밀어올린다.
#  4) 코드가 부르는 cue_id 가 카탈로그에 없음 → 그 상황에서만 무음.
#     `ActionSideToCue()` 는 D-패드/킥 10액션을 문자열로 매핑하므로 소스 grep이
#     유일한 교차검증 수단이다. (설계문서 §4 표는 stale — 문서의 `oops`,
#     `boot_ready`, `fall_detected` 등은 실제 id 와 다르다. 정본은 cues.tsv + 소스.)
#  5) manifest.tsv sha256 불일치 → 온보드 배포본과 로컬이 다른데 모르고 넘어간다.
#
# 정본 위치가 두 리포에 쪼개져 있다는 점도 이 스크립트가 흡수한다:
#   - 카탈로그/에셋 : Darwin/tools/audio-cues/           (이 리포)
#   - 재생 코드     : Darwin-gen2-wireless/firmware-patches/walklab-brokerage/
# 한쪽만 보면 절반만 검증된다.
#
# 의존성: bash 3.2, python3, git(불요), macOS 기본 도구. ffmpeg 불요
#         (피크는 python3 stdlib `wave`+`array` 로 직접 계산한다).
# 종료코드: 0=정상, 1=경고, 2=치명(필수 경로/도구 없음, 무결성 위반)
# 부작용 : 없음(읽기 전용). 로봇 접속 없음.
# =====================================================================================
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${DF_REPO:-$(cd -- "$SCRIPT_DIR/../.." && pwd)}"
GEN2="${DF_GEN2:-$(cd -- "$REPO_ROOT/.." && pwd)/Darwin-gen2-wireless}"

CUE_DIR="$REPO_ROOT/tools/audio-cues"
CATALOG="$CUE_DIR/cues.tsv"
DIST="$CUE_DIR/dist"
MANIFEST="$DIST/manifest.tsv"
FW="$GEN2/firmware-patches/walklab-brokerage"

PEAK_LIMIT_DB="-2.0"

JSON=0
NO_COLOR=0
while [ $# -gt 0 ]; do
  case "$1" in
    --json) JSON=1 ;;
    --no-color) NO_COLOR=1 ;;
    --gen2) shift; GEN2="${1:-}"; FW="$GEN2/firmware-patches/walklab-brokerage" ;;
    -h|--help)
      sed -n '2,40p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

# ---------- 결과 수집 ------------------------------------------------------------
RESULTS="$(mktemp -t df-audio-check)"
trap 'rm -f "$RESULTS" "$RESULTS".* 2>/dev/null || true' EXIT

if [ -t 1 ] && [ "$NO_COLOR" -eq 0 ] && [ "$JSON" -eq 0 ]; then
  C_OK=$'\033[32m'; C_WARN=$'\033[33m'; C_FAIL=$'\033[31m'; C_INFO=$'\033[90m'; C_OFF=$'\033[0m'
else
  C_OK=''; C_WARN=''; C_FAIL=''; C_INFO=''; C_OFF=''
fi

N_OK=0; N_WARN=0; N_FAIL=0; N_INFO=0

_rec() { # status id detail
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

# ---------- 0. 전제 --------------------------------------------------------------
if ! command -v python3 >/dev/null 2>&1; then
  fail "audio.python3" "python3 없음 — 피크/카탈로그 검사 불가"
  echo "FATAL: python3 required" >&2
  exit 2
fi
if [ ! -f "$CATALOG" ]; then
  fail "audio.catalog" "카탈로그 없음: $CATALOG (tools/audio-cues 는 미커밋 — 다른 워크트리엔 없다)"
  exit 2
fi
if [ ! -d "$DIST" ]; then
  fail "audio.dist" "렌더 산출물 없음: $DIST — render.sh 를 돌려야 한다(주의: rm -rf dist 전량 재렌더)"
  exit 2
fi

# ---------- 1. 카탈로그 파싱 -----------------------------------------------------
# cues.tsv 형식: cue_id <TAB> group <TAB> 한국어 대사 <TAB> 비고   ('#' 주석/빈 줄 무시)
CAT_IDS="$RESULTS.catids"
awk -F'\t' '!/^#/ && NF>=3 && $1!="" {print $1}' "$CATALOG" | sort >"$CAT_IDS"
CAT_N=$(wc -l <"$CAT_IDS" | tr -d ' ')

DIST_IDS="$RESULTS.distids"
( cd "$DIST" && ls -1 *.wav 2>/dev/null || true ) | sed 's/\.wav$//' | sort >"$DIST_IDS"
DIST_N=$(wc -l <"$DIST_IDS" | tr -d ' ')

info "audio.counts" "카탈로그 ${CAT_N}행 · dist ${DIST_N}개 wav"

# ---------- 2. cue_id 중복 -------------------------------------------------------
DUPS="$(uniq -d <"$CAT_IDS" | tr '\n' ' ' | sed 's/ $//')"
if [ -n "$DUPS" ]; then
  fail "audio.dup_id" "cue_id 중복: $DUPS — 렌더가 서로 덮어쓴다(과거 oops 충돌 사고)"
else
  ok "audio.dup_id" "cue_id 중복 없음 (${CAT_N}개 유일)"
fi

# ---------- 3. 카탈로그 ↔ dist 대칭 ---------------------------------------------
MISSING="$(comm -23 "$CAT_IDS" "$DIST_IDS" | tr '\n' ' ' | sed 's/ $//')"
EXTRA="$(comm -13 "$CAT_IDS" "$DIST_IDS" | tr '\n' ' ' | sed 's/ $//')"
if [ -n "$MISSING" ]; then
  fail "audio.missing_wav" "카탈로그에 있는데 렌더 안 됨: $MISSING → 로봇에서 무음"
else
  ok "audio.missing_wav" "카탈로그 전 항목이 dist 에 존재"
fi
if [ -n "$EXTRA" ]; then
  warn "audio.orphan_wav" "카탈로그에 없는 wav: $EXTRA → 배포되지만 아무도 안 부른다"
else
  ok "audio.orphan_wav" "고아 wav 없음"
fi

# ---------- 4. manifest sha256 ---------------------------------------------------
if [ -f "$MANIFEST" ]; then
  MAN_OUT="$(cd "$DIST" && python3 - "$MANIFEST" <<'PY'
import hashlib, os, sys
man = sys.argv[1]
bad = []
rows = 0
with open(man, encoding='utf-8') as fh:
    for line in fh:
        parts = line.rstrip('\n').split('\t')
        if len(parts) < 4 or parts[0] in ('cue_id', '') or parts[0].startswith('#'):
            continue
        rows += 1
        cid, _grp, _dur, sha = parts[0], parts[1], parts[2], parts[3].strip()
        path = cid + '.wav'
        if not os.path.isfile(path):
            bad.append(cid + ':MISSING'); continue
        h = hashlib.sha256()
        with open(path, 'rb') as f:
            for chunk in iter(lambda: f.read(1 << 16), b''):
                h.update(chunk)
        if h.hexdigest() != sha:
            bad.append(cid + ':SHA')
print('%d\t%s' % (rows, ','.join(bad[:12])))
PY
)"
  MAN_ROWS="$(printf '%s' "$MAN_OUT" | cut -f1)"
  MAN_BAD="$(printf '%s' "$MAN_OUT" | cut -f2)"
  if [ -n "$MAN_BAD" ]; then
    fail "audio.manifest" "manifest 불일치: $MAN_BAD — 온보드 배포본과 로컬이 다를 수 있다"
  else
    ok "audio.manifest" "manifest ${MAN_ROWS}행 sha256 전수 일치"
  fi
else
  warn "audio.manifest" "manifest.tsv 없음 — 배포 검증 기준선이 사라진다"
fi

# ---------- 5. 피크 ≤ -2dBFS -----------------------------------------------------
PEAK_OUT="$(cd "$DIST" && python3 - "$PEAK_LIMIT_DB" <<'PY'
import array, glob, math, sys, wave
limit = float(sys.argv[1])
over, worst, worst_db, skipped = [], None, -999.0, []
for path in sorted(glob.glob('*.wav')):
    try:
        w = wave.open(path, 'rb')
    except Exception as exc:                      # 손상 파일도 결함이다
        skipped.append('%s(%s)' % (path, type(exc).__name__)); continue
    try:
        sw, n = w.getsampwidth(), w.getnframes()
        raw = w.readframes(n)
    finally:
        w.close()
    if sw != 2:                                   # 파이프라인은 16-bit 고정
        skipped.append('%s(%dbit)' % (path, sw * 8)); continue
    a = array.array('h')
    a.frombytes(raw[:len(raw) // 2 * 2])
    pk = max((abs(x) for x in a), default=0)
    db = -99.0 if pk == 0 else 20 * math.log10(pk / 32768.0)
    if db > worst_db:
        worst, worst_db = path, db
    if db > limit:
        over.append('%s(%.1f)' % (path, db))
print('%s\t%.2f\t%s\t%s' % (worst or '-', worst_db, ','.join(over[:12]), ','.join(skipped[:6])))
PY
)"
PK_FILE="$(printf '%s' "$PEAK_OUT" | cut -f1)"
PK_DB="$(printf '%s' "$PEAK_OUT" | cut -f2)"
PK_OVER="$(printf '%s' "$PEAK_OUT" | cut -f3)"
PK_SKIP="$(printf '%s' "$PEAK_OUT" | cut -f4)"
if [ -n "$PK_OVER" ]; then
  fail "audio.peak" "피크 ${PEAK_LIMIT_DB}dBFS 초과: $PK_OVER — 앰프 포화(alimiter level=0 확인)"
else
  ok "audio.peak" "전 큐 피크 ≤ ${PEAK_LIMIT_DB}dBFS (최대 ${PK_DB}dBFS @ ${PK_FILE})"
fi
[ -n "$PK_SKIP" ] && warn "audio.peak_skip" "검사 못 한 파일: $PK_SKIP (16-bit PCM 아님/손상)"

# ---------- 6. 코드 cue 리터럴 ⊆ 카탈로그 ---------------------------------------
# 소스에서 실제로 재생하는 문자열만 뽑는다.
#   - `.Play(` 가 있는 줄의 모든 "소문자_숫자" 리터럴  (삼항 `bt ? "a" : "b"` 포함)
#   - ActionSideToCue() 블록의 return 리터럴          (D-패드/킥 10액션)
# `VisionMode::Play(x)` 같은 무관 호출은 점(.) 요구와 리터럴 요구로 자동 배제된다.
if [ -d "$FW" ]; then
  CODE_IDS="$RESULTS.codeids"
  python3 - "$FW" <<'PY' | sort -u >"$CODE_IDS"
import os, re, sys
root = sys.argv[1]
lit = re.compile(r'"([a-z0-9_]+)"')
ids = set()
for name in sorted(os.listdir(root)):
    if not (name.endswith('.cpp') or name.endswith('.h') or name.endswith('.audio-deployed')):
        continue
    path = os.path.join(root, name)
    try:
        text = open(path, encoding='utf-8', errors='replace').read()
    except OSError:
        continue
    for line in text.splitlines():
        if '.Play(' in line:
            ids.update(lit.findall(line))
    m = re.search(r'ActionSideToCue\s*\([^)]*\)\s*\{(.*?)\n\}', text, re.S)
    if m:
        ids.update(re.findall(r'return\s+"([a-z0-9_]+)"', m.group(1)))
ids.discard('')
for i in sorted(ids):
    print(i)
PY
  CODE_N=$(wc -l <"$CODE_IDS" | tr -d ' ')
  UNRESOLVED="$(comm -23 "$CODE_IDS" "$CAT_IDS" | tr '\n' ' ' | sed 's/ $//')"
  UNUSED="$(comm -13 "$CODE_IDS" "$CAT_IDS" | tr '\n' ' ' | sed 's/ $//')"
  if [ "$CODE_N" -eq 0 ]; then
    warn "audio.code_scan" "정본 소스에서 cue 리터럴을 못 찾음 ($FW) — 경로/버전 확인"
  elif [ -n "$UNRESOLVED" ]; then
    fail "audio.code_cue" "코드가 부르는데 카탈로그에 없는 cue: $UNRESOLVED → 그 상황에서만 무음"
  else
    ok "audio.code_cue" "코드 cue ${CODE_N}종 전부 카탈로그에 존재 (정본=$FW)"
  fi
  [ -n "$UNUSED" ] && info "audio.unused_cue" "에셋만 있고 코드 미배선(결함 아님): $UNUSED"
else
  warn "audio.code_cue" "정본 펌웨어 경로 없음: $FW — 코드↔카탈로그 대조 건너뜀(--gen2 로 지정)"
fi

# ---------- 7. segcheck (msync 비트 정렬) ---------------------------------------
if [ -f "$CUE_DIR/segcheck.py" ]; then
  if ( cd "$CUE_DIR" && python3 segcheck.py >"$RESULTS.seg" 2>&1 ); then
    ok "audio.segcheck" "msync 큐 발화 구간이 모션 비트에 안착 (segcheck.py exit 0)"
  else
    warn "audio.segcheck" "segcheck.py 실패 — 대사 수정 후 slnc 재조정 필요 ($(tail -1 "$RESULTS.seg" | cut -c1-80))"
  fi
else
  info "audio.segcheck" "segcheck.py 없음 — msync 정렬 미검증"
fi

# ---------- 종료 -----------------------------------------------------------------
STATUS=0
[ "$N_WARN" -gt 0 ] && STATUS=1
[ "$N_FAIL" -gt 0 ] && STATUS=2

if [ "$JSON" -eq 1 ]; then
  python3 - "$RESULTS" "$STATUS" <<'PY'
import json, sys, time
rows = []
with open(sys.argv[1], encoding='utf-8') as fh:
    for line in fh:
        p = line.rstrip('\n').split('\t')
        if len(p) >= 3:
            rows.append({'status': p[0], 'id': p[1], 'detail': p[2]})
summary = {k: sum(1 for r in rows if r['status'] == k) for k in ('OK', 'WARN', 'FAIL', 'INFO')}
print(json.dumps({
    'schema': 'df-agent-audio-cues-check/1',
    'generated_at': time.strftime('%Y-%m-%dT%H:%M:%S%z'),
    'exit': int(sys.argv[2]),
    'summary': summary,
    'checks': rows,
}, ensure_ascii=False, indent=2))
PY
else
  printf '\n  audio-cues: OK=%d WARN=%d FAIL=%d (exit %d)\n' "$N_OK" "$N_WARN" "$N_FAIL" "$STATUS"
fi
exit "$STATUS"
