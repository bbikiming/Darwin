#!/usr/bin/env python3
"""segcheck.py — msync 큐의 실제 발화 구간을 측정해 모션 비트와 대조한다.

왜: [[slnc N]] 로 넣은 무음은 정확하지만, 그 사이 **대사 자체의 길이**는 예측이 안 된다.
따라서 "두 번째 구절이 몇 초에 시작하는가"는 렌더 후 실측해야만 알 수 있다.
이 스크립트가 실측값과 목표 비트의 오차를 뽑아 slnc 재조정의 근거를 만든다.

모션 비트는 motion_4096.bin 실측 파싱 결과(2026-07-25) 고정값.
"""
import struct
import sys
import wave

# 모션별 (총길이, [(구간명, 시작s, 끝s)]) — motion_4096.bin 파싱 결과
BEATS = {
    "greet": (3.60, [("준비", 0.00, 0.40), ("허리숙임", 0.40, 1.40),
                     ("절바닥(정지)", 1.40, 1.60), ("복귀1", 1.60, 2.60),
                     ("복귀2", 2.60, 3.60)]),
    "clap":  (5.90, [("팔올림", 0.00, 2.00), ("빠른박수A", 2.00, 3.20),
                     ("빠른박수B", 3.20, 4.40), ("복귀", 4.40, 5.90)]),
    "oops_motion":  (3.20, [("손을머리로", 0.00, 1.00), ("고개젓기", 1.00, 2.20),
                     ("복귀", 2.20, 3.20)]),
    "wave":  (7.70, [("팔들기", 0.00, 2.00), ("흔들기A", 2.00, 3.60),
                     ("전환", 3.60, 4.60), ("흔들기B", 4.60, 6.20),
                     ("복귀", 6.20, 7.70)]),
}
# 각 큐의 구절이 놓이길 바라는 목표 구간
TARGETS = {
    "greet": ["허리숙임", "복귀1"],
    "clap":  ["팔올림", "복귀"],
    "oops_motion":  ["손을머리로", "고개젓기"],
    # wave 구절1 목표는 '흔들기A' 가 아니라 '팔들기' 다 — greet 와 같은 원칙
    # ("음성이 제스처를 이끈다"). 팔이 올라가는 2초를 침묵으로 두고 흔들기 시작에
    # 맞춰 말하면 앞부분이 어색한 정적이 된다. 손을 들며 인사말을 시작해 흔들기
    # 진입 시점에 말이 끝나는 편이 사람의 작별 인사와 같은 순서다.
    "wave":  ["팔들기", "흔들기B"],
}
GAP_S = 0.18   # 이 이상 조용하면 구절 경계로 본다


def segments(path):
    """진폭 포락선으로 발화 구간 [(시작s, 끝s)] 추출."""
    with wave.open(path) as w:
        sr, n = w.getframerate(), w.getnframes()
        d = struct.unpack(f"<{n}h", w.readframes(n))
    peak = max(abs(x) for x in d) or 1
    thr = peak * 0.03
    win = int(sr * 0.01)                       # 10ms 프레임
    loud = [max(abs(v) for v in d[i:i + win]) > thr for i in range(0, n - win, win)]
    segs, run = [], None
    gap = int(GAP_S / 0.01)
    quiet = 0
    for i, on in enumerate(loud):
        if on:
            if run is None:
                run = i
            quiet = 0
        elif run is not None:
            quiet += 1
            if quiet >= gap:
                segs.append((run * 0.01, (i - quiet) * 0.01))
                run = None
    if run is not None:
        segs.append((run * 0.01, len(loud) * 0.01))
    return segs, n / sr


def main():
    bad = 0
    for cue, (mdur, beats) in BEATS.items():
        segs, clip = segments(f"dist/{cue}.wav")
        print(f"\n=== {cue} — 모션 {mdur:.2f}s / 클립 {clip:.2f}s / 구절 {len(segs)}개 ===")
        for name, s, e in beats:
            print(f"    [{s:4.2f}~{e:4.2f}] {name}")
        for i, (s, e) in enumerate(segs):
            hit = [n for n, bs, be in beats if s < be and e > bs]
            starts_in = next((n for n, bs, be in beats if bs <= s < be), "?")
            want = TARGETS[cue][i] if i < len(TARGETS[cue]) else "?"
            ok = (starts_in == want)   # 겹침이 아니라 **시작점**이 목표 비트 안에 있어야 한다
            if not ok:
                bad += 1
            print(f"  구절{i+1}: {s:4.2f}~{e:4.2f}s 시작@{starts_in} 걸침{hit} 목표 {want}  {chr(9989) if ok else chr(10007)}")
        if clip > mdur:
            print(f"  ⚠️ 클립이 모션보다 김 ({clip:.2f} > {mdur:.2f})")
            bad += 1
    print("\n" + ("✅ 전 구절 목표 비트에 안착" if bad == 0 else f"⚠️ {bad}건 조정 필요"))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
