# 실기 로봇 조작 절차서 (DARwIn-OP2 / CM-740)

> **안전 게이트를 먼저 읽어라.** 이 로봇은 20관절 서보로 서 있고, 재기동하면
> 스스로 움직인다. 소프트웨어 실수가 물리적 낙상이 된다.

---

## 0. 안전 게이트 — 통과 전 아무것도 하지 마라

| # | 확인 | 왜 |
|---|---|---|
| G1 | **로봇 소유권**이 이 세션에 있는가 | 로봇은 단일 공유 자원. 두 세션이 동시에 배포하면 바이너리가 섞인다 |
| G2 | 로봇이 **정비 스탠드에 거치**되어 있거나 넘어질 공간이 있는가 | 재기동 = walk-ready 기립 시퀀스 = 물리적 움직임 |
| G3 | **배터리 차단기**가 손 닿는 곳에 있는가 | 폭주 시 유일한 확실한 정지 수단 |
| G4 | 모션 저작·관절 편집이면 **다리 토크를 껐는가** | `disableTorque(.leftLeg, .rightLeg)` |
| G5 | **CM-740(OP2) ↔ CM-730(OP1) 펌웨어를 교차 플래시하지 않는가** | 핀 비호환. 보드가 죽는다 |

> **쓰기·재기동은 사용자 확인을 받아라.** 읽기 전용 프로브는 확인 없이 해도 된다.

---

## 1. 접속

```bash
/usr/bin/ssh -n -o BatchMode=yes -o ConnectTimeout=5 darwin 'hostname'
```

- **`/usr/bin/ssh` 절대경로** — homebrew ssh 는 `UseKeychain` 을 거부하고 즉사한다.
- **alias `darwin` 을 써라** — 로봇은 OpenSSH 5.9 라 `PubkeyAcceptedAlgorithms +ssh-rsa`
  가 필요한데, `-i key` 를 직접 주면 그 옵션이 적용되지 않아 Permission denied 가 난다.
- `darwin` = 유선 192.168.123.1 / `darwin-wifi` = 무선 192.168.0.33.
  **유선이 무선보다 ~166배 빠르다.** 배포·텔레메트리는 유선.
- `-n` 으로 stdin 을 끊어라. 대화형 프롬프트가 뜨면 세션이 매달린다.

### 원격 명령 3대 함정

```bash
# ✗ pkill -f 는 이 패턴을 포함한 **자기 자신의 ssh 명령줄**까지 죽인다
ssh darwin 'pkill -f madplay'
# ✓
ssh darwin 'pkill -x madplay'

# ✗ 백그라운드 자식이 stdout 을 잡고 있으면 ssh 가 끝나지 않는다
ssh darwin 'nohup ./demo &'
# ✓ 완전 분리
ssh darwin 'setsid ./demo </dev/null >/tmp/log 2>&1 &'

# ✗ 무한 블로킹하는 바이너리가 있다(madplay 는 크래시 후 고착)
ssh darwin 'madplay x.mp3'
# ✓ 원격에도 timeout 이 있다
ssh darwin 'timeout 10 madplay x.mp3'
```

---

## 2. 상태 확인 (읽기 전용 — 확인 불요)

```bash
bash scripts/agent/robot-probe.sh
```

도달성·demo 프로세스·**좀비**·walklab 모드·E-STOP flag·오디오 에셋 수·볼륨·배터리·
백업본·디스크를 한 번의 ssh 왕복으로 찍는다. **로봇 상태를 절대 바꾸지 않는다.**

핵심 판독:

| 항목 | 정상 | 이상 시 |
|---|---|---|
| `robot.zombies` | **0** | madplay = 공장 PlayMP3 경로 부활 / aplay = AudioCue reap 회귀 |
| `robot.demo` | 실행 중 | 미실행이면 조종·오디오 전부 불가 |
| `robot.estop` | flag 없음 | 있으면 정지 유지 상태 — Y(복구) 또는 `rm` |
| `robot.volume` | 86% | 66%면 AudioCue 미기동, 100%면 앰프 포화 |
| `robot.cues` | 로컬 dist 와 동수 | 다르면 배포 누락 |

---

## 3. 배포

### 3.1 음성 에셋만 (재빌드 불요 — 가장 싸다)

대사·톤만 바꾸는 경우 펌웨어를 건드릴 필요가 없다.

```bash
cd tools/audio-cues
vim cues.tsv && ./render.sh          # 렌더 + 피크 검증
python3 segcheck.py                  # msync 큐 모션 비트 정렬 확인
bash ../../scripts/agent/audio-cues-check.sh   # 무결성 게이트
/usr/bin/scp -q dist/*.wav dist/manifest.tsv darwin:/robotis/Data/df-audio/cues/
```

`/robotis/Data` 는 robotis 소유라 **sudo 불요**. 재기동도 불요(다음 재생부터 반영).

### 3.2 온보드 펌웨어

```bash
FW="$(dirname "$(git rev-parse --show-toplevel)")/Darwin-gen2-wireless/firmware-patches/walklab-brokerage"

# ① 호스트 게이트 — 로봇 없이 도는 가장 싼 검증. 여기서 막으면 로봇을 안 건드려도 된다
make -C $FW/tests

# ② 백업 (필수)
/usr/bin/ssh -n darwin 'cd /robotis/Linux/project/demo && cp -p demo demo.bak-$(date +%Y%m%d-%H%M%S)'

# ③ 소스 전송
/usr/bin/scp -q $FW/{AudioCue.h,AudioCue.cpp,ModeButton.h,WalkLabBrokerage.cpp,WalkLabBrokerage.h,BrokerageActions.h,GamepadPilot.cpp,GamepadPilot.h} \
  darwin:/robotis/Linux/project/demo/

# ④ 온보드 빌드 (g++ 4.6.3, C++03)
/usr/bin/ssh -n darwin 'cd /robotis/Linux/project/demo && rm -f WalkLabBrokerage.o AudioCue.o && make 2>&1 | tail -20'
```

> `Makefile` 의 `OBJECTS` 에 `AudioCue.o` 가 있어야 한다. 새 `.cpp` 를 추가하면 여기도 고쳐라.
> ⚠️ `install-onboard.sh` 는 아직 오디오 소스를 모른다([ground-truth.md](ground-truth.md) E1) —
> 그 스크립트로 재설치하면 링크가 깨진다. 지금은 위 수동 절차를 써라.

### 3.3 재기동 — **사용자 확인 필수** (로봇이 움직인다)

```bash
/usr/bin/ssh -n darwin 'sudo -n /usr/bin/killall demo; sleep 3;
  rm -f /tmp/df-walklab-estop /tmp/df-demo.log;
  echo walklab > /tmp/df-pilot-mode;
  : > /tmp/df-walklab-cmd; chmod 0666 /tmp/df-walklab-cmd;
  cd /robotis/Linux/project/demo && setsid sudo -n ./demo > /tmp/df-demo.log 2>&1 < /dev/null &'
```

`sudo -n` 이 통하는 이유: `/robotis/Linux/project/demo/demo` 와 `killall` 이 NOPASSWD 목록에 있다.

기동 후 확인:

```bash
sleep 30 && bash scripts/agent/robot-probe.sh
/usr/bin/ssh -n darwin 'grep -aE "AudioCue|progress|error" /tmp/df-demo.log | tail'
```

기대: `[AudioCue] ready — dir=... (Master 86%)`, `progress=walklab-active`, **좀비 0개**.

---

## 4. 롤백

```bash
/usr/bin/ssh -n darwin 'cd /robotis/Linux/project/demo && ls -1t demo.bak-* | head -5'
/usr/bin/ssh -n darwin 'cd /robotis/Linux/project/demo && cp demo.bak-<STAMP> demo && sudo -n /usr/bin/killall demo'
```

공장 MP3 원본은 `/robotis/Data/mp3.factory-backup/` 에 25개 보존돼 있다.

작업을 마치면 **사용자에게 롤백 명령을 남겨라** — 정확한 백업 스탬프와 함께.

---

## 5. 조종기 (Anbernic RG G01 / Xbox 360 동글)

| 입력 | 동작 |
|---|---|
| A | ARM(시동) — 대부분의 동작이 이걸 요구한다 |
| B | **E-STOP** (즉시, 데드맨 무시) |
| Y | 복구 (estop flag 해제 + 재ARM) |
| X | 헤드 트래킹 토글 |
| START | 볼 트래킹(공 향해 자동 보행) 토글 |
| LB / RB | 왼발 / 오른발 킥 |
| D-패드 짧게 | 위=서기 · 아래=앉기 · 좌/우=패스 |
| D-패드 길게(700ms) | 위=인사 · 아래=박수 · 좌=당황 · 우=손흔들기 |
| **후면 MODE 짧게** | 음성 ON ↔ 무음 토글 |
| **후면 MODE 길게(1.5s)** | walklab 종료 |

> 후면 **M1~M4 는 evdev 이벤트를 전혀 송출하지 않는다**(실기 프로브 3회 확정).
> 그래서 표정 모션이 D-패드 롱프레스로 매핑돼 있다. M 버튼에 기능을 걸려 하지 마라.

---

## 6. 연결 모드는 배타적이다

CM-740 시리얼 라인을 공유하므로 **보행 모드**와 **관절 편집(bus) 모드**는 동시에 못 쓴다.
Studio/Teach 는 bus 모드, walklab 조종은 보행 모드. Mac 앱 툴바의 원클릭 스위처가 전환한다.
