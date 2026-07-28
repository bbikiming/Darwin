# 검증된 사실 대장

> **규칙: 이 문서에는 추측을 쓰지 않는다.** 모든 행에 (a) 주장 (b) 검증 명령
> (c) 최종 확인일이 붙는다. 검증 명령이 없으면 그건 사실이 아니라 의견이며,
> 이 문서에 들어올 수 없다.
>
> 오래된 행은 **틀린 게 아니라 미확인**이다. 의심스러우면 검증 명령을 다시 돌려라.
>
> ⚠️ **이 문서는 스냅샷이라 썩는다.** 실제로 작성 당일 한 턴 만에 E1·E2·E4 가 stale 이 됐다.
> 그래서 **§E(미해결)는 신뢰하지 말고 검증 명령을 먼저 돌려라.** 하네스(실행물)가
> 이 표(서술물)보다 항상 옳다 — 충돌하면 하네스를 믿어라.

## A. 리포 지형

| # | 사실 | 검증 | 확인일 |
|---|---|---|---|
| A1 | 기본 브랜치는 `main` 이 아니라 `claude/robotis-darwin-op-setup-oyzTi` | `git symbolic-ref --short refs/remotes/origin/HEAD` | 2026-07-25 |
| A2 | 메인라인은 `Darwin-gen2-wireless` (기본+7, 뒤처짐 0) | `git -C <gen2> rev-list --left-right --count origin/<default>...HEAD` | 2026-07-25 |
| A3 | `Darwin/firmware-patches` 는 stale — `WalkLabBrokerage.cpp` 1,550줄 vs 정본 2,184줄 | `bash scripts/agent/fw-sync-check.sh` | 2026-07-25 |
| A4 | stale 사본엔 `AudioCue.{h,cpp}`·`ModeButton.h`·`BrokerageActions.h` 가 **아예 없다** | `ls Darwin/firmware-patches/walklab-brokerage/` | 2026-07-25 |
| A5 | 워크트리 7개 (`.claude/worktrees/` 세션 트리 포함, 대부분 수백 커밋 뒤처짐) | `git worktree list` | 2026-07-25 |

## B. 로봇 하드웨어 · OS

| # | 사실 | 검증 | 확인일 |
|---|---|---|---|
| B1 | 온보드 = Ubuntu 12.04 / Intel Atom N2600 1.6GHz / g++ **4.6.3 (C++03)** | `ssh darwin 'g++ --version; grep -m1 "model name" /proc/cpuinfo'` | 2026-07-25 |
| B2 | 오디오 = ALC662 analog, card0/device0. HDMI(dev3)도 있으나 미사용 | `ssh darwin 'aplay -l'` | 2026-07-25 |
| B3 | **ALSA capture 장치가 없다** — 로봇으로 녹음 불가. 음성 입력은 Mac 마이크 | `ssh darwin 'arecord -l'` | 기존 확인 |
| B4 | **TTS 엔진이 없다** (espeak/festival/flite/sox 전무) — 파일 재생 전용 | rootfs `dpkg/status` grep | 2026-07-25 |
| B5 | 디스크 `/dev/sda1` 26G, 사용 ~12% | `ssh darwin 'df -h /'` | 2026-07-25 |
| B6 | `/robotis/Data` 는 robotis 소유 → **에셋 배포에 sudo 불요** | `ssh darwin 'ls -ld /robotis/Data'` | 2026-07-25 |
| B7 | NOPASSWD sudo 는 `demo`·`killall`·`reboot`·`service` 뿐 | `ssh darwin 'sudo -n -l'` | 2026-07-25 |

## C. 오디오 (2026-07-25 신규 확립)

| # | 사실 | 검증 | 확인일 |
|---|---|---|---|
| C1 | **공장 `madplay` 는 깨져 있다** — glibc 힙 손상으로 ~1초 후 크래시, 재현 3/3 | `ssh darwin 'timeout 10 madplay -v /robotis/Data/mp3/Yes.mp3'` → `corrupted size vs. prev_size` | 2026-07-25 |
| C2 | madplay **디코더는 정상** — `-o wave:` 는 올바른 WAV 생성. ALSA 출력단만 결함 | `ssh darwin 'madplay -o wave:/tmp/x.wav -q <mp3>; ls -la /tmp/x.wav'` | 2026-07-25 |
| C3 | `aplay` + WAV 오버헤드 **~70ms, 편차 ±5ms** (200ms 클립 5회 0.27s 고정) | `ssh darwin '/usr/bin/time -f %e aplay -q /tmp/beep200.wav'` | 2026-07-25 |
| C4 | dmix 동작 → **동시 재생 가능** (3-way aplay stderr 0바이트) | 동시 `aplay` ×3 | 2026-07-25 |
| C5 | 믹서 **Master 86%(-9dB)가 최적**. 100%(0dB)는 앰프 포화로 지직거림 | 사람 청취 + `amixer get Master` | 2026-07-25 |
| C6 | 볼륨은 재부팅 시 공장값 66%(-22dB)로 돌아간다 (`alsactl store` 는 root 필요) → `AudioCue::Init()` 이 매 기동 세팅 | `ssh darwin 'alsactl store'` → Permission denied | 2026-07-25 |
| C7 | `say -v Yuna` 출력의 무음구간 노이즈 플로어 **-90.3dB** (16bit 바닥 -96dB) → 디노이저 불필요·유해 | `ffmpeg -i <aiff> -af volumedetect -f null -` | 2026-07-25 |
| C8 | 큐 카탈로그 **49종**, 피크 전부 ≤ -3.0dBFS (리미터 천장이며 정규화가 아님) | `bash scripts/agent/audio-cues-check.sh` | 2026-07-25 |
| C9 | 모션 페이지 길이: greet 3.60s · clap **5.90s** · oops 3.20s · wave 7.70s | `motion_4096.bin` 파싱 (`step_ms=((time×speed)>>5)×8`) | 2026-07-25 |
| C10 | ⚠️ `BrokerageActions.h` 주석의 clap `~8.3s` 는 **오측** — 실측 5.90s | 위와 동일 | 2026-07-25 |

## D. 온보드 소프트웨어

| # | 사실 | 검증 | 확인일 |
|---|---|---|---|
| D1 | **MODE 버튼은 walklab 중 원래 동작하지 않았다** — `StatusCheck::Check()` 가 `Run()` 블로킹 뒤라 호출되지 않아 `m_is_started` 를 아무도 0으로 만들지 않는다 | `grep -n "StatusCheck::Check" main.cpp` 와 `Run()` 위치 대조 | 2026-07-25 |
| D2 | 단, `MotionStatus::BUTTON` 은 살아 있다 — MotionManager 가 8ms 타이머에서 갱신 | `grep -n "MotionStatus::BUTTON" Framework/src/motion/MotionManager.cpp` (:339) | 2026-07-25 |
| D3 | `BTN_MODE=1`, `BTN_START=2` | `grep -n "BTN_MODE" StatusCheck.h` | 2026-07-25 |
| D4 | 공장 `LinuxActionScript::PlayMP3` 는 `waitpid` 를 하지 않아 좀비를 남긴다 | `ssh darwin 'ps -eo stat,comm \| grep ^Z'` | 2026-07-25 |
| D5 | walklab 진입은 `main.cpp` 의 `/tmp/df-pilot-mode` 분기이며 `Run()` 은 **블로킹 후 `return 0`** (프로세스 종료) | `main.cpp` 해당 블록 | 2026-07-25 |
| D6 | 호스트 테스트 4스위트가 `-std=c++03` 로 로봇 툴체인 제약을 강제 | `make -C <fw>/tests` | 2026-07-25 |

## F. 확장 여력 (2026-07-25 실측)

| # | 사실 | 검증 | 확인일 |
|---|---|---|---|
| F1 | `motion_4096.bin` 슬롯 256개 중 45 사용 → **빈 슬롯 211**. 체크섬 불량 0 | 512B/페이지 파싱, `header.stepnum>0`, 합≡0xFF | 2026-07-25 |
| F2 | 독립 실행 진입점 **29개** 중 배선 13 → **16개가 미배선으로 유휴** | `docs/design/op2-demo-expansion-capacity.md` §4 표 | 2026-07-25 |
| F3 | **게임패드 입력 19개 전부 소비, 여유 0** — 모션 확장의 실제 천장 | `grep -oE "GP_BTN_[A-Z]+\|GP_ABS_[A-Z0-9]+" GamepadPilot.cpp \| sort -u \| wc -l` | 2026-07-25 |
| F4 | 로봇 후면 **START 버튼은 미소비** — 유일하게 남은 입력 | `grep -c START_BTN_BIT WalkLabBrokerage.cpp` → 0 | 2026-07-25 |
| F5 | 모션 1회가 **보행을 완전 정지**시킨다. WAVE = 7.70s + settle 0.30 + 복귀 1.95 ≈ **10초 점유** | `WalkLabBrokerage.cpp` walking->Stop() → SetEnableBody 시퀀스 | 2026-07-25 |
| F6 | 음성은 어떤 축으로도 병목이 아니다 — 큐 1000종 ≈ 70MB / 22GB | `df -h /` + 큐 49종 3.4MB 실측 | 2026-07-25 |
| U2 | ⚠️ **미검증**: Walking 이 팔 관절을 밸런스에 쓰는가. 쓴다면 상체 분리 시 보행 불안정 | `Walking::Process()` 의 팔 관절 write 확인 필요 | 미확인 |

## G. 모션 자원·합성 (2026-07-29 실측)

| # | 사실 | 검증 | 확인일 |
|---|---|---|---|
| G1 | 커뮤니티 모션 리포 3개 확인 — HROS1(고유 20) · HROS5(고유 15) · HROS1_src(`skate`) | `docs/research/2026-07-29-darwin-community-motions-and-synthesis.md` §1 | 2026-07-29 |
| G2 | ⛔ **HROS1 의 `motion_4096.bin` 은 실제로 1024 스케일** — 최대값 1023, >1023 비율 **0.0%**. 파일명이 틀렸다. 복사하면 전 관절이 4096공간 하위 1/4로 급이동 | 값 분포 통계(§6 재현 명령) | 2026-07-29 |
| G3 | HROS1 은 `×4` 변환으로도 안 됨 — R_KNEE 가 공장 2030~3533 vs 변환후 136~2116 으로 **방향 반대** | 관절별 범위 대조 | 2026-07-29 |
| G4 | HROS5 는 4096 스케일 정상. 공장 범위 초과는 5/20 관절이며 **HEAD_PAN +473틱(41.6°)** 가 최대 | 관절별 범위 대조 | 2026-07-29 |
| G5 | **좌우 미러 규칙 = `L = C − R`** (전 쌍 반전). C: SHO_P **4016**(마운팅 오프셋 −80틱) · SHO_R/ELB 4093 · 나머지 4096. HEAD_TILT 는 미반전 | 대칭 포즈(p9·p1·p16)에서 역산 | 2026-07-29 |
| G6 | 미러 알고리즘 **반증 테스트 통과** — `lPASS`(p71) 미러 vs 실제 `rPASS`(p70) **평균 오차 1.00°**(11.3틱), 최대 74틱@SHO_P | 두 페이지 스텝별 관절값 대조 | 2026-07-29 |
| G7 | ⚠️ §G4 의 "공장 범위"는 **공장 모션이 쓴 값의 범위**일 뿐 **기계적 한계가 아니다** — 클램프 기준으로는 보수적이라 안전하나 한계로 믿으면 안 됨 | `Kinematics.cpp` 대조 필요 | 미확인 |

## E. 알려진 미해결 (사실로서의 결함)

| # | 사실 | 검증 | 확인일 |
|---|---|---|---|
| ~~E1~~ | **해소됨** — `install-onboard.sh` 가 오디오 소스 4개 복사 + `AudioCue.o` OBJECTS 주입 | `bash scripts/agent/fw-sync-check.sh` → `fw.install_audio OK` | 2026-07-25 |
| ~~E2~~ | **해소됨** — 주입되는 `PlayMP3` 호출 0건(공장 부팅 안내도 sed 로 AudioCue 치환) | 위와 동일 (`fw.install_mp3 OK`) | 2026-07-25 |
| E3 | `battery_low`·`getup` 큐는 에셋만 있고 코드 훅 미배선 | `bash scripts/agent/audio-cues-check.sh` → `audio.unused_cue` | 2026-07-25 |
| ~~E4~~ | **해소됨** — 4건 실기 배포·커밋 완료 (gen2 `5950ed4`) | `git -C <gen2> log --oneline -2` | 2026-07-25 |
| E5 | **큐 49종 중 21종(43%)이 코드 미배선** — 에셋만 있고 트리거가 없다 | `bash scripts/agent/audio-cues-check.sh` → `audio.unused_cue` | 2026-07-25 |
| E6 | **Mac 앱(DarwinForge) 영역은 이 문서·하네스가 거의 다루지 않는다** — 이 표에 Mac 앱 사실 0건, `doctor.sh` 는 도구 존재만 확인 | `grep -c swift docs/agents/ground-truth.md` → 0 | 2026-07-25 |
| E7 | 루트 `Makefile` 의 기존 `make doctor` 와 `scripts/agent/doctor.sh` 가 **서로를 모른다** | `grep -n '^doctor:' Makefile` | 2026-07-25 |
| E8 | 부록 B 확장성 갭 **10건 전부 미구현** (G2 `motion-beats.py` 가 선행) | `docs/design/op2-motion-state-audio.md` 부록 B | 2026-07-25 |

## 사실을 추가할 때

```markdown
| X# | <주장 한 줄> | `<검증 명령>` | YYYY-MM-DD |
```

검증 명령을 쓸 수 없다면 이 문서가 아니라 설계문서의 "가설" 절에 써라.
