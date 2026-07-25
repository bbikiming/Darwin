# 운영 함정 카탈로그

> **이 문서의 용도**: 에이전트가 "모르면 시간을 크게 날리거나 위험한" 것들의 목록.
> 각 항목은 **증상 → 원인 → 대응** 순서다. 작업 전에 해당 범주만 훑어도 된다.
>
> 출처: 프로젝트 메모리 47개 파일, `docs/handoff/`, 실패·브링업 보고서, 두 리포의
> git 상태 실측. **전부 실제로 발생했거나 실측으로 확인된 것**이며 가정은 없다.
>
> 자동 검증: `bash scripts/agent/doctor.sh` 가 이 중 다수를 기계적으로 잡는다.

## 정본·워크트리

### 정본 혼동 — Darwin 리포의 firmware-patches 는 stale

배포했는데 최신 기능(오디오 큐·D패드 롱프레스·BrokerageActions)이 로봇에 없다 → Darwin 리포 사본은 2026-06 이전 스냅샷(AudioCue.{h,cpp}·ModeButton.h·BrokerageActions.h·deploy-kick.sh·retime-kick.py 부재, WalkLabBrokerage.cpp md5 b5bea760…≠정본 3f041005…) → 온보드 배포·수정은 Darwin-gen2-wireless 사본만 쓰고, 배포 전 로봇 md5 대조.

### Mac 앱 최신 구현본은 default 브랜치, 현재 브랜치 아님

현재 브랜치(claude/ally-w1-core)로 빌드하면 햅틱·SIT·D패드·볼추종·mobile-relay 등 49커밋이 빠진 구앱이 나온다 → ally-w1-core 는 Windows Ally FPV 전용 라인이고 app/ally 13파일에서 default 와 충돌(병렬 중복) → Mac 앱 빌드/설치는 claude/robotis-darwin-op-setup-oyzTi 에서, naive 머지 금지.

### 로봇 3D 메시 STL 은 gitignore — fresh worktree 는 로봇이 안 보임

3D 뷰포트에 바닥만 렌더되고 로봇이 통째로 안 보임 → STL 21개가 gitignore 라 fresh clone/worktree 엔 0개이고, 자동 동기화 scripts/sync-meshes.sh 는 default 브랜치(PR#44)에만 있어 현재 ally-w1-core 브랜치엔 존재하지 않음(확인함) → 빌드 전 vendor/robotis-op2-common/meshes/ → Resources/Meshes/ 수동 복사하거나 default 브랜치에서 빌드.

### 감속본 motion_4096.bin 은 git 에 없다 — 재셋업 시 반드시 재실행

공장초기화/SD 재이미징/새 로봇 이후 킥·패스에서 다시 넘어짐 → 감속된 motion_4096.bin(B2)은 리포에 보존되지 않고 로봇 디스크에만 존재 → `python3 retime-kick.py <factory.bin> out.bin` 재실행 후 scp(킥 12/13 스냅 144ms, 패스 70/71 `--pass-play-time 24`=192ms).

### ACK ≠ 서보 기록 — Walking::Start() 는 joint enable 을 복구하지 않는다

E-STOP 복구 후 ACK enabled=1 인데 로봇이 물리적으로 안 움직임 → Walking::Start() 가 joint enable 을 복구하지 않아 MotionManager 가 서보에 안 씀 → 재무장 분기에서 명시적 재enable(+stale cmd 가드). 모든 게이트 판정은 ACK 가 아니라 물리 거동으로.

### EVIOCGKEY 는 패드 생존 판정이 아니다 / 노드 번호 불변 가정 금지

패드 전원이 꺼졌는데도 생존으로 판정해 보행이 계속됨 → EVIOCGKEY 는 노드가 살아있는 한 stale 커널 캐시를 반환(단절 직전까지 held=BTN_TL 반환, 실측 반증) → 침묵 판정은 "마지막 이벤트 수신 경과" 기준. 재연결 시 input 번호는 증가(8→9)하므로 이름+VID/PID(045e:028e) 재스캔으로 재획득.

### 보행 모드 ↔ 관절편집 모드는 상호 배타

스튜디오/티칭이 "로봇 연결 필요"로 막힘 → 같은 CM730 시리얼(/dev/ttyUSB0)을 walklab 데모와 forge-bridge(TCP 5530)가 공유해 동시 사용 불가 → 툴바 원클릭 모드 스위처로 전환(커밋 960afb3). 보행 중·E-STOP 중엔 전환 차단.

### 로봇과 워크트리는 단일 공유 자원 — 동시 세션 금지

벤치 중인 다른 세션의 로봇을 재빌드·재기동해 실험을 날리고, 커밋에 타 세션 미커밋 변경이 혼입됨(실사고 2026-06-12) → 로봇·워크트리가 모든 세션의 단일 공유 자원 → 로봇 접근은 코디네이터가 소유권을 지정한 한 세션만, 커밋 전 `git status` 로 타 세션 변경 확인 후 자기 파일만 stage.

### gilrs 기본 WGI 백엔드는 포커스 창을 요구한다

"게임패드 연결됨" 인데 축이 계속 0.00 → gilrs 0.11 Windows 기본 백엔드 WGI 는 프로세스가 포커스된 창을 소유해야 입력을 주는데 콕핏은 창 없는 tiny_http 서버 프로세스 → `gilrs = { default-features=false, features=["xinput"] }`(커밋 7bfa8fd). XInput 은 포커스 무관 백그라운드 폴링.

### SshFile 폴백 일방통행 트랩 (영구 고착)

UDP 경로가 멀쩡한데 connected:false·텔레메트리 0 으로 영영 복구 안 됨 → 전송 결정이 SshFile 로 떨어지면 UDP 를 아예 안 보내 last_ack 이 갱신되지 않고 age 만 증가하는 자기고착 루프 → 폴백 상태에서도 ~1Hz UDP 재프로브(self-heal, 커밋 2b3e1a0). 진단 키: 로봇 InDatagrams 5초 델타 0 = 클라이언트 무송신.

### 헤드리스 swift test 스냅샷엔 로봇이 안 나온다

스냅샷 PNG 로 로봇 외형을 검증하려다 "모델 깨짐"으로 오진 → 테스트 번들에선 SafeResourceBundle 이 STL 을 못 찾고 MeshRig 가 placeholder 없이 로그만 남겨 투명 rig → 픽셀 동일성 회귀는 유효하지만 육안 검증은 `.app`(run-app.sh)에서만. 바닥은 렌더되므로 PBR/IBL 활성 여부는 스냅샷으로 확인 가능.

### 테스트/빌드 산출물 git 추적 사고

Mach-O 바이너리가 커밋에 섞여 들어감 → 호스트 유닛테스트 산출물(tests/test_brokerage_actions 등)과 온보드 *.o 가 .gitignore 에 빠져 있었음(현재 gen2 워크트리에 `D tests/test_brokerage_actions` 삭제가 스테이지된 상태) → 커밋 전 `git status --short` 로 바이너리 확인, .gitignore 갱신분 함께 커밋.

### cargo fmt -p 는 크레이트 전체를 포맷해 타 세션 파일을 오염

내 변경과 무관한 파일 6개가 diff 에 나타남 → `cargo fmt -p <crate>` 는 크레이트 전체를 포맷하고 Mac rustfmt 와 브랜치 커밋 당시 rustfmt 결과가 달라 재포맷됨 → 커밋 전 무관 파일은 `git checkout` 으로 원복하고 논리 변경만 남길 것.

### 앱 아이콘 변경 금지 (사용자 명시)

에이전트가 로고를 "개선"했다가 되돌리는 왕복 발생(2026-05-16 커밋 c552f8d) → 사용자가 특정 PNG 를 영구 아이콘으로 명시 → `app/icon/option/ChatGPT Image … 10_57_32 (1).png` 및 번들 AppIcon.png 는 사용자 새 요청 전까지 절대 변경 금지.

### docs/design/ax12-controller-teleop-deploy.md 는 P0 정본이 아니다

GP/TinyWave 를 direct-bus 조종으로 구현하려다 방향 전체가 틀림 → 이 문서는 2026-06-29 direct-bus 가능성 연구이고 2026-07-02 에 supersede 됨 → P0 정본은 docs/research/2026-07-01 master research index → support matrix → 2026-07-02 P0 backlog 순서. GP `조종 가능`은 Virtual RC-100 게이트 통과 후 GP 화면에만, TinyWave `Bluetooth 연결됨`은 배포/조종 가능과 합치지 말 것.

### SUPERSEDED 배너가 붙은 보고서를 현행으로 읽지 마라

"Ally 쪽엔 앱이 없다"를 현행 사실로 읽고 이미 있는 구현을 재작성 → 이 보고서는 2026-06-14 스냅샷이고 2026-06-17 실기 성공으로 무효화(문서 상단 SUPERSEDED 배너) → 현행은 2026-06-17-ally-fpv-wireless-control-success.md. 리포 전반에 이런 역사적 문서가 다수이므로 상단 배너·docs/design/README.md 현황표를 먼저 확인.

### 착수 전 기존 브랜치 확인 — 병렬 중복 구현 사고

같은 W1 을 두 세션이 모르고 각각 구현해 한쪽이 통째로 버려짐(ally-w1-input-alt) → 동시 세션이 브랜치를 나눠 쓰는데 착수 전 origin 브랜치 확인을 안 함 → 새 작업 착수 전 `git branch -a` + `git worktree list` 로 기존 라인 확인(현재 워크트리 7개, .claude/worktrees 아래 5개 포함).

### Gen2 로봇 온보드 디렉터리는 git 저장소가 아니다

Gen2 패치를 커밋했다고 믿었는데 근거가 로봇 디스크에만 존재 → `Darwin_op_gen2/patches/walklab-arm64/` 계열은 git 저장소가 아니며 로봇에 scp+온보드 make 로만 배포됨 → 변경은 리포 쪽 사본에 반영하고 md5 로 온보드와 대조.


## SSH·네트워크

### homebrew ssh 는 UseKeychain 을 거부 — /usr/bin/ssh 강제

ssh 가 "Bad configuration option: usekeychain" 으로 즉사 → PATH 기본 ssh 가 Homebrew 빌드라 macOS 확장 옵션 미지원 → 로봇/Ally 접속은 항상 `/usr/bin/ssh`·`/usr/bin/scp`(또는 `export PATH="/usr/bin:$PATH"`).

### 키를 -i 로 직접 주면 Permission denied — alias 를 써라

키가 맞는데 Permission denied → 로봇은 OpenSSH 5.9 라 `PubkeyAcceptedAlgorithms +ssh-rsa` 가 필요한데 `-i` 만 주면 config 의 알고리즘 옵션이 적용되지 않음 → 반드시 `ssh darwin`(=robotis@192.168.123.1) / `ssh darwin-wifi`(192.168.0.33) alias 사용.

### pkill -f 는 자기 자신의 ssh 명령줄까지 죽인다

원격 프로세스 정리 명령이 스스로 끊기고 결과를 못 받음 → `pkill -f <이름>` 패턴이 그 이름을 포함한 자신의 ssh/bash 명령줄과도 매칭 → `pkill -x <exact>` 또는 `killall`(NOPASSWD 대상), 아니면 `[d]emo` 식 패턴 우회.

### 원격 백그라운드 프로세스가 ssh stdout 을 잡으면 ssh 가 안 끝난다

데모 기동 ssh 가 영원히 리턴하지 않아 세션이 멈춤 → `&` 로 띄운 자식이 ssh 채널의 stdout/stderr 를 상속해 EOF 가 안 남 → `setsid <cmd> </dev/null >/tmp/xxx.log 2>&1 &` 로 완전 분리.

### 원격 명령엔 timeout 필수 — 무한 블로킹 바이너리 존재

원격 실행이 응답 없이 세션 예산을 태움 → `madplay` 는 glibc 힙손상으로 abort 경로에서 고착(재현 3/3), 그 외에도 블로킹 툴 다수 → 로봇의 `timeout N <cmd>` 을 항상 감싸서 실행.

### 공장 madplay 는 깨져 있다 — aplay + WAV 만 정답

음성 재생 시 demo 아래 `madplay <defunct>` 좀비 누적 + 무음 → 공장 `LinuxActionScript::PlayMP3` 가 fork/execl 후 waitpid 없음 + madplay ALSA 출력단 glibc 크래시(디코더 자체는 정상) → 이 경로는 고치지 말고 우회: 22.05kHz mono 16-bit WAV + `aplay`(오버헤드 ~70ms±5ms), Mixer Master 86%(100%는 앰프 포화).

### 로봇엔 마이크(capture)도 TTS 엔진도 없다

"로봇이 듣게/말하게 하자" 설계가 통째로 무효 → `arecord -l` 캡처 장치 0개, espeak/festival/flite 전무(실측) → 음성 입력은 Mac 마이크, 출력은 Mac 사전 렌더링 WAV 를 scp 해 재생하는 구조만 가능.

### 마이크/TCC 기능은 반드시 정식 .app 번들로 실행

마이크 버튼 누르는 순간 앱이 SIGABRT 로 즉사 → `make run`/`swift run` 은 Info.plist 없는 맨 실행파일이라 TCC 가 privacy violation 으로 프로세스 종료 → `bash scripts/run-app.sh`(또는 build-app.sh)로 Info.plist+entitlement 서명된 .app 실행.

### Swift 테스트는 반드시 직렬 — --parallel 금지

테스트가 무작위로 실패(flaky) → 여러 테스트가 프로세스 전역 `UserDefaults.standard` 키(mobileRelay.preferredHost·df.walklab.*·harness 토스트)를 공유해 병렬 시 상호 오염 → `swift test`(플래그 없이) 만 사용, UserDefaults 쓰는 테스트 추가 시 특히 주의.

### 빌드가 sudo 없이 되는 이유(와 그 전제)

"sudo 필요" 로 오판해 대화형 비번 프롬프트에서 세션이 멈춤 → /robotis/Linux/project/demo/ 전체가 robotis 소유라 scp·patch·make 전부 sudo 불요이고 유일한 root 단계(rc.local 훅)는 이미 설치 시 grep 가드로 스킵됨 → `bash install-onboard.sh`(sudo 없이) 완주. 단 demo 는 root 소유라 `rm -f demo` 를 make 전에 먼저.

### in-place 재기동은 cm730 degrade 를 남길 수 있다

전압 0V·IMU 512 fallback 같은 값이 나와 하드웨어 고장으로 오진 → in-place SSH 재기동 시 CM730 초기화가 degrade 되거나, main.cpp 가 `Run()`(무인자)이라 cm730 이 NULL 로 전달됨(볼티지 0의 진짜 원인) → 정밀 계측은 reboot 후 clean 기동, 코드는 `Run(&cm730)` 유지(install-onboard.sh 템플릿도 함께).

### 무선 경로는 유선 대비 ~166배 느리고 폴러가 고착된다

텔레메트리가 굼뜨고 지터가 심함 → 유선 192.168.123.1(RTT ~0.9ms/0%손실) vs 무선 192.168.0.33(RTT ~149ms/10%손실/지터 138ms)이고, 온보드 텔레메트리 SSH 폴러는 연결 시점 host 를 그대로 유지해 무선에 고착 → 앱에서 "유선" 재연결 1회(코드 변경 0). 반대로 유선 123.1 이 down 이면 darwin-wifi 로 배포 가능(ping 막혀도 TCP22 열림).

### ping 무응답 ≠ 다운 (Windows/Ally)

ping 실패를 보고 네트워크부터 파다가 시간 낭비 → Windows 방화벽 기본이 ICMP 차단 → 도달 확인은 ARP 엔트리 + `nc -z <ip> 22`. 실제 "Ally 연결 안 됨"의 1순위 원인은 Mac 측 키-agent 미로드(`/usr/bin/ssh-add --apple-use-keychain ~/.ssh/id_ed25519` 한 줄).

### Ally CLI ssh 테스트엔 -i + IdentitiesOnly 필수

수동 ssh 테스트가 Permission denied 로 실패해 서버 문제로 오판 → ally-link 는 `-o IdentitiesOnly=yes` 로 id_rsa_darwin 만 제시하지만, 수동 ssh 는 다른 키를 먼저 제시해 MaxAuthTries 초과 → `ssh -i id_rsa_darwin -o IdentitiesOnly=yes` 로 동일 조건 재현. Ally 공개키(`ally-darwin`)는 Mac 키와 별개라 로봇 authorized_keys 에 사용자가 1회 등록해야 함.

### uplink 파일은 공백 구분 — 콜론 쓰면 텔레메트리가 안 온다

조종은 되는데 TEL2 가 영영 안 옴 → 로봇 WalkLabBrokerage 가 `fscanf("%63s %d")` 로 공백 2토큰을 기대하는데 `ip:port` 콜론 포맷을 씀(df_udp.py::uplink_value 의 latent 버그, 복사 금지) → `/tmp/df-walklab-uplink` 는 `"<ip> <port>\n"`.

### 콕핏 카메라 스트림의 두 함정 (send_image 게이트·SIGPIPE)

스트림이 1프레임에서 고착하거나 데모가 Run 진입 ~200ms 만에 무로그 사망 → (1) send_image 를 ClientRequest 로 바깥 게이트하면 missed-wakeup 으로 고착(무조건 호출해야 함) (2) 스트림 클라이언트가 끊기면 고아 스레드가 죽은 소켓에 write → SIGPIPE 가 데모 전체를 죽임 → SIGPIPE SIG_IGN 필수. 캡처를 30fps 미만으로 늦추면 V4L2 4버퍼 FIFO 가 200ms+ 묵은 프레임 반환(대역 절감은 send_every 로만).

### 큰 설정 패널은 .sheet·오버레이로 만들면 잘린다 (재진입 금지 경로)

매핑/설정 화면이 좌측 치우침으로 잘리고 5번 시도해도 안 고쳐짐 → .sheet 는 메인 창보다 클 수 없고, full-bleed 위 오버레이+scaleEffect 는 GeometryReader proxy 가 부풀어 좌표가 어긋남 → 독립 NSWindow(NSHostingController 1200×820 resizable)+반응형 frame+내부 ScrollView. @EnvironmentObject 명시 재주입(안 하면 크래시)·willClose 동기화·창 열린 동안 콕핏 키보드 경로 차단(WASD/Space 가 로봇을 움직임) 필수.

### Ally 의 python3 는 WindowsApps 스텁

Ally 에서 골든벡터 생성 스크립트가 깨진 출력만 냄 → `python3` 가 Microsoft Store 스텁 → 실제 인터프리터는 `python`. Ally 는 핸드헬드라 절전/WiFi 절전으로 SSH 가 수시로 끊기니 빌드 중 끊기면 재시도.

### Ally/로봇 조종은 단일 세션 — 토큰 회전이 타 세션을 끊는다

두 곳에서 연결하면 앞선 세션이 조용히 죽음 → connect 가 토큰을 회전시키고 단일세션 가드가 기존 세션을 종료 → 한 번에 한 운영자, `--force` 는 의도적으로만. gilrs 는 데스크톱 세션 전용이라 SSH 헤드리스 기동 시 "입력장치 없음"으로 멈춤(패드 검증은 사용자 데스크톱에서).

### Switch 는 로봇 유선 123.1 에 도달 불가 / identity 는 절대경로

ssh-copy-id 가 "멈춘 것처럼" 보이고 agent 가 ssh_connected:false → 실제 원인은 비번 프롬프트가 아니라 123.1 로의 TCP timeout(Switch 는 무선 .33 만 도달), 그리고 systemd User=root 가 `~` 를 /root 로 풀어 identity/ControlMaster 소켓 경로가 깨짐 → identity_file 은 절대경로, ControlMaster 경로는 `/tmp/df-cm-%C`. `/api/state` 의 ssh_connected/armed 는 낙관값이라 거짓 양성(진짜 판정은 demo 생존 + ack 신선도 ≤3s).

### LAN ssh 를 쓰는 Bash 호출엔 dangerouslyDisableSandbox 필요

ssh/scp 명령이 원인 불명으로 실패 → Bash 도구 샌드박스가 LAN 접속을 막음 → 로봇/Ally 접속 명령은 `dangerouslyDisableSandbox: true` 로 실행(단, 로봇 접근 자체가 세션 소유권 규칙 대상).

### 파일 기반 명령/E-STOP/텔레메트리 경로는 영구 폴백 — 제거 금지

UDP 로 전환하면서 파일 경로를 지웠다가 무선 stall 시 정지 수단이 사라짐 → 전 문서 공유 불변식: 파일 경로는 영구 폴백이고 UDP/stdin 은 가산 채널, 워치독 WD_SLEW_ZERO(600ms)/WD_STOP(2500ms)는 토크 유지·from_stream 전용이며 파일경로 seq 전진이 `m_last_cmd_from_stream` 을 바꾸면 안 됨 → 변경은 홉 제거 또는 병행 채널 추가 방향으로만.

### UDP 명령/E-STOP 패스트레인은 구현됐지만 Mac 이 안 쓴다(dead code)

"UDP 로 이미 빠르다"고 가정했는데 실측은 SSH 4-8Hz → Mac 이 walkLabWriteChannelHandshake 를 호출하지 않아 로봇 RefreshHandshake 가 UDP 스레드를 안 띄우고 CmdUdpLoop(17374)/EstopUdpLoop(17372)가 미바인드, 영구 파일폴(250ms)로 동작 → 레이턴시 작업 착수 전 실제 배선 여부부터 확인(추정 금지, 라이브 계측 0샘플 상태).


## 하드웨어 안전

### 배포는 디스크만 갱신 — 재기동 없이는 구 바이너리가 계속 돈다

신규 기능(킥·스캔)이 실기에서 전혀 동작하지 않아 코드 버그로 오진 → install-onboard.sh/deploy-kick.sh 는 ./demo 재컴파일만 하고 실행 중 프로세스는 안 죽임 → `sudo killall demo` → sleep 1 → `setsid sudo -n /robotis/Linux/project/demo/demo …` 재기동. 신선도 확인은 로봇에서 `grep -c <신규심볼> …cpp`.

### 킥·패스 Action 재생엔 자이로 밸런스가 없다(개루프)

킥/패스에서 반동을 못 잡고 넘어짐 → BALANCE_*_GAIN·RL_GYRO 피드백은 Walking 모듈 전용이고 Action 은 순수 위치 재생(런타임 speed 노브도 없음) → 밸런스 주입 시도 금지, 대응은 (A)페이지 감속 (B)정지 후 낙상 시 즉시 getup 인계 (C)KICK_SETTLE ~300ms 유지.

### MotionManager 는 enable 된 모듈의 관절을 재생 여부와 무관하게 8ms 마다 서보로 낸다

모션 시작 순간 "팟" 하고 튀거나, 앉힌 로봇이 혼자 벌떡 일어남 → MotionManager.cpp:273-280 이 enable 만 보고 m_Joint 를 그대로 주입(Action 은 m_Playing=false 면 직전 마지막 포즈가, Walking 은 IsRunning=false 여도 직립 standby 가 남아 있음) → 모듈 인계 전 현재 포즈로 동기화(EnableActionBodySynced), SIT 은 Walking 을 반납하지 말 것.

### MX-28 알람 셧다운은 Torque Limit 를 0 으로 래치한다

특정 관절만 빨간 LED·무토크이고 getup/estop 해제로도 복구 안 됨 → 과부하/과열이 Torque Limit(addr 34)을 0 으로 강제(실기: 양 발목 피치 ID15/16, err=0x20) → SweepServoShutdown 이 기동·복구 시 1..20 스윕해 온도 ≤65°C 면 1023 복원. 과열이면 냉각 후 재시도.

### E-STOP 은 Walking 만 멈추면 부족하다

킥/앉음 중 B 를 눌러도 모션이 1~2초 계속되거나 토크가 안 풀림 → TriggerEstopImmediate 가 Walking 만 정지시켰고, 앉음 중엔 body 를 Action 이 배타 소유해 Walking-only disable 이 무효 → E-STOP 3경로(버튼/UDP/flag-latch)+SIGINT/SIGTERM 전부에 `action->Stop()` + `action->SetEnableBody(false)`. E-STOP 경로엔 스로틀·배칭·추가 홉 금지(전 문서 공유 불변식).

### CM-740(OP2) ↔ CM-730(OP1) 크로스플래시 금지

보드가 벽돌이 되거나 예측 불가 거동 → CM-740 펌웨어는 CM-730 과 핀 호환이 아님 → 세대 확인 후에만 플래시, 모션 작업 전엔 크래들 거치 + `disableTorque(.leftLeg,.rightLeg)` + 배터리 차단기 확보. `forge-cli motion play` 는 기본 dry-run, `--engage` 가 실송출.

### 앉기/서기는 바닥 테스트 — 크래들에서 하면 의미 없음

스탠드에 매단 채 SIT/STAND 를 시험해 안정성 판정을 잘못함 → sit(15)/stand(16)은 접지 전제 바닥 모션 → 킥·패스·보행은 크래들, 앉기/서기는 바닥+스포터. 앉음 장시간 유지는 무릎 서보 과열 미검증 항목.

### D-패드 모션 부호·페이지 비대칭

엉뚱한 발이 나가거나 좌우가 뒤집힘 → 킥은 RIGHT=page12 / LEFT=page13 으로 비대칭("left=12" 착각 다발), HAT0Y 위=-1·아래=+1 / HAT0X 좌=-1·우=+1 → 4중 교차검증된 매핑을 그대로 쓰고, 실기서 반대면 GP_DPAD_* 상수만 반전.

### 데모 재기동은 로봇을 물리적으로 움직인다 — 사용자 확인 필수

무인 상태에서 재기동해 로봇이 힘이 풀렸다가 기립하며 넘어질 수 있음 → walklab 기동 시퀀스가 walk-ready 자세 + 자이로 캘리브레이션을 수행 → 크래들 거치·주변 공간·배터리 차단기 확인 후 사용자 승인 하에만 실행.

### Windows 인바운드 UDP 차단으로 TEL2 가 안 들어온다

조종은 되는데 배터리·IMU·낙상 HUD 가 빈 화면 → 로봇→Ally 인바운드 UDP(17371)는 stateful 매핑이 없어 Windows 방화벽 기본 차단(아웃바운드 조종은 무관) → main.rs 기동 시 best-effort netsh + ally-bootstrap.ps1 영구 프로그램 규칙.

### 로봇 측 거버너가 최종 클램프 소유 — 클라이언트 클램프만 믿지 마라

클라이언트에서 상수를 올렸는데 거동이 안 바뀌거나, 반대로 무클램프 클라이언트가 위험 명령을 통과시킴 → 결합 엔벨로프 거버너·래치 슬루·게이트 스케줄이 로봇 `ApplyCommandLine` 단일 지점에서 최종 클램프 → 상수 변경은 짝 불변식 준수(GP_MAX_SIDE_MM==ENVELOPE_Y_MAX, GP_MAX_TURN_DEG==ENVELOPE_A_MAX), 롤백도 짝으로. BALANCE_ENABLE 은 blevel 단일 소스(benable 직결 시 매 명령 밸런스 OFF → 낙상 회귀).


## 빌드·테스트

### CI/로컬 Swift 빌드는 latest-stable Xcode 필요

동일 코드가 로컬은 되고 CI(또는 반대)에서 Sendable/MainActor 관련 컴파일 에러 → macos-14 기본 Xcode 15.x 가 inner Task weak self 재캡처·MainActor isolated property 캡처 패턴을 오컴파일 → setup-xcode `latest-stable` 고정(PR#42).

### 로봇 컴파일러는 g++ 4.6.3 = C++03 전용

온보드 make 가 C++11 문법에서 무더기 에러 → OP2 는 Ubuntu 12.04 / i686 / g++ 4.6.3 → auto·nullptr·range-for·std::thread 금지, C++03 로만 작성하고 로컬에서 `-std=c++03 -Werror` 로 선검증.

### 브로커리지는 Mac 에서 컴파일 불가 — 호스트 검증 범위 착각

"호스트 테스트 GREEN" 인데 로봇 빌드가 깨지거나 거동이 다름 → WalkLabBrokerage.cpp 는 V4L2/ROBOTIS 프레임워크 의존이라 맥 컴파일 불가, 호스트 테스트는 순수 로직(WalkLabTransport/BrokerageActions/GamepadPilot)만 커버 → 실행 경로 변경은 실기 빌드+입회 게이트가 유일한 증거.

### install-onboard.sh 는 빌드 실패 시 demo 를 지운다 — 백업 필수

빌드 실패 후 로봇에 실행 가능한 demo 가 아예 없어짐 → 스크립트가 main.cpp/Makefile 은 롤백하지만 demo 바이너리는 rm 후 재생성 → 배포 전 `cp -p demo demo.bak-$(date +%Y%m%d-%H%M%S)` 필수(현행 롤백 지점: demo.bak-20260725-105748 등).

### Swift 에서 "\r\n" 은 단일 grapheme — CRLF 를 split 으로 못 자른다

Windows(PowerShell)/원격 출력 파싱이 통째로 실패하거나 한 줄로 뭉침 → Swift 문자열에서 `\r\n` 이 단일 grapheme cluster 라 `split(separator:"\n")` 이 줄을 못 나눔(trim `.whitespacesAndNewlines` 만으론 불충분) → 반드시 `components(separatedBy: .newlines)`. Gen2 markerMap 에서 재발한 이력 있음.

### adhoc 서명 앱의 codesign/spctl 경고는 정상

설치 검증 중 "unsealed contents in bundle root"·`spctl: rejected` 를 보고 빌드 실패로 오판 → install-app.sh 는 adhoc 서명이고 SwiftPM 리소스 .bundle 이 루트에도 존재 → quarantine 제거 후 로컬 실행 정상. App Store 경로는 별도(archive-app.sh --method app-store).


## 로봇 온보드

### 데모 재기동 순서 — 잔존 프로세스 있으면 새 demo 가 크래시

재기동한 demo 가 init 직후 조용히 죽음 → 이전 demo 가 CM730 시리얼을 잡고 있음(+실행중 바이너리는 ETXTBSY 라 make 도 실패) → 반드시 killall → sleep 1 → 재기동 순서, make 전에도 killall 선행.

### rc.local 은 walklab 모드를 안 켠다

재부팅/수동 재기동 후 로봇이 SOCCER 모드로 떠서 명령을 무시 → rc.local 은 `sleep 10; demo` 만 하고 /tmp 는 부팅 시 비워짐 → 재기동 전 `echo walklab > /tmp/df-pilot-mode`(영구화는 ~/.config/darwinforge/pilot-mode).

### NOPASSWD sudo 는 demo 절대경로·killall·reboot·service 뿐

`sudo -n bash -c '…'` 이 비대화형에서 실패해 배포 스크립트가 멈춤 → sudoers NOPASSWD 항목이 `/robotis/Linux/project/demo/demo`·killall·reboot·service 로 한정(bash/true 는 비번 필요) → sudo 는 demo 만 감싸고 나머지는 robotis 셸에서 수행. `sudo -n -l` 로 먼저 확인.

### deploy 스크립트 FILES 배열 / 소스 버전 스큐

온보드 make 가 없는 심볼/헤더로 실패 → 신규 헤더(BrokerageActions.h·AudioCue.h·ModeButton.h)를 deploy 스크립트 FILES 에 안 넣었거나, 로봇에 구버전 GamepadPilot.h 만 남아 상호 참조가 깨짐 → 항상 브로커리지 소스 전체를 일관 버전으로 함께 배포.

### 모션 페이지 체크섬 규칙(직접 패치 시)

바이트를 고쳤더니 모션이 조용히 무동작 → LoadPage 는 체크섬 불일치 시 조용히 ResetPage → 페이지 512바이트 sum ≡ 0xFF, 체크섬은 byte[31], `SetChecksum = 0xFF - sum`. 패치 후 타 페이지 byte-identical 검증까지.

### 빈 모션 페이지는 조용히 무동작

코드가 맞는데 모션이 안 나가고 로그만 `Page 12 has no action` → motion_4096.bin 의 해당 페이지가 비었거나 체크섬 실패(모션 데이터 문제, 코드 아님) → `forge-cli motion play --slot N --dry-run --follow-chain` 으로 이름·스텝수·체크섬 선확인, motion_4096.bin 128KB(256×512) 존재 확인.

### 동글이 안 보내는 버튼에 기능을 배선하지 마라 (M1~M4 / 스틱클릭)

후면 매크로 M1~M4 에 모션을 걸었는데 영원히 안 눌림 → 2.4G 동글이 XInput 으로 매핑하며 M1~M4 자리가 없어 코드 자체가 안 옴(프로브 3회 확정). 남는 314/316/317/318 은 SELECT/MODE/L3·R3 → 스틱클릭은 보행·헤드에 상시 사용하므로 3~8초 개루프 전신모션 배선 금지. 매핑 전 `/proc/bus/input/devices` 프로브 필수(비트맵은 32비트 워드로 디코드).

### 패드 절전 복귀 후 재ARM 필수 / 첫 버튼은 소비된다

패드가 다시 잡혔는데 조종이 안 됨 → ~10분 절전 후 USB 재열거(~1.3s)되며 disarm 상태로 복귀하고, 패드를 깨우는 첫 버튼 입력은 패드가 소비해 전송되지 않음 → 재획득 후 A(ARM) 재입력. 동글이 로봇 USB 에서 빠지면 walklab 은 떠도 장치 미인식.

### walklab 중 MODE 버튼이 무동작 — StatusCheck::Check 는 호출되지 않는다

walklab 모드에서 후면 MODE 버튼이 전혀 안 먹음 → 브로커리지가 `StatusCheck::m_is_started==0` 을 폴링하는데 StatusCheck::Check() 는 main 의 while(1) 안에서만 불리고 walklab 은 그 전에 Run() 에서 블로킹(main.cpp:229) → `MotionStatus::BUTTON`(8ms 갱신)을 직접 에지 검출.

### 실기 OP2 demo 엔 ROBOPLUS 모드가 없다

README 의 "MODE 6회 → WALKLAB" 절차가 안 먹음 → 이 로봇 StatusCheck.cpp 모드 순환은 READY/SOCCER/MOTION/VISION 뿐이라 ROBOPLUS anchor 기반 패치가 적용 불가(install-onboard.sh 가 DF_BUTTON_MODE 가드로 스킵) → WalkLab 진입은 auto-mode(/tmp/df-pilot-mode=="walklab") 경로로만.

### 측정·브링업 중엔 Mac DarwinForge 앱을 반드시 종료

실험 결과가 오염되고 로봇이 갑자기 재기동됨 → 앱의 connectOnboard 가 verify≠active 면 estop flag 를 rm 하고 demo 를 재기동, FallPreventionMonitor 도 동일 → 실기 계측 세션 전 Mac 앱 종료(Ally/Anbernic 조종 시에도 동일).

### 거짓 성공 데모 — 8080 소유자 오인·df-inbox 부재·경로 누락

원격 명령이 성공을 보고하는데 실제로는 아무 일도 안 함 → camera-start 가 walklab demo 의 8080 LISTEN 을 제 것으로 오인, df-inbox 는 이 로봇에 미설치인데 `2>/dev/null` 로 빈출력=정상 처리, 여러 데모의 바이너리 탐색 루프가 `/robotis/Linux/project/...` 경로를 누락해 실재하는 바이너리를 "not found" → 성공 판정은 실소유 프로세스/실경로 확인으로.

### balltrack.ini 절대경로 의존 + 현장 튜닝본 보존

볼 트래킹이 엉뚱한 색을 잡거나 화면이 어두움 → 브로커리지가 런타임에 `/robotis/Linux/project/demo/balltrack.ini` 절대경로로 읽고 없으면 ColorFinder 기본값+카메라 미설정 → 배포 시 최초 1회만 설치하고 현장 튜닝본은 덮어쓰지 말 것(HSV/노출은 조명따라 재튜닝, X 껐다켜기로 live 재로드).

### Gen2(darwin-m2)는 sudo 비번 필요 + systemctl 로 기동

OP2 절차를 그대로 써서 Gen2 기동이 실패 → Gen2 는 sudo 비밀번호 필요(Keychain 주입 + `sudo -S -p '' -v` 워밍업), 자동실행이 rc.local 이 아니라 systemd `darwin-demo.service`(User=root) 라 killall+nohup 이 아니라 `systemctl restart` 로 띄워야 함, 데몬 마커도 OP2 의 "switch fix" 가 아니라 `WalkLabBrokerage`+`/tmp/df-walklab-ack` → RobotProfile 분기 사용. root 잔존 `/tmp/df-pilot-mode` 는 sticky /tmp 때문에 사용자 write 거부 → `sudo -n rm -f` 선제 정리.

### TIME_BASE 스케줄에서 header.speed ↑ = 느림 (직관 반대)

속도 상수를 올렸는데 모션이 느려짐 → `wUnitTimeTotalNum=(time×speed)>>5`(Action.cpp:630) 이라 speed 가 클수록 총 스텝 시간이 길어짐 → 감속 배수는 EXPR_RETURN_SLOWDOWN ×2(≈1.95s) 채택(×3 은 실기서 "너무 느림").


## 앱 동작

### 앱은 샌드박스 — 외부 defaults 조작은 비신뢰

터미널에서 `defaults write` 로 플래그를 바꿨는데 앱이 무시함 → 앱이 샌드박스(~/Library/Containers/…)이고 실행 중이면 cfprefsd 캐시가 덮어씀 → 라이브 설정 변경은 앱 UI 로만.

