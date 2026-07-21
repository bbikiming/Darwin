# Darwin OP Gen2 (darwin-m2) 무선 SSH 연결·세팅 지원 — 구현 보고

> 2026-07-21 · 브랜치 `feature/gen2-wireless-ssh` (base: default 브랜치)
> 구현 프롬프트: Darwin_op_gen2 저장소 `docs/PROMPT-darwinforge-gen2-wireless-ssh.md`

## 결론

DarwinForge 가 자체 제작 Gen2 로봇(`darwin-m2.local`, 계정 `yuseok`, ODROID-M2 ARM64)을
**무선 SSH 로 발견 → 연결 테스트 → 원클릭 세팅(WalkLab 온보드 조종)** 할 수 있게 됐다.
기존 OP2 경로(`192.168.123.1` / `robotis` / RSA / NOPASSWD sudo)는 회귀 없이 유지
(호스트 테스트 전 스위트 green — 아래 증거).

## 무엇이 바뀌었나 (FR별)

### FR-1 — RobotProfile 추상화
- 신규 `Connection/RobotProfile.swift`: 호스트 후보·계정·키 파일·프레임워크 루트 후보·
  demo 바이너리명 후보·sudo 방식·디바이스 경로를 기종별 단일 정의로.
  - `.op2` — 종전 하드코딩 값과 동일 (테스트로 패리티 고정).
  - `.gen2` — `darwin-m2.local` → `192.168.2.2` → `192.168.123.2`, `yuseok`,
    `id_ed25519_darwinop`, `$HOME/darwin`·`/robotis` 우선, `demo` 우선, 비밀번호 sudo,
    `/dev/video99`, aarch64 요구, 부팅 자동실행 demo 기종.
- `RobotSetupCommand.walkLabRobotisStart` 가 `walkLabRobotisStart(profile:)` 로 —
  demo 탐색 루프를 프로파일에서 생성(`demoBinarySearchBlock`). 무인자 별칭 == OP2.
- 생성 스크립트는 두 프로파일 모두 `bash -n` 문법 검증 테스트 포함.

### FR-2 — Bonjour 무선 발견
- `BonjourBrowser` 가 `_forge._tcp` 에 더해 **`_ssh._tcp`**(avahi 표준)를 검색.
  `RobotProfile.matching(bonjourServiceName:)` 이 `darwin-m2*` → Gen2 자동 매칭.
- 마법사 Gen2 패널이 발견 호스트에 "발견됨" 배지 + 포트 22 프로브 결과 표시.
  mDNS 미발견 시 유선 백업(192.168.2.2 / 192.168.123.2) 안내 문구.
- 연결 직전 `HostResolver.resolveIPv4` 가 `.local` → IPv4 해석 — 하류(유무선 분류,
  UDP 텔레메트리 업링크, E-STOP UDP)가 IP 를 요구하기 때문. 해석 실패 시 이름 그대로
  진행(SSH 자체 해석, 텔레메트리는 SSH 폴러 폴백).

### FR-3 — 연결 마법사 Gen2 온보딩
- 마법사에 **로봇 기종 선택**(OP2/Gen2) 칩 추가 — 선택은 영속되고 `RemoteShell.profile`
  과 동기화. Gen2 는 LAN(5530) 칩을 숨기고(미지원) 전용 패널 표시:
  ① 호스트 후보 선택(발견/프로브) ② SSH 키 상태 + 셋업 명령 복사(ed25519)
  ③ sudo 비밀번호 → **Keychain 저장**(`RobotSudoSecretStore`) ④ **연결 테스트**.
- 체크리스트(`RobotConnectionChecklist`, 7항목): SSH 인증 / sudo(-S 워밍업 + -n 티켓
  재사용) / 프레임워크 / 패치 demo + aarch64(`file` 판정) + WalkLab 마커 /
  CM730(`/dev/ttyUSB0`) / 카메라(`/dev/video99`) / `/tmp` 쓰기(root 잔존
  `df-pilot-mode` 잠김 감지 포함). 명령·파서 전부 순수 함수 + 단위 테스트.

### FR-4 — 원클릭 세팅 Gen2 경로
- 기존 `connectOnboard` 시퀀스(verify → kill+walklab 기동 → brokerage_ready 마커)를
  프로파일 주입으로 재사용. 추가:
  - 기동 중 `/tmp/df-pilot-progress` 1Hz 병렬 폴링 → `walklab-init → walk-ready →
    gyro-calibration` 단계를 마법사 버튼 아래 실시간 표시(`onboardStartStage`).
  - 실패 시(Gen2 만) `demoAutostartRestore(profile:)` fire-and-forget — 부팅 자동실행
    demo(READY) 원상 복구. 실패 사유는 종전 마커별 한국어 메시지 그대로.
  - 시작 스크립트에 root 잔존 `/tmp/df-pilot-mode`·`df-walklab-cmd` 선제 정리
    (`sudo -n rm -f`) — sticky /tmp 침묵 실패 방지. OP2 에선 no-op(종전 동작 보존).

### Gen2 sudo (비밀번호) 처리
- `RemoteShell.send` 가 sudo 포함 명령에 **`sudo -S -p '' -v` 워밍업 prefix + stdin
  비밀번호 주입**(`RobotProfile.preparedCommand`) — 같은 셸의 후속 `sudo`/`sudo -n` 은
  티켓 재사용으로 통과 → 기존 OP2 스크립트의 sudo 호출부 무수정 재사용.
- 비밀번호는 Keychain 에만 저장, 명령행/히스토리/로그 미노출(stdin 전용 — 테스트 고정).
- 비밀번호 미저장 시 명확한 한국어 에러로 연결을 선차단(마법사 안내 포함).
- E-STOP(`walkLabRobotisEstop`)은 sudo 무관 flag touch 가 선행이라 비밀번호 실패
  시에도 fail-safe 정지 신호가 남는다(테스트 고정).

### FR-5 — 조종 경로
- `OnboardCommandChannel`/`OnboardCommandWire` 프로토콜 무수정(요구사항). Gen2 SSH
  인자(계정/키/옵션) 구성과 estop 래핑을 단위 테스트로 고정. 명령/텔레메트리는
  `RemoteShell` 단일 관문을 통과하므로 프로파일이 자동 적용된다.

## 테스트 증거

- 신규: `RobotProfileTests`(19) + `RobotConnectionChecklistTests`(12) = **31 passed**.
- 전체 스위트: `swift test` (serial) — **3612 passed, 0 failure**.

## 실기 검증 완료 (2026-07-21, darwin-m2 실기 입회)

전 구간 실기 동작 확인:

| AC | 항목 | 결과 |
|---|---|---|
| 1 | 무선 mDNS 발견(`darwin-m2.local`, SSH ~10-24ms) + 키 인증 + sudo(Keychain) | ✅ |
| 1 | 연결 테스트 체크리스트 7항목 전부 통과 | ✅ |
| 2 | 자동 연결(저장→테스트→systemd 기동) → walklab-init→walk-ready→gyro-calibration→walklab-active | ✅ |
| 2 | 실보행 조종 — 다수 명령 왕복(전진 x=38mm, 측면 y=13mm, 회전, 볼트래킹), 14토큰 ACK 에코, MJPEG 스트림(`serving client 192.168.0.17`) | ✅ |
| 3 | E-STOP — 플래그 래치 + demo `Deactivated successfully`(정상 종료), 토크 해제 | ✅ |
| 4 | OP2 회귀 — 호스트 테스트 green, systemctl/nohup 경로 분리 | ✅ |
| 5 | 명확한 한국어 오류 + 유선 백업 안내(전원 off/mDNS 미해석) | ✅ |

### 실기 브링업에서 발견·수정한 결함

**앱 측(4건, `feature/gen2-wireless-ssh` 커밋)**
1. 성공 버전 마커: Gen2 ARM64 바이너리엔 OP2 주입문("switch fix")이 없음 →
   `WalkLabBrokerage`+`/tmp/df-walklab-ack` AND 체인으로 프로파일화(strings 실측).
2. 자동실행 실체 = systemd `darwin-demo.service`(User=root, Restart=on-failure).
   데몬 기동을 `systemctl restart`로(nohup 백그라운드 sudo 는 워밍업 티켓 미상속).
3. 자동 연결 흐름: OP2 5530 진단 오탐 배너 숨김 + 비번 저장→체크리스트→통과 시 자동 기동.
4. **SecureField 문자 입력 불가**: 마법사가 메인창 오버레이(ZStack)라 first responder
   미확보 → `@FocusState` + 자동 포커스로 수정.

**로봇 측(1건, 범위 확대 — 사용자 승인 후 수정)**
- **근본 블로커**: `op1-demo-main.cpp` walklab 분기가 `Run()` 직전 준비 시퀀스
  (`m_is_started=1` + `SetEnable` + walk-ready page 9 + 자이로 캘리브레이션)를 통째
  생략 → 브로커리지 첫 루프가 `m_is_started==0`을 보고 "STOP signal from MODE button"
  으로 즉시 종료(systemd 저널 확인). OP2 injection 시퀀스를 이식해 로봇에 온보드 재빌드
  (aarch64 g++ 11.4)·배포(디스크 영구). 소스: `Darwin_op_gen2/patches/walklab-arm64/
  op1-demo-main.cpp`(해당 repo 는 git 미초기화 — 파일+배포로만 보존).

## 실기 검증 절차 (AC 체크) — 참고용

## 실기 검증 절차 (AC 체크)

1. Mac·로봇 같은 공유기(WiFi) — 앱 → 연결 마법사 → 로봇 기종 **Gen2** 선택.
2. `darwin-m2.local` 이 "발견됨 + SSH n ms" 로 뜨는지 (AC-1 발견).
3. 최초 1회: sudo 비밀번호 입력·저장 → [연결 테스트] 7항목 전부 ✓ (AC-1 온보딩).
4. [자동 연결 시작] → 단계 표시(호스트 해석 → 데모 확인 → walklab 전환(로봇 움직임,
   스탠드 거치!) → 텔레메트리) → "연결됨" ≤ 60초 (AC-1/AC-2).
5. WalkLab 패널 슬라이더/조이스틱 실보행 + E-STOP 즉시 정지 (AC-2/AC-3).
6. 로봇 전원 OFF 상태에서 연결 시도 → 명확한 한국어 에러 + 유선 백업 안내 (AC-5).
7. OP2 로 기종 전환 → 기존 유선 경로 정상 (AC-4 — 호스트 테스트는 이미 green).

## 알려진 한계 / 후속

- `darwin-m2.local` 해석 실패 환경(공유기 mDNS 차단)에서는 UDP 업링크가 비활성 —
  텔레메트리는 SSH 폴러로 유지된다. 유선 백업 IP 선택 시 전 기능 동일.
- sudo 티켓 재사용은 로봇 sudoers 의 `timestamp_timeout > 0`(Ubuntu 기본 15분)을
  가정한다. `=0` 으로 바꾸면 워밍업 이후 sudo 가 실패한다 — 체크리스트 sudo 항목이
  같은 경로를 검증하므로 사전에 드러난다.
- 부팅 자동실행 kill 은 세팅 시퀀스에 포함되나, **세팅 전 토크 해제 상태로 스탠드
  거치**는 여전히 사용자 책임(기존 OP2 와 동일한 안전 수칙).
