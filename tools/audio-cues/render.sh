#!/bin/bash
# DarwinForge 음성 큐 렌더러
#   cues.tsv → dist/<cue_id>.wav (22.05kHz mono 16-bit) + manifest.tsv
#
# 체인 A (2026-07-25 실기 청취 확정):
#   필터 없음 + 앞뒤 무음 트림 + 피크 -3dBFS 리미팅.
#   근거 — `say -v Yuna` 출력의 무음 구간 노이즈 플로어가 -90.3dB(16bit 바닥 -96dB)라
#   지울 노이즈가 애초에 없다. afftdn 은 아티팩트만 더한다.
set -euo pipefail
cd "$(dirname "$0")"

VOICE="${DF_VOICE:-Yuna}"
RATE="${DF_RATE:-175}"
OUT="${DF_OUT:-dist}"

command -v ffmpeg >/dev/null || { echo "ffmpeg 필요 (brew install ffmpeg)" >&2; exit 1; }

SR="silenceremove=start_periods=1:start_threshold=-50dB:start_silence=0.02:detection=peak"
TRIM_HEAD="$SR"
TRIM_TAIL="areverse,$SR,areverse"
# level=0 필수 — alimiter 오토레벨이 켜져 있으면 0dBFS 까지 밀어올려 앰프를 포화시킨다.
TAIL="alimiter=limit=0.708:level=0,aresample=22050"
# 일반 큐: 앞뒤 무음 모두 트림.
CHAIN="$TRIM_HEAD,$TRIM_TAIL,$TAIL"
# msync(모션 동기) 큐: **선두 무음을 보존**한다 — [[slnc]] 로 넣은 선두 무음이 곧
# 모션 비트 정렬값이라, 트림하면 대사가 통째로 앞당겨져 동기가 깨진다.
CHAIN_MSYNC="$TRIM_TAIL,$TAIL"

rm -rf "$OUT"; mkdir -p "$OUT" .work
: > "$OUT/manifest.tsv"
printf 'cue_id\tgroup\tduration_s\tsha256\n' >> "$OUT/manifest.tsv"

n=0
while IFS=$'\t' read -r id grp text _rest; do
  case "$id" in ''|\#*) continue ;; esac
  [ -z "${text:-}" ] && continue
  say -v "$VOICE" -r "$RATE" -o ".work/$id.aiff" "$text"
  ch="$CHAIN"; [ "$grp" = "msync" ] && ch="$CHAIN_MSYNC"
  ffmpeg -hide_banner -loglevel error -y -i ".work/$id.aiff" \
    -af "$ch" -ar 22050 -ac 1 -c:a pcm_s16le "$OUT/$id.wav"
  dur=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$OUT/$id.wav")
  sha=$(shasum -a 256 "$OUT/$id.wav" | cut -d' ' -f1)
  printf '%s\t%s\t%.2f\t%s\n' "$id" "$grp" "$dur" "$sha" >> "$OUT/manifest.tsv"
  printf 'OK %-16s %-8s %5.2fs\n' "$id" "$grp" "$dur"
  n=$((n+1))
done < cues.tsv

rm -rf .work
echo "---"
echo "큐 $n 종 · 합계 $(du -sh "$OUT" | cut -f1) · 보이스=$VOICE rate=$RATE"

# 피크 검증 — 하나라도 -2dBFS 를 넘으면 실패 처리(앰프 클리핑 방지 불변식)
bad=0
for f in "$OUT"/*.wav; do
  # 주의: 라인 전체에 grep -oE 를 걸면 "volumedetect_0" 의 0 을 먼저 잡는다.
  # 반드시 "max_volume:" 뒤쪽만 추출할 것.
  pk=$(ffmpeg -hide_banner -i "$f" -af volumedetect -f null - 2>&1 \
       | sed -n 's/.*max_volume: *\(-*[0-9.]*\) dB.*/\1/p' | head -1)
  over=$(awk -v p="$pk" 'BEGIN{print (p > -2.0) ? 1 : 0}')
  [ "$over" = "1" ] && { echo "PEAK 초과 $(basename "$f") ${pk}dB" >&2; bad=1; }
done
[ "$bad" = "0" ] && echo "피크 검증 OK (전 큐 ≤ -2dBFS)" || exit 1
