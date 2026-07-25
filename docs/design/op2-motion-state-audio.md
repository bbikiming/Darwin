# OP2 모션·상태 연동 음성/사운드 시스템 — 타당성 조사 및 설계

- **일자**: 2026-07-25
- **대상**: ROBOTIS OP2 (CM-740) 온보드 PC — Ubuntu 12.04 / Intel Atom N2600 / ALC662 HDA
- **질문**: "OP2가 내는 음성 오디오를 각 모션·상태에 맞게 추가 제작해서 적용 가능한가?"
- **결론**: **가능하다. 단, 공장 재생 경로(`madplay` + MP3)는 쓰면 안 된다.**
  실기 프로브로 `madplay` 가 **glibc 힙 손상으로 크래시**하는 것을 확인했다.
  대신 `aplay` + WAV 경로가 **오버헤드 ~70ms 로 안정 동작**한다(실측). 이 문서는
  그 경로 위에 큐 시스템을 얹는 설계다.

---

## 0. TL;DR

| 질문 | 답 |
|---|---|
| 로봇이 소리를 낼 수 있나 | **예.** ALC662 아날로그 card0/dev0, `aplay` 정상 |
| 오디오를 새로 만들 수 있나 | **예.** Mac에서 생성 → WAV 변환 → `scp` → `aplay`. 파이프라인 실측 검증 완료 |
| 로봇에서 실시간 TTS 가능한가 | **아니오.** espeak/festival/flite 전무. 온보드는 **파일 재생 전용** |
| 공장 MP3 경로를 재사용할 수 있나 | **아니오.** `madplay` 가 재현성 있게 크래시(3/3) |
| 큐 지연은 얼마인가 | **~70ms** (프로세스 기동 + ALSA open). 200ms 클립 5회 실측 0.27s 고정 |
| 동시 재생 가능한가 | **예.** dmix 동작 확인 — 3-way 동시 `aplay` 에러 0 |
| 저장 공간 | 22GB 여유. 큐 **49종 ≈ 3.4MB** — 무시 가능 |
| 미검증 잔여 | **없음** — 스피커 가청 실기 확정(2026-07-25). Master **86%(-9dB)** 가 최적이며 100%(0dB)는 앰프 포화 |

---

## 1. 실기 프로브 결과 (2026-07-25, 유선 192.168.123.1)

### 1.1 오디오 하드웨어 — 정상

```
card 0: Intel [HDA Intel], device 0: ALC662 rev1 Analog
card 0: Intel [HDA Intel], device 3: HDMI 0
Master: Mono Playback 42 [66%] [-22.00dB] [on]
PCM:    Front L/R 255 [100%] [0.00dB]
```

플레이어 바이너리 3종 모두 존재: `/usr/bin/aplay`, `/usr/bin/madplay`, `/usr/bin/mpg321`.

### 1.2 `madplay` 는 깨져 있다 — **이번 조사의 최대 발견**

```
$ madplay -v /robotis/Data/mp3/Yes.mp3
MPEG Audio Decoder 0.15.2 (beta)
 00:00:00 Layer III, 128 kbps, 44100 Hz, joint stereo (MS), no CRC
 00:00:01 ...
*** glibc detected *** madplay: corrupted size vs. prev_size: 0x09abd9f0 ***
```

- **재현율 3/3**, 매번 10초 timeout 에 걸려 프로세스가 살아남음(abort 경로에서 고착).
- 디코더 자체는 멀쩡하다 — `madplay -o wave:/tmp/yes.wav` 는 **정상적으로 WAV를 뱉는다**
  (188,972 bytes = 44.1kHz/16bit/stereo × 1.07s, 정확히 맞음). 즉 **ALSA 출력단만 깨졌다.**
- 실행 중인 `demo` 프로세스 밑에 `madplay <defunct>` **좀비 3개**가 관측됐다.
  공장 코드 `LinuxActionScript::PlayMP3()` 는 `fork`+`execl` 후 `waitpid` 를 안 하므로,
  크래시한 자식이 좀비로 쌓인 것이다.

> **함의**: 지금 이 로봇의 "공장 음성"은 사실상 죽어 있거나 1초 남짓에서 잘린다.
> 새 오디오 시스템은 이 경로를 **고쳐 쓰는 게 아니라 우회**해야 한다.

### 1.3 `aplay` + WAV 는 완벽하게 동작 — 실측

| 테스트 | 클립 길이 | 실측 wall time | 오버헤드 |
|---|---|---|---|
| 200ms 비프 ×5 | 0.20s | 0.27 / 0.27 / 0.27 / 0.28 / 0.27 | **~70ms (편차 ±5ms)** |
| 공장 Yes(디코딩본) ×3 | 1.07s | 1.14 / 1.13 / 1.14 | ~68ms |
| Mac생성 한국어 22kHz mono | 2.05s | 2.07 | ~25ms |
| Mac생성 한국어 44kHz mono | 2.05s | 2.08 | ~30ms |

- 오버헤드가 **일정**하다는 게 중요하다 — 큐 타이밍을 모션에 맞춰 예측 보정할 수 있다.
- 22kHz mono 와 44kHz mono 사이에 유의미한 차이 없음 → **22.05kHz mono 16-bit 채택**
  (용량 절반, Atom N2600 부하 절반).

### 1.4 End-to-end 파이프라인 검증 완료

```
Mac: say -v Yuna "다윈 준비 완료. 왼발 킥." -o ko.aiff
   → afconvert -f WAVE -d LEI16@22050 -c 1 ko.aiff ko.wav
   → scp ko.wav darwin:/tmp/          (273KB 2파일 = 0.69s)
   → ssh darwin 'aplay -q /tmp/ko.wav' (2.07s, 에러 0)
```

**한국어 음성이 로봇에서 재생되는 경로가 실제로 뚫렸다.**

### 1.5 동시 재생 — 가능

`/etc/asound.conf` 가 없어 ALSA 기본 dmix 가 적용된다. 2-way·3-way 동시 `aplay`
모두 stderr 0바이트. → **BGM/앰비언트 + 이벤트 큐 레이어링이 가능**하다.
(단 §6.2 의 이유로 큐 정책상 기본은 단일 채널 + 우선순위 선점을 권장한다.)

### 1.6 배포 권한 — sudo 불필요

```
drwxrwxr-x 5 robotis robotis /robotis/Data
drwxrwxr-x 3 robotis robotis /robotis/Data/mp3
```

`robotis` 소유 → **비밀번호 없이 `scp` 로 에셋 배포 가능**. 기존 `install-onboard.sh` 가
sudo 없이 완주하는 것과 같은 이유다.

### 1.7 저장 공간

`/dev/sda1 26G, 사용 2.9G, 여유 22G (12%)`. 22.05kHz mono 16-bit = **44.1 KB/s**.
큐 40종 × 평균 1.5s ≈ **2.6MB**. 사실상 제약 없음.

---

## 2. 왜 온보드 실시간 TTS 는 불가능한가

공장 rootfs 패키지 인벤토리(`dpkg/status`) 기준:

| 있는 것 | 없는 것 |
|---|---|
| `alsa-base`, `alsa-utils`, `libasound2`, `libsndfile1` | `espeak`, `festival`, `flite`, `speech-dispatcher` |
| `madplay`(깨짐), `mpg321`, `libmad0` | `sox`, `portaudio`, `pulseaudio`, `jackd` |

- 합성 엔진이 **하나도 없다**. 설치하려면 Ubuntu 12.04 (EOL 2017) 아카이브에서
  i686 패키지를 끌어와야 하는데, 안정성·재현성 모두 나쁘다.
- Atom N2600 1.6GHz 에서 신경망 TTS 는 애초에 불가능.
- **결론: 오프보드(Mac) 사전 렌더링이 유일하게 합리적인 설계.**
  로봇은 "파일을 튼다"만 한다.

부수 사실: 이 로봇엔 **ALSA capture 장치도 없다**(기록된 사실). 즉 입력도 Mac 몫이다.

---

## 3. 아키텍처

```
┌─────────────────── Mac (DarwinForge) ────────────────────┐
│  ① 큐 카탈로그 (cues.json)                                │
│       cue_id · 트리거 · 텍스트/프롬프트 · 우선순위 · 길이예산  │
│                       ↓                                   │
│  ② 렌더러 (오프라인, 1회성)                                 │
│       TTS 백엔드 → AIFF/MP3 → afconvert                   │
│       → 라우드니스 정규화 → 22.05k mono 16-bit WAV          │
│                       ↓                                   │
│  ③ 배포 (scp, sudo 불필요)                                 │
│       /robotis/Data/df-audio/<cue_id>.wav                 │
│       + manifest.json (해시·길이·우선순위)                   │
└───────────────────────────────────────────────────────────┘
                        ↓ (1회 배포 후 오프라인 동작)
┌─────────────── 로봇 온보드 (demo / walklab) ──────────────┐
│  ④ AudioCue 모듈  (신규 AudioCue.cpp/.h, ~200줄)           │
│       PlayCue(cue_id, priority)                            │
│       - manifest 를 기동 시 1회 로드 (경로·우선순위 캐시)      │
│       - fork + execl("/usr/bin/aplay", "-q", path)         │
│       - **SIGCHLD 로 자식 reap** (공장 좀비 버그 수정)        │
│       - 우선순위 선점: 낮은 큐 재생 중 높은 큐 → SIGKILL 교체   │
│       - 레이트 리밋: 동일 cue 최소 간격(중복 발화 방지)         │
│                       ↑                                    │
│  ⑤ 훅 지점: GamepadPilot / WalkLabBrokerage / main.cpp     │
└────────────────────────────────────────────────────────────┘
```

### 3.1 왜 로봇에 모듈을 두나 (Mac에서 원격 재생하지 않고)

- 조종은 **UDP 12ms** 지만 SSH 폴링 경로는 4~8Hz다. 오디오 큐를 Mac이 트리거하면
  모션-사운드 싱크가 최대 250ms 어긋난다 — 킥 같은 짧은 동작에선 치명적.
- 온보드 훅은 모션 페이지를 **직접 재생하는 그 코드 줄**에 붙으므로 싱크 오차가
  `aplay` 오버헤드 ~70ms 로 고정된다.
- 무선 단절 시에도 오디오가 살아 있어야 데모가 안 깨진다.

### 3.2 왜 `LinuxActionScript::PlayMP3` 를 안 쓰나

세 가지 결함이 겹쳐 있다:
1. `madplay` 크래시 (§1.2)
2. `waitpid` 부재 → 좀비 누적
3. 우선순위·레이트리밋 개념 없음 — 무조건 이전 클립 `SIGKILL`

신규 `AudioCue` 는 셋 다 해결한다. 공장 API 는 그대로 두고 호출만 안 하면 된다.

---

## 4. 큐 카탈로그 — 모션·상태 매핑

현행 `GamepadPilot.h` / `BrokerageActions.h` / `WalkLabBrokerage.cpp` 의 실제
이벤트 지점에서 역산했다. **P0 = 1차 구현 범위**.

### 4.1 모션 큐 (Action 페이지 연동)

| cue_id | 트리거 | 페이지 | 길이예산 | 발화 타이밍 | P |
|---|---|---|---|---|---|
| `kick_left` | LB → `GP_KICK_LEFT` | 13 | ≤0.8s | 모션 **시작 직전** | P0 |
| `kick_right` | RB → `GP_KICK_RIGHT` | 12 | ≤0.8s | 시작 직전 | P0 |
| `stand` | D-패드 위 (앉음 해제) | 16 | ≤1.0s | 시작 직전 | P0 |
| `sit` | D-패드 아래 | 15 | ≤1.0s | 시작 직전 | P0 |
| `pass_left` | D-패드 좌 | 71 | ≤0.8s | 시작 직전 | P1 |
| `pass_right` | D-패드 우 | 70 | ≤0.8s | 시작 직전 | P1 |
| `greet` | 위 롱프레스(700ms) | 4 (3.60s) | ≤2.0s | msync 자체 정렬 | P0 |
| `clap` | 아래 롱프레스 | 54→58 (**5.90s** 실측) | ≤2.0s | msync 자체 정렬 | P0 |
| `oops_motion` | 좌 롱프레스 | 27 (3.20s) | ≤1.2s | msync 자체 정렬 | P0 |
| `wave` | 우 롱프레스 | 38→39 (7.70s) | ≤2.0s | msync 자체 정렬 | P0 |
| `getup_front` | 낙상 FORWARD | 10 | ≤1.2s | getup 시작 직전 | P0 |
| `getup_back` | 낙상 BACKWARD | 11 | ≤1.2s | getup 시작 직전 | P0 |

**타이밍 규칙의 근거**: 킥·기립처럼 **짧고 결정적인** 동작은 소리가 먼저 나야 "예고"로
읽힌다. 인사·박수·손흔들기처럼 **길고 표현적인** 동작은 모션이 먼저 보이고 소리가
따라붙어야 자연스럽다 — 0.3s 지연은 첫 스텝이 눈에 들어오는 시간이다.

### 4.2 상태 큐

| cue_id | 트리거 (소스 위치) | 우선순위 | P |
|---|---|---|---|
| `pilot_ready` | walklab `Run()` 진입 | LOW | P0 |
| `armed` | A 버튼 → ARM | MED | P0 |
| `disarmed` | ForceDisarm | MED | P1 |
| `estop` | B 버튼 / estop flag 감지 (`:1406`) | **CRITICAL** | P0 |
| `estop_clear` | Y 버튼 recover (`:1023`, `:1437`) | HIGH | P0 |
| `fall` | `CheckAndRecoverFall` FALL 확정 | HIGH | P0 |
| `getup_done` | getup 완료 | MED | P0 |
| `balltrack_on` / `_off` | X 버튼 토글 | LOW | P1 |
| `ballfollow_on` / `_off` | START 버튼 토글 | MED | P1 |
| `watchdog_stale` | `:1622` 워치독 자동정지 | HIGH | P0 |
| `gamepad_lost` | `:372` stale 게이트 | HIGH | P1 |
| `action_rejected` | `:382`/`:390`/`:419` 게이트 거부 | LOW | P1 |
| `battery_low` | `P_VOLTAGE` < 임계 (deci-volts, `:1938`) | HIGH | P1 |
| `shutdown` | STOP signal (`:1371`) | MED | P2 |

**`battery_low` 는 실제로 값이 있다** — 브로커리지가 CM-730 bulk-read 버퍼에서
`P_VOLTAGE` 를 이미 읽고 있다(deci-volts, 122 = 12.2V). 히스테리시스와 1회성 래치만
붙이면 된다. LiPo 3셋 기준 11.1V 이하 경고가 관례.

### 4.3 우선순위 정책

```
CRITICAL(estop) > HIGH(안전) > MED(상태전이) > LOW(피드백)
```

- 높은 큐는 낮은 큐를 **즉시 선점**(SIGKILL 후 교체).
- 동급 이하는 **무시**(큐잉 없음) — 데모에서 소리가 밀려 쌓이면 상황과 어긋난다.
- ~~`estop` 만 자기 자신도 재발화 허용~~ → **미구현**. 현재 `estop` 도 동일 큐 800ms
  레이트리밋을 받는다. 대신 **모드 안내 큐만** 모든 게이트를 우회한다(구현됨).
- 동일 cue 레이트 리밋 기본 **800ms** — D-패드 연타로 음성이 겹치는 것 방지.

---

## 5. 오디오 생성 — 무엇으로 만들 수 있나

### 5.1 옵션 비교

| 방식 | 비용 | 한국어 | 오프라인 | 로봇 캐릭터성 | 권장 |
|---|---|---|---|---|---|
| **macOS `say`** (Yuna 등 ko_KR 9종) | **무료** | 좋음 | ✅ 완전 오프라인 | 중립적·평범 | **P0 부트스트랩** |
| ElevenLabs TTS | 유료 (Free 10k크레딧/월 ≈ 10분) | 매우 좋음 | ❌ | 커스텀 보이스 설계 가능 | P1 품질 업 |
| ElevenLabs **Sound Effects** | API $0.12/분 | — | ❌ | **비언어 SFX 생성** | P1 |
| OpenAI `gpt-4o-mini-tts` | $0.015/분 (≈$0.60/M입력 + $12/M오디오) | 지원(영어 최적화라 검증 필요) | ❌ | 스타일 지시 가능 | 대안 |
| 직접 녹음 | 시간 | 최상 | ✅ | 최상 | P2 |

- **macOS `say` 는 이미 검증됐다**(§1.4). Yuna 포함 ko_KR 보이스 9종
  (Yuna, Eddy, Flo, Grandma, Grandpa, Reed, Rocko, Sandy, Shelley).
  API 키·네트워크·비용 0 → **P0 는 무조건 이걸로 시작**한다.
- 비언어 SFX(부팅 칩튠, E-STOP 경고음, 킥 "슉")는 `say` 로 못 만든다.
  **P0 는 파이썬 합성**(사인/스퀘어 + 엔벨로프, 이번 조사에서 200ms 비프로 이미 검증),
  **P1 에서 ElevenLabs SFX** 로 승격.
- 전량 재생성 비용 견적: 큐 40종 × 평균 1.5s = 60초.
  ElevenLabs TTS ≒ 무료 티어 내, SFX ≒ $0.12. **비용은 논점이 아니다.**

### 5.2 렌더 파이프라인 규격

```bash
# 1) TTS
say -v Yuna -r 180 -o build/<cue>.aiff "<텍스트>"
# 2) 정규화 (피크 -3dBFS, 무음 트림)  ※ ffmpeg loudnorm 또는 python
# 3) 로봇 포맷으로 변환
afconvert -f WAVE -d LEI16@22050 -c 1 build/<cue>.aiff dist/<cue>.wav
```

**불변식 3가지**
1. 포맷은 `WAVE / LEI16 / 22050Hz / mono` 고정 — 로봇에서 리샘플링 안 하게.
2. 피크 **리미팅 -3dBFS(상한)** — 정규화가 아니다. 클립 앞뒤 무음 **≤30ms**.
   **예외: `msync` 그룹**은 선두 무음이 곧 모션 비트 정렬값이라 트림하지 않는다
   (wave 는 선두 1.2s). 렌더러가 그룹으로 분기한다.
3. `manifest.json` 에 **sha256 + 길이(ms)** 기록 — 배포 검증과 타이밍 보정에 쓴다.

### 5.3 대사 초안 (P0, 한국어 짧게)

| cue | 텍스트 | 근거 |
|---|---|---|
| `kick_left` / `kick_right` | "왼발" / "오른발" | 0.5s 이내. 킥 스냅(72→144ms)보다 먼저 끝나야 함 |
| `stand` / `sit` | "일어섭니다" / "앉습니다" | |
| `greet` | "안녕하세요, 다윈입니다" | 3.6s 모션에 2.0s 음성 |
| `clap` | "짝짝짝" 또는 박수 SFX | 8.3s 체인 — 음성보다 SFX 가 자연스러움 |
| `oops` | "어이쿠" | 당황 모션과 동시 |
| `wave` | "또 만나요" | |
| `estop` | 경고 비프 2연 + "정지" | 언어 의존 최소화. 안전 큐는 SFX 우선 |
| `fall_detected` | "넘어졌습니다" | |
| `getup_front/back` | "일어나겠습니다" | |
| `boot_ready` | 부팅 칩튠 + "준비 완료" | |
| `armed` | 짧은 상승음 2톤 | |
| `watchdog_stale` | 하강음 + "신호 끊김" | |

> 안전 관련 큐(`estop`, `watchdog_stale`, `battery_low`)는 **비언어 톤을 먼저** 두고
> 음성을 뒤에 붙인다. 시끄러운 데모장에서 말은 묻히지만 톤은 뚫린다.

---

## 6. 구현 계획

### A0 — 실기 확인 (선행, 5분)

**지금 유일하게 미검증인 항목: 스피커에서 실제로 소리가 나는가.**

```bash
/usr/bin/ssh darwin 'aplay -q /robotis/Data/mp3/../../../tmp/beep200.wav'
```
(이미 `/tmp/beep200.wav`, `/tmp/ko_test_22k_mono.wav` 가 로봇에 올라가 있다)

들리지 않으면 → `amixer set Master 100% unmute`, `amixer set PCM 100%` 후 재시도.
그래도 안 들리면 스피커 배선/앰프 문제이며, 이 설계 전체가 보류된다.
**A0 통과 전에는 코드를 쓰지 않는다.**

### A1 — `AudioCue` 온보드 모듈 (P0 핵심)

- 신규 `firmware-patches/walklab-brokerage/AudioCue.{h,cpp}` (~200줄)
- `Makefile` `OBJECTS` 에 `AudioCue.o` 추가 (1줄)
- API: `AudioCue::Init(manifest_path)` / `PlayCue(id, priority)` / `Poll()`
- **좀비 방지**: `SIGCHLD` 핸들러 또는 `Poll()` 안에서 `waitpid(WNOHANG)` 루프
- **호스트 테스트 가능하게** 파일시스템·fork 를 얇은 seam 뒤로: 우선순위 판정,
  레이트리밋, manifest 파싱은 순수 함수로 분리 → 기존 `tests/` 패턴 그대로
  (`test_gamepad.cpp` / `test_brokerage_actions.cpp` 옆에 `test_audiocue.cpp`)

### A2 — 에셋 렌더러 (Mac)

- `tools/audio-cues/` — `cues.json` + `render.sh` + `deploy.sh`
- `say` 백엔드 P0, 백엔드 인터페이스는 교체 가능하게 (ElevenLabs P1)
- 출력: `dist/*.wav` + `manifest.json`(sha256/길이)

### A3 — 훅 배선

`WalkLabBrokerage.cpp` 의 기존 `printf` 지점이 곧 훅 지점이다 — 이미 §4 에 줄번호를
찍어뒀다. 각 지점에 `AudioCue::PlayCue(...)` 한 줄씩.
**모션 큐는 `action->Start(page)` 호출 직전/직후**에 붙인다(§4.1 타이밍 규칙).

### A4 — 실기 검증

1. 큐 12종 개별 발화 확인
2. 킥 연타 → 레이트리밋 동작
3. 재생 중 E-STOP → 선점 확인
4. 1시간 구동 후 `ps aux | grep defunct` **0개** (좀비 회귀 방지)
5. 오디오 활성/비활성 상태의 보행 M2M p95 비교 → **제어 루프 무영향 증명**

### A5 — Mac 앱 통합 (P2, 선택)

DarwinForge 에 큐 편집 화면(텍스트 수정 → 재렌더 → 원클릭 배포). A1~A4 가
안정된 뒤에 판단한다.

---

## 7. 리스크

| # | 리스크 | 영향 | 완화 |
|---|---|---|---|
| R1 | **스피커가 물리적으로 안 울림** | 전체 보류 | A0 에서 선제 확인 |
| R2 | `fork`+`exec` 가 8ms 모션 루프를 밀어냄 | 보행 불안정 | `aplay` 는 별도 프로세스라 영향 최소. **A4-5 에서 M2M p95 로 정량 증명**. 문제 시 워커 스레드로 이관 |
| R3 | 오디오가 조종 반응성을 가림(인지적) | 데모 품질 | 안전 큐만 CRITICAL, 나머지는 짧게(≤1s) |
| R4 | dmix 가 특정 조합에서 xrun | 큐 씹힘 | 기본 정책을 단일채널+선점으로 (§4.3) |
| R5 | 대사가 상황과 어긋남(레이트리밋 부작용) | 혼란 | 동일 cue 만 리밋, 서로 다른 cue 는 우선순위로 |
| R6 | 공장 `PlayMP3` 가 어딘가 남아 크래시 유발 | 좀비 누적 | 훅 배선 시 기존 호출부 전수 확인 |

---

## 8. 착수 판단

**Go.** 근거:

- 하드웨어·재생 경로·생성 파이프라인이 **전부 실측으로 뚫렸다**(§1).
- 온보드 변경량이 작다 — 신규 파일 2개 + `Makefile` 1줄 + 훅 십수 줄.
- 기존 patch 구조(호스트 테스트 가능한 순수 함수 + 얇은 I/O)에 그대로 얹힌다.
- 비용 0으로 시작 가능(`say`), 나중에 품질만 갈아끼울 수 있다.

**단, A0(스피커 가청 확인) 전에는 착수 금지.**

---

## 9. 증거 목록

모두 2026-07-25 유선 `192.168.123.1` 실기 프로브.

- `aplay -l` / `amixer get Master,PCM` — 하드웨어 및 믹서 상태
- `madplay -v /robotis/Data/mp3/Yes.mp3` — glibc 힙 손상 크래시 (3/3 재현)
- `madplay -o wave:` — 디코더는 정상, 출력단만 결함
- `/usr/bin/time -f` × `aplay` — 오버헤드 ~70ms (200ms 클립 5회 0.27s 고정)
- `say -v Yuna` → `afconvert` → `scp` → `aplay` — 한국어 E2E 재생 성공 (2.07s)
- 2/3-way 동시 `aplay` — stderr 0바이트 (dmix 확인)
- `ls -ld /robotis/Data` — robotis 소유(sudo 불필요)
- `df -h /` — 22G 여유
- `ps aux` — `demo` 하위 `madplay <defunct>` 좀비 3개
- `cat /robotis/Linux/project/demo/Makefile` — `OBJECTS` 확장 지점
- 관련 문서: `Darwin-gen2-wireless/docs/firmware-reference/11-audio-speech.md`
  (공장 25종 MP3 인벤토리 + `LinuxActionScript` API)

---

# 부록 A — 조종 데모 음성 통합 설계 (2026-07-25 추가)

사용자 요구: ① 공장 음성 백업 ② 공장 25종 한국어 번역·재제작 ③ 안베르닉 조종 중
음성 출력(보행·헤드무빙 제외, **헤드/볼 트래킹 최우선**) ④ 후면 MODE 버튼으로
**음성 조종 모드 ↔ 무음 조종 모드** 전환 + 전환 시 음성 안내.

## A.1 완료된 것

| 항목 | 상태 | 증거 |
|---|---|---|
| 공장 25종 백업 (로봇) | ✅ | `/robotis/Data/mp3.factory-backup/` 25개 |
| 공장 25종 백업 (리포) | ✅ | `assets/factory-mp3-backup/` 25개 484K |
| 한국어 큐 카탈로그 | ✅ | `tools/audio-cues/cues.tsv` — **49종** |
| 렌더러(체인 A) | ✅ | `tools/audio-cues/render.sh` |
| 렌더 + 피크검증 | ✅ | 49종 **피크 ≤ -3dBFS**(alimiter 천장 — 정규화가 아니다. 조용한 소스는 그대로), 0.26s~11.99s |
| 로봇 배포 | ✅ | `/robotis/Data/df-audio/cues/` 49개 + `manifest.tsv` (배포 1.5s) |

체인 A 확정 근거: `say -v Yuna` 무음구간 노이즈 플로어 **-90.3dB**(16bit 바닥 -96dB)
= 소스에 지울 노이즈가 없음 → 디노이저는 아티팩트만 추가. **필터 없음 + 무음트림 +
피크 -3dBFS** 가 최종. 실기 A/D 교차 청취로 확정.

## A.2 MODE 버튼 — 배선 결함 발견 (선행 수정 필요)

**현행 주석은 "MODE 버튼으로 walklab 정지" 라고 적혀 있으나, 실제로 동작하지 않는다.**

- `WalkLabBrokerage.cpp:1370` 은 `StatusCheck::m_is_started == 0` 을 폴링한다.
- 그런데 `StatusCheck::Check()` 는 `main.cpp` 의 `while(1)` 안에서만 호출되고,
  walklab 은 **그 루프에 도달하기 전** `Run()` 에서 블로킹된다(`main.cpp:229`).
- 즉 walklab 세션 동안 `m_is_started` 를 0 으로 만드는 주체가 **아무도 없다**.
  진입 직전 `m_is_started = 1` 로 세팅된 뒤 그대로 고정된다.

**반면 원시 버튼 상태는 살아 있다.** `MotionManager.cpp:339` 가 8ms 모션 타이머에서
CM730 bulk-read 버퍼를 통해 `MotionStatus::BUTTON` 을 계속 갱신한다. walklab 중에도
MotionManager 는 돌고 있으므로 이 값은 유효하다.

→ **브로커리지 폴링 루프가 `MotionStatus::BUTTON & BTN_MODE(=1)` 를 직접 에지 검출**한다.
(`BTN_MODE = 1`, `BTN_START = 2` — `StatusCheck.h:31-32`)

## A.3 모드 설계

```
walklab 진입 → [음성 조종 모드]  ←── MODE 짧게 누름 ──→  [무음 조종 모드]
                     │                                          │
                     └──────── MODE 길게(≥1.5s) 누름 ───────────┘
                                        ↓
                                   조종 종료
```

| 입력 | 동작 | 음성 |
|---|---|---|
| MODE 짧게 (<1.5s) | 음성 ON ↔ OFF 토글 | ON 전환 → `mode_voice_on` / OFF 전환 → `mode_voice_off` |
| MODE 길게 (≥1.5s) | walklab 종료 (기존 의도 복원) | `mode_exit` |

- **전환 안내는 무음 모드에서도 반드시 나간다.** 안 그러면 사용자가 지금 어느 모드인지
  알 방법이 없다. "무음 모드로 전환합니다"를 말하고 그 다음부터 조용해진다.
- 디바운스 **50ms**, 롱프레스 판정 **1500ms**. 롱프레스가 확정되면 릴리스 시
  짧게-누름 이벤트를 발생시키지 않는다(에지 소비).
- LED 로 모드를 병기한다(`P_LED_PANNEL`) — 소리가 없는 모드에서 시각 피드백이 유일해진다.

**무음 모드 정책**: 모드 전환 안내를 제외하고 **완전 무음**. E-STOP 등 안전 큐도 나가지
않는다 — 안전 상태는 이미 LED + 모션 정지로 표시되며, "무음 모드인데 갑자기 소리가
난다"가 더 나쁜 놀람이다. (플래그 `kSilentKeepsSafety` 로 뒤집을 수 있게 남겨둔다.)

## A.4 큐 매핑 — 조종 중 발화 지점

**발화하지 않음** (사용자 지정): 보행 start/stop, 헤드 팬/틸트, 속도 변화.
연속 입력에 음성이 붙으면 수다스러워지고 조작 피드백을 오히려 가린다.

### 최우선 (사용자 지정)

| 큐 | 트리거 | 버튼 | 우선순위 |
|---|---|---|---|
| `headtrack_on` / `_off` | 머리만 공 추적 토글 | **X** | MED |
| `balltrack_on` / `_off` | 공 향해 자동 보행 토글 | **START** | MED |

### 모션

| 큐 | 트리거 | 타이밍 |
|---|---|---|
| `kick_left` / `kick_right` | LB / RB | 모션 **직전** (0.31s/0.36s — 킥 스냅보다 짧음) |
| `stand` / `sit` | D-패드 위 / 아래 | 직전 |
| `pass_left` / `pass_right` | D-패드 좌 / 우 | 직전 |
| `greet` / `clap` / `wave` | 위·아래·우 롱프레스 | 모션 시작 **+0.3s** |
| `oops` | 좌 롱프레스 | 동시 |

### 안전·상태

| 큐 | 트리거 (WalkLabBrokerage.cpp) | 우선순위 |
|---|---|---|
| `pilot_ready` | `Run()` 진입 | LOW |
| `armed` / `disarmed` | A 버튼 / ForceDisarm | MED |
| `estop` | `:1406` estop flag | **CRITICAL** |
| `estop_clear` | `:1023` / `:1437` | HIGH |
| `fall` | `:247` 낙상 확정 | HIGH |
| `getup` / `getup_done` | getup 시작 / `:301` | MED |
| `gamepad_lost` | `:372` stale | HIGH |
| `watchdog` | `:1622` | HIGH |
| `battery_low` | `P_VOLTAGE` 임계 (`:1938`) | HIGH |

## A.5 구현 순서

1. **B1** `AudioCue.{h,cpp}` — manifest 로드 / `fork`+`execl(aplay)` / `waitpid(WNOHANG)`
   reap / 우선순위 선점 / 동일큐 800ms 레이트리밋 / 전역 mute 플래그.
   기동 시 `amixer` 로 Master 86% 세팅(재부팅 볼륨 리셋 대응 — root 로 도니 sudo 불요).
2. **B2** `ModeButton.{h,cpp}` — `MotionStatus::BUTTON` 에지 검출 + 디바운스 + 롱프레스.
   **순수 함수로 분리해 호스트 테스트** (`tests/test_modebutton.cpp`).
3. **B3** 훅 배선 — §A.4 표의 지점에 `AudioCue::Play(...)` 삽입.
4. **B4** `Makefile` `OBJECTS += AudioCue.o ModeButton.o`.
5. **B5** 빌드 → 배포 → 실기 검증 (§6 A4 체크리스트 + 좀비 0개 + M2M p95 비교).

**불변식**
- 음성 재생이 8ms 모션 루프를 블로킹하지 않는다 (`fork` 후 즉시 반환, `waitpid` 는 WNOHANG).
- `estop` 큐는 mute 플래그와 무관하게… **아니다** — §A.3 정책대로 무음 모드에선 억제.
  단 E-STOP **동작 자체**는 음성과 완전히 독립이며 어떤 경우에도 지연되지 않는다.
- manifest 에 없는 cue_id 는 무음 no-op (크래시 금지).

---

# 부록 B — 확장성 설계 (2026-07-25)

> 목표: **모션과 음성을 계속 추가해도 무너지지 않는 구조.**
> 아래는 파이프라인 감사에서 나온 갭 11건에 대한 대응 설계다. 각 항목은
> "지금 무엇이 걸림돌인가 → 어떻게 바꾸는가 → 규모(S/M/L)" 순이다.

## B.1 지금 새 모션+음성을 추가하려면 (현행 9단계)

| # | 단계 | 자동화 | 비고 |
|---|---|---|---|
| 1 | Action 페이지 선정 | ✗ | `motion_4096.bin` 을 사람이 뒤진다 |
| 2 | 비트 파싱 | ✗ | **일회성 수작업** — `segcheck.py` 의 `BEATS` 는 그 결과가 하드코딩된 것 |
| 3 | 대사 작성 | ✗ | 본질적 수작업(유지) |
| 4 | `[[slnc]]` 값 추정 | ✗ | 렌더→측정→추측→재렌더 루프에 **종료 조건이 없다** |
| 5 | `render.sh` | ✅ | |
| 6 | `segcheck.py` | ✅ | 판정만, 교정은 사람 |
| 7 | `scp` 배포 | ✗ | 수동. 멱등·검증·롤백 없음 |
| 8 | 온보드 `ActionSideToCue()` 매핑 | ✗ | 문자열 오타를 아무도 못 잡는다 |
| 9 | 온보드 빌드·재기동 | ✗ | 로봇 필요 |

**목표: 3단계** — ① 페이지 번호와 대사를 `cues.tsv` 에 쓴다 → ② `make audio` →
③ `make audio-deploy`. 나머지는 도구가 한다.

## B.2 갭별 대응

### G1. 재생 정책이 C++ 호출부 16곳에 흩어져 있다 (M)

우선순위·뮤트예외가 `m_audio.Play("fall", AUDIO_HIGH)` 처럼 **호출 지점마다 리터럴**이다.
큐를 추가할 때마다 C++ 를 고쳐야 하고, `cues.tsv` 만 보면 그 큐가 얼마나 중요한지 알 수 없다.

**설계** — `cues.tsv` 에 `priority`·`mode_cue` 열을 추가하고, `render.sh` 가
`manifest.tsv` 에 함께 굽는다. 온보드는 기동 시 manifest 를 1회 파싱해 맵에 올린다.
호출부는 `m_audio.Play("fall")` 로 줄고 우선순위는 카탈로그가 소유한다.

> C++03 에 JSON 파서가 없으므로 **형식은 TSV 를 유지**한다(`strtok`+`atoi` 로 충분).
> 이것이 처음부터 TSV 를 고른 이유이기도 하다.

### G2. 모션 비트 파싱이 스크립트화돼 있지 않다 (M) — **최우선**

`segcheck.py` 의 `BEATS` 딕셔너리는 내가 한 번 파싱한 결과를 손으로 옮긴 것이다.
새 모션을 추가하면 그 표를 또 손으로 채워야 하고, 모션 페이지를 재타이밍
(`retime-kick.py`)하면 **표가 조용히 틀려진다**.

**설계** — `tools/audio-cues/motion-beats.py` 를 신설한다.

```
python3 motion-beats.py <motion_4096.bin> --page 54 --json
→ {"page":54,"chain":[54,55,56,58],"total_s":5.90,
   "beats":[{"name":"p54.s1","t0":0.00,"t1":1.00}, ...]}
```

공식은 `Action.cpp` 에서 확인한 것을 그대로 쓴다:
`step_ms = ((step.time × header.speed) >> 5) × 8`, `pause_ms = ((step.pause << 5) / header.speed) × 8`,
체인은 `header.next` 를 따라간다. `segcheck.py` 는 `BEATS` 하드코딩을 버리고 이걸 호출한다.

### G3. `[[slnc]]` 수동 튜닝에 종료 조건이 없다 (M)

**설계** — `cues.tsv` 의 msync 행에 **목표 비트를 선언**하고 slnc 는 도구가 역산한다.

```
wave  msync  @1.10:"안녕히 가세요!"  @4.65:"또 만나요!"   p38
```

`render.sh` 가 ① 각 구절을 개별 렌더해 길이를 실측 → ② 목표 시각 − 직전 끝 = slnc
→ ③ 합성. 실측 기반이라 **1회 렌더로 수렴**한다(현재는 추측→재렌더 반복).

### G4. `[[slnc]]` 가 macOS `say` 전용이라 백엔드 교체가 막혀 있다 (M)

G3 을 하면 자동으로 풀린다 — 타이밍이 **카탈로그 선언**으로 올라가고, 무음 삽입은
`ffmpeg adelay`/`concat` 으로 백엔드 무관하게 처리된다. ElevenLabs·OpenAI 로 갈 수 있다.

### G5·G6. 드리프트 감지 (S) — **이미 구현됨**

`scripts/agent/audio-cues-check.sh` 가 cue_id 중복·누락·고아·피크·
**온보드 `ActionSideToCue()` 문자열 대조**를 전부 잡는다. 남은 일은
`render.sh` 말미에서 이걸 자동 호출해 **렌더 시점에 게이트**로 만드는 것.

### G7. `manifest.tsv` 를 아무도 안 읽는다 (S)

온보드는 파일 존재만 본다. G1 을 하면 manifest 가 소비처를 얻는다.
그 전까지는 `audio-cues-check.sh` 의 sha256 대조가 유일한 소비처다(그것만으로도 가치 있음).

### G8. 배포 스크립트 부재 (M)

**설계** — `tools/audio-cues/deploy.sh`:
호스트 게이트(`audio-cues-check.sh`) → sha256 비교로 **변경분만** 전송 →
원격 개수·해시 재검증 → 실패 시 이전 세트 복원. 리포 경계를 가로지르는 문제
(에셋=`Darwin`, 코드=`gen2`)를 이 스크립트가 흡수한다.

### G9. `dist/` 가 gitignore 라 재현성이 `say` 버전에 종속 (S)

macOS 업데이트로 `say` 출력이 바뀌면 **아무도 모르게** 음성이 달라진다.
**설계** — `manifest.tsv`(sha256 포함)를 **커밋**한다. WAV 자체는 계속 무시하되,
`render.sh` 가 재생성 결과의 해시가 manifest 와 다르면 경고한다. 3.4MB 를 커밋할지는
선택이지만, 해시만으로도 "언제 바뀌었는지"는 잡힌다.

### G10. 전량 파괴적 재빌드 (S)

`render.sh` 는 매번 `dist/` 를 지우고 49종을 다시 만든다. 무료·로컬인 `say` 에선
문제없지만 유료 백엔드로 가면 곧바로 비용이 된다.
**설계** — 입력(대사+보이스+rate+체인 버전) 해시를 키로 캐시. 변경된 큐만 재렌더.

### G11. 품질 게이트가 피크 하나뿐 (S)

**설계** — `render.sh` 에 추가: ① 길이 예산 초과 경고(모션 큐가 모션보다 길면 FAIL),
② msync 정렬(`segcheck.py`) 자동 실행, ③ 무음 클립 검출(렌더 실패 조기 발견).

## B.3 온보드 확장 지점

| 원하는 것 | 필요한 변경 | 비고 |
|---|---|---|
| 큐 추가 | **없음** — `cues.tsv` + `scp` 만 | 이미 달성. 펌웨어 재빌드 불요 |
| 새 모션에 큐 연결 | `ActionSideToCue()` 1행 | G1 하면 이것도 불요 |
| BGM·앰비언트 | `AudioCue` 에 채널 개념 추가 | **dmix 동시재생 실측 확인됨**(3-way OK) → 배경 채널 1개 + 이벤트 채널 1개 분리 가능 |
| 큐 체이닝 | 완료 콜백 또는 `Poll()` 에서 다음 큐 발화 | 현재 `Poll()` 이 이미 종료를 감지한다 |
| 볼륨 동적 조절 | `amixer` 호출을 메서드로 | 조용한 환경/데모장 프리셋 |

## B.4 로드맵

| 순서 | 항목 | 규모 | 근거 |
|---|---|---|---|
| **1** | G2 `motion-beats.py` | M | 다른 모든 모션 작업의 전제. 지금은 손 파싱이라 새 모션이 사실상 막혀 있다 |
| **2** | G5/G11 렌더 게이트 자동화 | S | 도구는 이미 있다. `render.sh` 말미에 붙이기만 하면 된다 |
| **3** | G8 `deploy.sh` | M | 수동 scp 는 리포 경계를 가로질러 실수하기 쉽다 |
| **4** | G3 목표비트 선언 → slnc 역산 | M | G2 완료 후에야 의미가 있다 |
| **5** | G1 manifest 정책 온보드 소비 | M | 온보드 파서가 필요해 규모가 있다. 큐가 100종을 넘으면 필수 |
| **6** | G4 백엔드 추상화 | M | G3 이 끝나면 거의 공짜 |
| 나중 | G9·G10 재현성·캐시 | S | 유료 백엔드 도입 시점에 |

**지금 당장은 하지 않는 것**: 큐 100종 미만에서 G1(온보드 파서)은 과잉이다.
현행 하드코딩은 컴파일 타임에 오타가 잡히는 장점도 있다 — 호스트 테스트가 이미
`ActionSideToCue()` 전수를 검사한다. G1 은 카탈로그가 커진 뒤에 한다.
