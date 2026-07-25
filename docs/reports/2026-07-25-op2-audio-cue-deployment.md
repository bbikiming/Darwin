# OP2 음성 큐 시스템 — 실기 배포 보고서

- **일자**: 2026-07-25
- **대상**: DARwIn-OP2 (CM-740), 온보드 `demo` walklab 모드, 유선 `192.168.123.1`
- **정본 소스**: `Darwin-gen2-wireless` / `feature/gen2-wireless-ssh` /
  `firmware-patches/walklab-brokerage/`
- **에셋·툴 정본**: `Darwin` 리포 `tools/audio-cues/`
- **상태**: **빌드·배포·재기동·실조작 검증 완료.**
- **설계 문서**: `Darwin/docs/design/op2-motion-state-audio.md`

---

## 1. 한 줄 요약

공장 음성 재생 경로(`madplay`)가 **glibc 힙 손상으로 크래시**하는 것을 실기에서 확인하고,
`aplay` + WAV 로 전면 우회하는 큐 시스템을 만들어 배포했다. 한국어 음성 **49종**,
온보드 오버헤드 **~70ms**, 좀비 **0개**.

## 2. 요청과 처리 결과

| # | 요청 | 결과 |
|---|---|---|
| 1 | OP2 음성을 모션·상태에 맞게 제작·적용 가능한가 | **가능** — 조사→설계→구현→배포 완료 |
| 2 | 기존 공장 음성 백업 | 완료 — 로봇 `/robotis/Data/mp3.factory-backup/` + 리포 `assets/factory-mp3-backup/` 각 25개 |
| 3 | 공장 음성 전부 한국어 번역·재제작 | 완료 — 25종 번역 + 신규 24종 = **49종** |
| 4 | 안베르닉 조종 중 음성 (보행·헤드무빙 제외) | 완료 — 트래킹·모션·안전 큐 배선 |
| 5 | 헤드/볼 트래킹 ON·OFF (최우선) | 완료 — X=헤드, START=볼, 각 ON/OFF 4종 |
| 6 | MODE 버튼으로 음성/무음 조종 모드 전환 + 음성 안내 | 완료 — 짧게=토글, 길게=종료 |
| 7 | D-패드 4종 모션에 시간·동작 일치 음성 | 완료 — `motion_4096.bin` 실측 비트 정렬 |

## 3. 핵심 발견 — 공장 `madplay` 는 깨져 있다

```
$ madplay -v /robotis/Data/mp3/Yes.mp3
 00:00:00 Layer III, 128 kbps, 44100 Hz, joint stereo (MS), no CRC
 00:00:01 ...
*** glibc detected *** madplay: corrupted size vs. prev_size: 0x09abd9f0 ***
```

- **재현율 3/3.** 매번 10초 timeout 에 걸려 프로세스가 abort 경로에서 고착.
- **디코더는 멀쩡하다** — `madplay -o wave:` 는 정확한 WAV 를 뱉는다
  (188,972 bytes = 44.1kHz/16bit/stereo × 1.07s). **ALSA 출력단만 결함.**
- 실행 중 `demo` 하위에 `madplay <defunct>` **좀비 3개** 관측.
  공장 `LinuxActionScript::PlayMP3()` 가 `fork`+`execl` 후 `waitpid` 를 하지 않는다.

→ 이 경로는 **고쳐 쓰는 게 아니라 우회**해야 한다는 결론.

## 4. 대체 경로 실측

| 테스트 | 클립 길이 | 실측 | 오버헤드 |
|---|---|---|---|
| 200ms 비프 ×5 | 0.20s | 0.27 / 0.27 / 0.27 / 0.28 / 0.27 | **~70ms (편차 ±5ms)** |
| 공장 Yes(디코딩본) ×3 | 1.07s | 1.14 / 1.13 / 1.14 | ~68ms |
| Mac생성 한국어 22kHz mono | 2.05s | 2.07 | ~25ms |

오버헤드가 **일정**하다는 점이 중요하다 — 모션 비트에 맞춘 예측 보정이 가능하다.

부수 확인: `/etc/asound.conf` 부재로 ALSA 기본 dmix 적용 → **동시 재생 가능**
(2-way·3-way `aplay` stderr 0바이트). `/robotis/Data` 가 robotis 소유 → **배포에 sudo 불요**.

## 5. 오디오 체인 결정 (체인 A)

`say -v Yuna` 출력의 무음 구간 노이즈 플로어를 측정한 결과 **-90.3dB**(16bit 바닥 -96dB).
**소스에 지울 노이즈가 없다** → 디노이저(`afftdn`)는 아티팩트만 추가한다. 실기 A/D 교차
청취로 확인 후 **필터 없음** 확정.

```
최종 체인: silenceremove(앞뒤) → alimiter=limit=0.708:level=0 → 22050 mono s16le
```

- `level=0` 이 **필수**다. `alimiter` 오토레벨이 기본 ON 이라 끄지 않으면 피크를
  0dBFS 까지 밀어올려 앰프를 포화시킨다 — 노이즈를 잡는 게 아니라 만든다.
- 믹서 **Master 86%(-9dB)** 가 최적. 공장 기본 66%(-22dB)는 너무 작고, 100%(0dB)는 포화.
  `alsactl store` 가 root 쓰기를 요구하므로 `AudioCue::Init()` 이 매 기동 `amixer` 로 세팅한다
  (`demo` 가 root 로 도니 sudo 불요).

## 6. 구현물

### 6.1 Mac 렌더 파이프라인 — `Darwin/tools/audio-cues/`

| 파일 | 역할 |
|---|---|
| `cues.tsv` | 큐 카탈로그 49종 (cue_id / group / 대사 / 비고) — **정본** |
| `render.sh` | `say -v Yuna` → ffmpeg 체인 → `dist/*.wav` + `manifest.tsv` + 피크 검증 |
| `segcheck.py` | msync 큐의 발화구간을 모션 비트와 대조 |

대사 수정은 `cues.tsv` → `./render.sh` → `scp` 만으로 끝난다. **펌웨어 재빌드 불요.**

### 6.2 온보드 모듈 — `firmware-patches/walklab-brokerage/`

| 파일 | 상태 | 내용 |
|---|---|---|
| `AudioCue.{h,cpp}` | **신규** | `fork`+`execl(aplay)` · `waitpid(WNOHANG)` reap · 우선순위 선점 · 동일큐 800ms 리밋 · mute · `Wait()` |
| `ModeButton.h` | **신규** | `MotionStatus::BUTTON` 에지검출 · 디바운스 50ms · 롱프레스 1500ms |
| `BrokerageActions.h` | 수정 | `ActionSideToCue()` — side → cue id |
| `WalkLabBrokerage.{h,cpp}` | 수정 | 훅 12곳 + MODE 버튼 폴링 |
| `main.cpp` (온보드) | 수정 | 공장 `PlayMP3` **3곳 전부 제거** |
| `Makefile` (온보드) | 수정 | `OBJECTS += AudioCue.o` |
| `tests/test_audio_mode.cpp` | **신규** | 호스트 유닛테스트 |

## 7. 발견해서 고친 결함 4건

### 7.1 MODE 버튼이 walklab 중 무동작이었다 (기존 결함)

브로커리지는 `StatusCheck::m_is_started == 0` 을 폴링하는데, `StatusCheck::Check()` 는
`main.cpp` 의 `while(1)` 안에서만 호출된다. walklab 은 **그 루프에 도달하기 전**
`Run()` 에서 블로킹하므로(`main.cpp:229`) 세션 동안 `m_is_started` 를 0 으로 만드는 주체가
**아무도 없다**. 진입 직전 1 로 세팅된 뒤 고정된다. 즉 "MODE 버튼으로 정지" 주석은
의도만 있고 배선이 없었다.

**수정** — 원시 버튼 값은 살아 있다(`MotionManager.cpp:339` 가 8ms 타이머에서
`MotionStatus::BUTTON` 갱신). 브로커리지가 이 값을 직접 에지 검출한다.

### 7.2 CLAP 모션 길이 주석이 틀렸다

`BrokerageActions.h` 주석은 `~8.3s` 인데 `motion_4096.bin` 파싱 실측은 **5.90s**
(p54 2.00 + p55 1.20 + p56 1.20 + p58 1.50). 8.3s 기준으로 대사를 썼다면 모션 종료 후
2.4초를 더 발화했을 것이다.

### 7.3 `oops` cue id 충돌

공장 번역 `oops`("어이쿠", `Oops.mp3` 대응)와 D-패드 좌 롱프레스 표정모션(page 27)이
같은 id 를 써서 렌더 시 서로 덮어썼다(49행 → 48파일). 후자를 `oops_motion` 으로 분리.

### 7.4 `aplay` 좀비 (내가 만든 회귀)

`main.cpp` 의 부팅 재생기는 `Run()` 이 블로킹으로 들어간 뒤 `Poll()` 이 다시 호출되지
않아 자식을 회수할 수 없었다. 부팅 큐용 `Wait()`(블로킹 reap)를 추가해 해소.
**공장 코드가 빠져 있던 것과 같은 함정**이며, 회귀 검사 항목으로 잡았다.

## 8. 모션 동기 큐 (msync)

D-패드 롱프레스 4종은 `motion_4096.bin` 을 직접 파싱해 스텝 비트를 계산하고
`[[slnc]]` 로 정렬했다.

```
step_ms  = ((step.time × header.speed) >> 5) × 8      (Action.cpp:540 wMaxSpeed256)
pause_ms = ((step.pause << 5) / header.speed) × 8     (Action.cpp:539 wPauseTime)
```

| 모션 | 페이지 | 총 길이 | 대사 배치 (실측) |
|---|---|---|---|
| 인사 | 4 | 3.60s | "안녕하세요." `0.40~1.23s`(허리숙임) · "다윈입니다." `1.79~2.55s`(복귀) |
| 박수 | 54→55→56→58 | 5.90s | "우와!" `0.30~0.64s` · **박수구간 비움** · "정말 멋져요!" `4.41~5.43s` |
| 당황 | 27 | 3.20s | "아이고..." `0.10~0.59s` · "죄송해요." `1.00~1.77s`(고개젓기) |
| 손흔들기 | 38→39 | 7.70s | "안녕히 가세요!" `1.10~2.15s`(팔들기) · "또 만나요!" `4.65~5.41s`(흔들기B) |

**원칙: 음성이 제스처를 이끈다.** 사람이 손을 들면서 인사말을 시작하지, 다 들고 나서
말하지 않는다. 단 **박수는 반대** — 실제 박수 동작 구간을 비운다(소리가 겹치면 둘 다 죽는다).

렌더러는 `msync` 그룹의 **선두 무음을 트림하지 않는다.** `[[slnc]]` 가 곧 타이밍인데
일반 큐처럼 자르면 대사가 통째로 앞당겨져 동기가 깨진다.

## 9. 검증 증거

### 9.1 호스트

```
make -C firmware-patches/walklab-brokerage/tests
  test_transport            OK
  test_gamepad              == 348 checks, 0 failures ==
  test_brokerage_actions    == 69 checks, 0 failures ==
  test_audio_mode           PASS — 전 항목 통과
```

`segcheck.py` — msync 8개 구절 **전부 목표 비트에 안착**.
`render.sh` 피크 검증 — 49종 전부 **≤ -3.0 dBFS**.

### 9.2 온보드 빌드

```
g++ -O2 -DLINUX -Wall ... -c -o AudioCue.o AudioCue.cpp
g++ ... AudioCue.o ../../lib/darwin.a -o demo -lpthread -ljpeg -lrt
```
경고 0. 온보드 소스 md5 = 리포 정본 md5 (5개 파일 일치).

### 9.3 실기 조작 (사용자 입회)

기동 로그:
```
[AudioCue] ready — dir=/robotis/Data/df-audio/cues player=/usr/bin/aplay (Master 86%)
```

조작 로그:
```
MODE short — 음성 OFF(무음 조종 모드)
MODE short — 음성 ON(음성 조종 모드)
ACTION: GREET·CLAP·OOPS·WAVE·KICK LEFT·KICK RIGHT×3·PASS LEFT·PASS RIGHT·SIT·STAND
E-STOP flag detected → recover → E-STOP cleared — re-armed
```

| 지표 | 값 |
|---|---|
| 가동 시간 | 13분 26초 (실조작 포함) |
| **좀비 프로세스** | **0** |
| **AudioCue 오류(에셋 없음 등)** | **0** — 전 cue_id 가 실제 파일로 해석됨 |
| demo RSS | 3,364 KB |
| Master 볼륨 | 88% (86% 요청의 ALSA 양자화) |
| 배포 큐 | 49종 |
| 디스크 | 12% (22GB 여유) |

`AudioCue` 오류 0 은 `cues.tsv` ↔ `ActionSideToCue()` 매핑이 **런타임에 전수 일치**함을
뜻한다 — 사용자가 10종 액션을 모두 실행했고 단 한 번도 에셋 미스가 없었다.

## 10. 롤백

```sh
ssh darwin 'cd /robotis/Linux/project/demo && cp demo.bak-20260725-124406 demo && sudo -n /usr/bin/killall demo'
```

백업본: `demo.bak-20260725-124406`(오디오 이전), `main.cpp.bak-audio-20260725`.
공장 MP3: `/robotis/Data/mp3.factory-backup/`.

## 11. 잔여

- 배터리 저전압 큐(`battery_low`)는 에셋만 있고 **훅 미배선** — `P_VOLTAGE` 히스테리시스
  설계가 필요하다(브로커리지가 이미 값을 읽고 있음, `WalkLabBrokerage.cpp:1938`).
- 음성 활성/비활성 상태의 보행 M2M p95 비교(제어 루프 무영향 정량 증명) 미실시.
- 확장성 개선안은 설계 문서 부록 B 참조.
