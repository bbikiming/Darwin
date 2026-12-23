# DarwinForge 시뮬레이터급 고도화 기획서

- 작성일 2026-12-23, 대상 브랜치 feature/gen2-wireless-ssh, 상태: 제안(미승인)

**이 문서를 읽는 법.** 이 문서를 만들면서 빌드·실행·측정한 것은 없다. 코드 근거는 모두 `feature/gen2-wireless-ssh` 브랜치 HEAD `d9682da`(작업 트리 clean)를 읽기만 한 결과다. 외부 근거는 대부분 검색 결과 요약으로 확인했고, 원문을 직접 읽은 것은 crates.io API 응답뿐이다. 모든 임계값·규모·일정은 첫 측정 뒤 다시 잡아야 하는 제안값이다.

**경로 약어.** `R` = `/Volumes/DATA/vibe_coding/Darwin-gen2-wireless`, `UI` = `R/app/ui/DarwinForge/Sources`, `CORE` = `R/app/core`. 이 세션의 체크아웃은 `/Volumes/DATA/vibe_coding/Darwin`(`claude/ally-w1-core`)이며, 두 디렉터리는 한 저장소의 워크트리다.

**태그.** `[실기]` = 실제 로봇과 소유자 입회가 필요하다. `[벤치]` = 조립된 로봇이 아니라 서보 1개를 지그에 물려서 한다. `[미확인]` = 코드로도 외부 출처로도 확인하지 못했다.

---

## 1. 결론 먼저

1. DarwinForge는 지금 제어·텔레메트리·키프레임 저작 앱에 기구학 뷰어가 붙은 상태이지 시뮬레이터가 아니며, 물리 라이브러리가 링크돼 있지 않고 앱의 "시뮬레이션"은 버스가 연결되지 않았다는 상태 이름이고 그 모드의 센서 값은 스크립트로 만든 신호다.
2. 이 프로젝트에서 "1군 수준"이 정직하게 뜻할 수 있는 것은 로봇 1대·용도 1개에 1군과 같은 방법(CPU MuJoCo 동역학, 이 로봇의 서보에서 식별한 액추에이터 모델, sim과 실기가 공유하는 명령 경로, CI에서 도는 결정론적 헤드리스 실행, 공개하는 sim 대 실기 오차)을 쓰는 것이며, 9개월 안에 시뮬레이션되는 것은 Mac이 스트리밍하는 경로뿐이고 로봇의 주력인 온보드 보행·Action 경로는 A18 스파이크가 성공해야 들어온다.
3. Isaac급 GPU 병렬 학습, RTX 센서 렌더링, 멀티로봇 포맷 허브, 플릿 단위 통계 검증은 목표가 아니며, 실기 데이터가 뒷받침하기 전에는 어떤 시뮬 결과도 "검증됨"이라고 부르지 않는다.
4. 가장 중요한 한 수는 측정 루프를 순서대로 세우는 것으로, 먼저 실기 데이터를 보호하고 무방비 송신 경로와 E-stop 결함을 막고, 다음에 MuJoCo·OP2 모델·MX-28 액추에이터 모델을 넣고, 마지막에 실기 로그로 채점한다.
5. 아래 과제를 전부 상한 규모로 하면 9개월이 아니라 약 13–15개월이므로 9개월 컷을 따로 명시했고, 렌더링 품질·저작 도구·최적화 고도화는 갭 수치가 생긴 뒤로 미룬다.

---

## 2. "1군 수준"의 정의와 이 프로젝트에서의 현실적 목표

### 1군이 실제로 하는 일

조사에서 확인된 1군의 공통 방법은 도구 이름이 아니라 절차다.

- **축약 좌표 강체 동역학과 접촉 솔버.** MuJoCo(DeepMind가 공개한 물리 엔진, Apache-2.0)가 대표적이다. DeepMind의 OP3 축구 연구는 MuJoCo로 만든 시뮬레이션에서 학습한 정책을 20관절 Robotis OP3에 zero-shot으로 옮겼다. RoboCup 팀 Bit-Bots는 Webots에서 MuJoCo로 옮기는 중이고(2026 TDP는 전환했다고 쓰지만 같은 해 설문은 둘을 함께 적는다), Rhoban은 실기 전에 동적 거동을 확인하는 용도로 MuJoCo를 점점 더 쓴다고 밝혔다.
- **sim과 실기가 같은 제어 프로그램.** Unitree의 배포 바이너리는 네트워크 인터페이스 인자만 바꿔 시뮬레이터(`--network=lo`)와 로봇을 구동하고, README는 시뮬레이션 배포를 먼저 하라고 권한다. Isaac에서 학습하고 MuJoCo에서 sim2sim(다른 시뮬레이터에서 다시 확인하는 것)을 하는 흐름은 `unitree_rl_gym`·`unitree_rl_lab` 저장소의 것이다.
- **하드웨어 전 시뮬 검증.** Agility는 통로 폭·마찰·조명·밀기 힘을 바꾸는 스크립트 스트레스 테스트를 돌리고 같은 정책을 MuJoCo 파이프라인에서 다시 확인한다(벤더 발표 자료).
- **파라미터 랜덤화.** Figure는 수천 대의 시뮬 로봇에 로봇별 물리 파라미터를 랜덤화한다.
- **식별된 액추에이터 모델.** Rhoban의 BAM은 토크 센서 없이 진자 지그로 서보 마찰 모델을 식별한다(공개 파라미터는 MX-64·MX-106 등이며 MX-28은 없다). Yu et al. 2019는 Darwin OP2(MX-28T 20개)에 2단계 시스템 식별을 적용해 전진·후진·횡보 보행을 옮겼다(시뮬레이터는 DART).
- **sim·실기 공용 로그.** MCAP(타임스탬프가 붙은 메시지를 담는 로그 컨테이너 형식)는 ROS 2 Iron부터 기본 bag 형식이다.

sim 대 실기 차이를 재는 표준 지표는 없다. 공개 실무는 추종 오차 갭, 성공 일치율, sim-실기 상관계수를 쓴다(arXiv 2510.20808).

### 이 프로젝트가 할 수 없는 것

Isaac Sim은 macOS에서 로컬로 돌지 않는다(macOS용 다운로드는 원격 스트리밍 클라이언트뿐이다). mjlab은 macOS에서 CPU로만 돌고 학습은 권장되지 않는다. Newton도 macOS에서는 CPU 전용이다. 온보드 코드는 C++03이어서 로봇 위에서 신경망 추론을 돌리기도 어렵다. 따라서 GPU 병렬 학습과 그에 딸린 것은 범위 밖이다.

### 현실적 목표

아래 진단표의 척도로 **레벨 3("이 로봇에 대해 독립 기준과 대조하고, 수치를 공개하고, CI로 막는다")** 을 Mac 스트리밍 경로와 정지 자세에 한해 달성하는 것이 9개월 목표다. 세 가지 규칙을 함께 둔다.

- "sim에서 검증됨"이라는 말에는 모델 버전과 스코어카드 참조가 붙어야 한다(AD9).
- 물리 판정은 스코어카드가 나오기 전에는 권고일 뿐이고, 시뮬 PASS가 기존 확인 절차를 없애지 않는다.
- 실기와 벤치 서보가 없으면 `*` 표시 목표는 레벨 2에서 멈춘다.

---

## 3. 현재 수준 진단표

**척도(0–4).**

- **0** 없음, 또는 이름만 있음.
- **1** 스텁·프록시: 스크립트나 휴리스틱 대용품이며 로봇 모델에서 유도되지 않음.
- **2** 동작하지만 미검증: 실제 방법을 쓰고 로봇 없이 테스트되지만 독립 대조가 없음.
- **3** 이 로봇에 대해 검증: 독립 기준(해당하면 실기, 아니면 두 번째 구현)과 대조했고, 수치를 공개하고, CI로 막음.
- **4** 좁은 범위에서 1군 실무: 레벨 3에 랜덤화 스윕, 두 번째 시뮬레이터 대조, 지속적인 실기 회귀를 더함.

목표는 9개월 시점이다. `*`는 실기 세션과 벤치 서보(9장 질문 2·3)에 달려 있고, 없으면 2에서 멈춘다. 9개월 안에 4를 목표로 하는 행은 없다.

| 역량 | 현재 상태(근거) | 1군 기준 | 현재 | 9개월 목표 |
|---|---|---|---|---|
| 물리/동역학 | 없음. 어떤 `Cargo.toml`·`Package.swift`에도 물리 의존성이 없고 SCNPhysics 사용도 없다. dt를 받는 FFI 호출은 `fc_walk_tick` 하나(`CORE/forge-ffi/src/lib.rs:1239-1266`) | 축약 좌표 강체 동역학(MuJoCo, PhysX articulation, Drake) | 0 | 3* (Mac 스트리밍 경로 한정) |
| 접촉 | URDF 리그에서 가장 낮은 발바닥을 y=0으로 붙이는 기구학적 스냅(`UI/DarwinForgeUI/Visualization/MeshRig.swift:128-161`). FSR이 없으면 5 mm 높이로 "접촉" 판정 | 마찰을 조정할 수 있는 soft/convex 접촉 솔버 | 0 | 2 (마찰 미끄럼 시험 1회로는 접촉 모델이 검증되지 않는다) |
| 액추에이터 모델 | 로봇이 아닌 모든 경로에서 present position이 goal과 즉시 같다. 쓰기 함수가 있는 게인은 P뿐 | 식별된 서보 모델(Rhoban BAM, Yu et al. 2019) | 0 | 3* (벤치 서보 1개에서 식별했다는 뜻이며 로봇에 달린 20개에 대한 주장이 아님) |
| 센서 시뮬 | 정현파 IMU와 선형 온도 램프(`WalkLabSession+SensorUpdates.swift:153-173, 219-229`). FSR·관절·카메라 시뮬 없음 | 시뮬 상태에서 유도한 IMU·엔코더·발 힘 | 1 | IMU·관절 3* (자이로 스케일을 실측해야 3, 안 하면 2). 카메라는 0 유지 |
| 모델 충실도 | 질량은 실값(합 3.1269 kg). 관성 텐서 23개가 동일한 placeholder, 관절 한계는 공통값, 충돌 형상이 시각 메시와 같다(`R/vendor/robotis-op2-common/urdf/`) | CAD 유래 관성, 별도 충돌 형상(Menagerie OP3 방식) | 1 | 2 (CoM 실측을 필수로 넣으면 3*) |
| 기구학/IK/충돌 | Swift URDF FK, DLS IK, OBB 자기충돌이 동작한다. CoM·자기충돌은 표시 전용이고 송신 전 검증에 연결되지 않는다. IK는 Studio에서 자세 편집 입력이며 live apply가 켜져 있으면 드래그 종료 시 로봇으로 송신된다. Rust 게이트는 각도 규칙 4개 | 검증기와 뷰어가 공유하는 단일 모델, convex 거리 질의 | 2 | 3 (MuJoCo와 교차 검증, 게이트에서 사용) |
| 모션 저작 | 페이지 편집기가 동작한다. 페이지당 최대 7스텝, 단일 트랙, 자동 저장 없음, 저장한 문서 JSON을 파일로 다시 열 수 없음 | R+ Motion 2.0 타임라인이 기준선 | 2 | 2 (신뢰성 보강. 커브 편집기는 보류) |
| 궤적 검증 | 규칙·프록시 검사. Motion Studio의 "로봇에서 실행"과 LIVE 토글은 전부 우회한다(`MotionStudioView.swift:341-360, 575-585`) | 단일 실행 파이프라인, 하드웨어 전 시뮬 롤아웃 | 1 | 2 (단일 게이트와 기하 검증). 스코어카드로 보정된 동작 클래스에 한해 3* |
| 렌더링/뷰포트 성능 | SceneKit, 30 fps 상한, 동기·무캐시 메시 로드. `Visualization/**`에는 계측 코드가 없다(헤드리스 스냅샷 렌더 시간 기록과 다른 모듈의 os_signpost는 있다) | 프레임 시간 예산, 렌더율과 상태율의 분리(공학적 판단이며 인용 사실이 아님) | 2 | 3 (측정된 예산을 게이트로) |
| 결정론·헤드리스·배치 | MainActor 위의 wall-clock 타이머(WalkLab 10 Hz, MotionPlayer 60 Hz), Rust 재생기는 8 ms sleep, 주입 가능한 clock 없음, 시드 없는 난수 | 고정 스텝, 시드, 실시간보다 빠른 실행, CI 실행 | 1 | 3 |
| 데이터 로깅/재생 | Mac 측 타임스탬프로 JSONL 기록. 재생 없음(`RobotPort.swift:9-11`에 예정으로만 적혀 있다) | MCAP과 시간 스크럽 뷰어, sim·실기 공용 | 1 | 3 |
| sim-to-real 루프 | 식별도 비교도 없다. 로컬의 실기 데이터는 10 Hz 약 25초이고 관절은 4개만 들어 있다. 인덱스된 trial 1021건 중 실기는 0건 | 실기 로그를 sim에 재생, 갭 추적, sim2sim 게이트 | 0 | 3* (Mac 스트리밍 경로와 정지 자세 한정. 온보드 경로는 A20이 성사돼야 포함) |
| 상호운용/스크립팅 | 자체 JSON, `.mtn` 방언, `motion_4096.bin`. CLI는 텍스트 출력, MCP는 합성만 | MJCF/URDF 입출력, MCAP, Python 구동 API | 1 | 2 (MJCF export, MCAP, JSON CLI/MCP. 앱 내 Python 없음) |
| 엔지니어링 품질 | Swift 테스트 3696건 실행/0 실패/3 skip(`PROGRESS.md` 2026-12-06 기록. 소스 grep으로는 `func test` 3644개), Rust `#[test]` 388개. CI는 `main`에만 걸려 있고 작업 브랜치는 551커밋 앞서 있다. 벤치 없음 | 모든 변경을 수치·성능까지 회귀 테스트 | 2 | 3 |

현재 0점인 행은 물리/동역학, 접촉, 액추에이터 모델, sim-to-real 루프 네 개다.

---

## 4. 개선 과제

**규모.** 에이전트를 쓰는 개발자 1인의 집중 작업 상한이다. **S** ≤ 1주, **M** ≤ 1개월, **L** > 1개월. 아래 표의 순서가 권고 실행 순서다. "컷"은 9개월 종료 조건에 걸리는지를 뜻한다(필수 = 종료 조건에 걸림, 진행 = 착수하되 종료 조건에 걸지 않음, 밖 = 9개월 범위 밖).

| 순서 | ID | 제목 | 규모 | 단계 | 선행 | 실기 | 컷 |
|---|---|---|---|---|---|---|---|
| 1 | A01 | 실기 데이터셋 보호와 버전 관리 | S | 0 | 없음 | 아니오 | 필수 |
| 2 | A02 | 단일 보호 송신 경로와 앱 내 검증 | M | 0 | 실기 세션은 A04 뒤 | 예 | 필수 |
| 3 | A04 | E-stop 지연 측정(A04a)과 결함 수정(A04b), 실기 세션 규약 | M | 0 | 없음 | 예 | 필수 |
| 4 | A03 | 작업 브랜치 CI, 결정론적 시간축, 정직한 라벨 | M | 0 | 없음 | 아니오 | 진행 |
| 5 | A06 | MuJoCo 내장 코어(go/no-go 스파이크 먼저) | 스파이크 S, 본체 M | 0→1 | A03, A05 | 아니오 | 필수 |
| 6 | A18s | 온보드 Walking/Action 호스트 빌드 스파이크 | S(시간 단위) | 0 | 없음 | 아니오 | 진행 |
| 7 | A05 | 시뮬레이션급 OP2 모델 | M | 0→1 | FK 대조는 A06 | 정지 상태 계량만 | 필수 |
| 8 | A07 | 1단계 MX-28 액추에이터 모델과 정적 처짐 식별 | M | 1 | A06, A04, 전 관절 읽기 | 예 | 필수 |
| 9 | A19 | 관절 영점 오프셋 반영 | S | 1 | 없음 | 로봇 설정 읽기 | 진행 |
| 10 | A09 | 소스 타임스탬프, direct-bus BULK_READ, MCAP | M | 1(1–2단계)→2 | A01, A04 | 예 | 1–2단계 필수 |
| 11 | A16a | 기하 검증기(물리 롤아웃 불필요) | M 이하(분할 후 재산정) | 1 | A02, A05, A06 | 아니오 | 진행 |
| 12 | A15a | 최초 갭 수치: 로그를 `fc_sim_*`로 재생 | M 이하(분할 후 재산정) | 1 끝 | A06, A07, 전 관절 로그 | 예 | 필수 |
| 13 | A08 | 뷰포트 측정 기준선, 시뮬 디버그 시각화, 수정 3건 | M | 1 | A03 | 아니오 | 기준선·시각화 진행, 수정 3건 밖 |
| 14 | A14 | 온보드 관절 텔레메트리 | M | 2(3–5개월) | A04, A09 | 예 | 필수 |
| 15 | A11 | MX-28 벤치 식별과 버전 있는 `actuator_model` | M | 2 | A06, A07, A09 | 벤치 | 진행 |
| 16 | A10 | 가상 로봇 `SimBus` | L(또는 3분할) | 2 | A03, A06, A07, A15a 뒤 | 아니오 | 진행 |
| 17 | A15b | 골든 스위트, 재생 어댑터, stock MuJoCo export | M | 2 | A15a, A09, A11 | 예 | 진행 |
| 18 | A13 | 저작 모션의 단일 샘플러와 문서 신뢰성 | M | 2 | A02 | 예 | 진행(Clip은 밖) |
| 19 | A16b | 물리 롤아웃 판정 | M | 2 | A15, A13 스키마·샘플러 | 예 | 진행 |
| 20 | A12 | Rust 코어의 단일 보행 생성기 | M | 2 | A06, A10 | 예 | 밖 |
| 21 | A17 | 접촉 식별과 시드 강건성 스윕 | M | 2 후반 | A11, A15 | 예 | 밖 |
| 22 | A18 / A20 | 펌웨어 인더루프 전체 / 온보드 생성기를 `fc_sim`에 직접 연결 | L / 소규모(미산정) | 조건부 | A18s 결과 | 예 | A18 밖, A20은 A18s 성공 시 진행 |

용어를 먼저 정리한다. **SYNC_WRITE**는 Dynamixel 프로토콜에서 여러 서보에 한 패킷으로 값을 쓰는 명령이고 **BULK_READ**는 여러 서보에서 한 번에 읽는 명령이다. **E-stop**은 비상 정지다. **FFI**는 Rust 코어를 Swift에서 부르는 C 인터페이스다. **MJCF**는 MuJoCo의 모델 형식, **URDF**는 ROS 계열의 로봇 기술 형식이다. **CoM**은 질량 중심, **CoP**는 압력 중심, **FK/IK**는 정기구학/역기구학이다. **RMSE**는 평균 제곱근 오차다. **크래들**은 로봇을 매달아 두는 정비 거치대다. **TEL2**는 온보드 프로그램이 UDP로 보내는 텔레메트리 레코드다. **MSRV**는 크레이트가 요구하는 최소 Rust 버전이다.

### A01. 실기 데이터셋 보호와 버전 관리 — S, Phase 0

- **무엇/왜.** 이후의 모든 수치가 실기 기록에 달려 있는데 지금 저장소가 그것을 잃고 있을 수 있다.
- **현재 근거.**
  - `WalkSessionLogger.swift:76-82`가 Application Support 경로를 하드코딩하고, init에 디렉터리 인자가 없으며, Tests에서 15번 생성된다. 보존 한도는 30세션이다(`:229`).
  - 로컬 저장소 전체는 76,329개 파일 / 311 MB이고 그중 `trials/`가 73,743개 / 288 MB다.
  - 세션 파일 30개 중 27개는 헤더 한 줄뿐이다. 나머지 3개는 실기로 표시돼 있고 샘플은 58+105+87 = 250개(약 25초)이며 `jointStates`에는 관절 4개만 들어 있다.
  - `trials/index.json`의 1021건은 실기가 0건이고, 전부 durationSec 0·stabilityScore 0·overallScore 0.35이며 997건이 'march'다. 인덱스는 trial 파일의 약 1.4%만 가리킨다.
  - 테스트가 운영 저장소에 쓴다는 것은 코드 경로에서 바로 따라 나오지만 테스트를 돌려 확인하지는 않았다. 위 수치가 테스트 부산물이라는 것은 추정이다.
  - 추천기 기본값은 `realRobotOnly: false`다(`WalkTrialRecommender.swift:44-46`). `realRobotOnly: true` 오버로드는 이미 있다.
  - `WalkTrialStore.init(testDirectory:)`와 `CockpitPilotRecorder.init(manifest:rootOverride:)`는 이미 경로를 주입할 수 있다. 실제 빈틈은 `WalkSessionLogger`와, 세션 종료 시 `WalkTrialStore.shared`에 쓰는 코드(`WalkLabSession+Trials.swift:166`)다.
  - 낙상 기록기(`FallTelemetryRecorder.swift`)에는 실기/시뮬 출처 필드가 없다.
  - 세션·trial에 `schemaVersion`이 없고 TEL2의 `ts_ms`·`seq_applied`·phase·래치 진폭이 저장되지 않는다는 초안의 주장은 이번 검증 범위에 없었다 `[미확인]`.
- **기준.** real-to-sim 작업은 정리된 실기 로그에 의존한다(Yu et al. 2019, ASAP).
- **산출물.**
  - 다른 무엇보다 먼저, 실기 세션 3개와 FallEvents·CockpitPilot 아카이브의 사본.
  - 오염 추정을 확정하거나 반박하는 디렉터리 해시 테스트를 가장 먼저 작성.
  - `WalkSessionLogger`에 저장 루트 주입, 세션 종료 경로가 `shared` 대신 주입된 저장소를 쓰도록 변경. 낙상 기록기의 경로 하드코딩 여부는 확인 대상이다.
  - 개수 기반 보존에서 제외되는 append-only `real/` 저장소.
  - 헤더의 `schemaVersion`, 샘플별 TEL2 필드 저장.
  - 낙상 기록기에 실기/시뮬 출처 필드와 로봇 타임스탬프 추가.
  - 추천기와 자동 튜너가 기구학 "sim" trial을 기본으로 제외(기본값만 뒤집으면 된다).
  - 아무것도 지우지 않는 분류 전용 스크립트. 인덱스에 없는 파일도 처리해야 한다.
- **수용 기준(실기 불필요).**
  - `swift test` 전체 실행 전후로 운영 저장소의 디렉터리 해시가 같다.
  - 실기 세션 하나가 이후 sim 세션 100개를 거쳐도 남는다.
  - sim뿐인 인덱스에서 추천기가 "실기 데이터 부족"을 반환한다.
  - 픽스처 TEL2 줄이 로봇 타임스탬프와 함께 왕복한다.
- **선행.** 없음.
- **위험.** 원인이 추정이다. 311 MB 저장소의 정리는 삭제이므로 소유자의 명시적 동의가 필요하다. 저장 루트는 샌드박스 컨테이너나 사용자가 고른 디렉터리 안에 있어야 한다.

### A02. 단일 보호 송신 경로와 앱 내 검증 — M, Phase 0

- **무엇/왜.** 가장 쓰기 편한 저작 경로가 가장 보호되지 않는다. 시뮬레이터를 넣기 전에 이것부터 막는다.
- **현재 근거.**
  - Motion Studio의 실행 경로(`MotionStudioView.swift:341-360`)와 `applyToHardware`(`:575-585`)는 자세마다 `bus.setPosition`을 20번 호출하고 `precheck_motion`, `SafeMotion.verify`, HighRisk 확인이 없다. LIVE 토글(`TransportBar.swift:523-528`)도 같다. 실행은 현재 자세가 아니라 항상 `.walkReady`에서 시작한다.
  - SYNC_WRITE 함수 `setPositions`가 있지만(`UI/ForgeCore/Bus.swift:437`) 이 경로는 쓰지 않는다.
  - 위치를 쓰는 호출자는 `ForgeCore` 밖에 12개 파일이 있다: `Claude/IntentDispatcher.swift`(464행은 LLM 인텐트 경로의 직접 `bus.setPosition`), `JointControlView.swift`, `DesignSystem/DFSlider.swift`, `Studio/StudioView.swift`(IK 핸들 드래그 포함), `Teach/TeachCapture.swift`, `Pilot/PilotHeadTracker.swift`, `Expert/WalkDiagnostics/WalkDiagnosticsView.swift`, `WalkLab/WalkLabSession+AutoRecovery.swift`, `+MobileFreeform.swift`, `+WalkCycleEngine.swift`, `ConnectionStore.swift`, `Motion/MotionStudioView.swift`.
  - Swift `MotionPage`에는 `safety_class`가 없고(`MotionDoc.swift:43-84`) Rust는 없으면 Safe로 채운다(`page.rs:71-73, 104-105`).
  - `velocity.rs`는 `play_ms <= 0`을 건너뛰고(`:72-74`) 인접 키프레임만 보며 진입 전이를 검사하지 않는다. 임계값은 5.2 / 11.3 raw/ms다. URDF 속도 한계는 5.65 rad/s(약 3.69 raw/ms)인데 공식 페이지의 p99가 4.735 raw/ms다.
  - 규칙 기반 자기충돌 검사는 문서화된 규칙 5개 중 4개만 구현했다(`self_collision.rs:66-143`).
  - Rust `MotionPlayer`는 `precheck_motion`을 호출하지만, 그 함수는 HighRisk 확인과 충돌 규칙 4개만 본다(`control/mod.rs:210-232`). 관절 한계·속도 검증기는 synth 파이프라인에만 있다.
  - `ValidatorReport`는 직렬화가 안 되고(`synth/validator/mod.rs:28`), CLI는 텍스트 줄을, MCP는 markdown 문자열을 낸다. FFI에는 검증 진입점이 없어 Synth 인스펙터가 터미널 명령을 안내한다.
  - 정적 안정성 검증기는 Pass를 내지 않는다. 좌우 hip-pitch raw 차이가 1700을 넘으면 Fail, 그 외에는 Warn이다. `single_foot_ok`를 주면 검사를 건너뛰는데 이 값은 MCP 호출자(LLM)가 줄 수 있다(`forge-mcp-synth/src/tools.rs:189, 209`).
- **기준.** sim과 로봇의 단일 명령 경로(Unitree 배포 바이너리)와 하드웨어 전 시뮬 단계. 이들 도구에 검증 게이트가 내장돼 있다는 근거는 없다 `[미확인]`. 게이트는 이 프로젝트 자체의 요구다.
- **산출물.**
  - "게이트"의 정의: `precheck_motion`과 synth 검증기(관절 한계, 속도)의 합집합. 직렬화 가능한 공용 리포트 타입과 CLI·MCP의 JSON 출력.
  - FFI `fc_motion_validate`.
  - Swift `MotionExecutor`: 게이트, HighRisk 확인, 현재 자세 기준 진입 전이 검사, 프레임당 SYNC_WRITE 1회. 관절 마스크를 받아 마스크된 ID에는 쓰지 않는다.
  - 버스 API 수준의 허용 목록 테스트: 모든 Sources에서 위치 쓰기 API를 부르는 호출자가 검토된 목록에 있어야 하고, 각 호출자에 보호 수단(게이트, SafeMotion, 보행 스트리밍, 단일 관절 조그)이 적혀 있어야 한다. 기존 12개 파일을 이 과제에서 분류한다.
  - 호스트 밖 우회로 두 개를 명시적으로 처리: 로봇에서 `Action::Start`로 실행되는 페이지, 그리고 MCP/CLI가 `motion_4096.bin`에 커밋하는 경로(커밋 시점에 같은 게이트).
  - MCP 호출자가 `single_foot_ok`를 세우거나 소견을 지울 수 없게 한다.
  - `play_time 0` 거부, `safety_class` 왕복, 다섯 번째 충돌 규칙.
  - 액추에이터 무부하 속도 대비 "추종 가능성" 소견. 공식 페이지가 이미 넘기 때문에 권고로만 둔다.
  - 권고 소견에만 적용되는 기록형 override. 관절 한계, 진입 점프, 0 ms, HighRisk 확인은 override할 수 없다.
  - 실행 대상을 밝히는 UI 라벨("호스트 스트리밍" 또는 "로봇 Action 페이지").
  - 가속도 검사는 넣지 않는다. 대조할 MX-28 가속도 한계가 없다.
- **수용 기준(실기 불필요, `MockBus`).**
  - 한 번의 실행이 프레임당 정확히 한 번의 sync-write를 내고 단일 관절 위치 쓰기는 0회다.
  - 마스크된 ID로 가는 쓰기가 0회다.
  - 한계 위반, 0 ms 점프, 2000카운트 진입 점프 픽스처가 버스 쓰기 0회로 거부된다. 대상 경로는 허용 목록 테스트가 열거한다.
  - HighRisk 페이지는 확인 없이 송신되지 않는다.
  - 공식 16개 페이지의 판정 등급이 유지된다. 단, 공식 페이지에 0 ms 스텝이 있는지 먼저 확인하고 이 문구를 확정한다 `[미확인]`.
  - CLI, MCP, FFI가 같은 골든 JSON을 낸다.
  - PATH에 `cargo`가 없어도 앱이 검증한다.
- **수용 기준 [실기].** A04의 E-stop 상한이 정해진 뒤, 크래들에서 다리 토크를 끈 채 상체 전용 페이지로 구 경로와 신 경로를 한 번씩 재생하고, 끝난 뒤 다리 ID의 torque-enable을 읽어 0인지 확인한다.
- **선행.** 코드는 없음. 실기 세션은 A04 뒤.
- **위험.** 20회 쓰기 대신 SYNC_WRITE 1회로 바꾸면 관절이 목표를 받는 시점이 달라져 동작이 달라질 수 있다(미측정). 검증이 인터랙티브 경로에 지연을 더한다. 더 엄격한 게이트가 지금 쓰는 모션을 막을 수 있다. goal position 쓰기가 Protocol 1.0 서보의 토크를 다시 켜는지는 기억에 의존한 추정이며 MX-28 e-manual로 확인해야 한다 `[미확인]`. 그래서 관절 마스크가 필요하다.

### A04. E-stop 지연 측정과 결함 수정, 실기 세션 규약 — M, Phase 0, [실기]

- **무엇/왜.** 여러 과제가 버스 트래픽을 늘리거나 서보에 닿는 내용을 바꾼다. E-stop이 얼마나 빨리, 확실히 듣는지 알기 전에는 어느 것도 실기에 올리지 않는다. 측정만으로는 부족하다. 이미 기록된 결함을 고쳐야 한다.
- **현재 근거.**
  - `R/BLOCKERS.md` B-LAT3: 지연 샘플 0건. 원인은 물리적 정지 시각을 찍을 방법이 없다는 것이고, 외부 UDP E-stop이 pilot을 disarm하지 않는 결함과 arming 타임아웃 부재도 적혀 있다.
  - B-LAT1: UDP fast lane은 완성돼 있으나 Mac 핸드셰이크가 쓰이지 않아 "100% 미배선"이다.
  - `motionPlaySlot`이 버스 락 밖에서 돌며 IMU 폴링·E-stop과 경합한다(`R/PROGRESS.md:338`. `Bus.swift:295-300`은 의도적이라고 문서화).
  - `fc_emergency_stop`은 실행 중인 Rust `MotionPlayer`를 취소하지 않는다(`lib.rs:1001-1021`, `PROGRESS.md:341`). Swift WalkLab E-stop만 먼저 `motionPlayCancel`을 부른다(`WalkLabSession.swift:1662`).
  - E-stop 선점 플래그 테스트는 이미 있다(`forge-core/src/dynamixel/bus.rs:250, 262`, `forge-ffi/src/lib.rs:1700, 1718`).
  - `R/firmware-patches/tools/onboard-bench.py`의 E-stop 측정(`:302-333`)은 온보드 UDP 경로에서 TEL2 phase 정지를 보는 것이다. Mac direct-bus E-stop이나 물리적 정지 시간은 재지 못한다. `Safety/EStopVerifier.swift`는 1초 기다린 뒤 속도를 볼 뿐 지연을 재지 않는다.
  - B-FLD2: 호스트 테스트는 통과했지만 아직 배포되지 않은 펌웨어 변경이 쌓여 있다.
- **기준.** 외부 표준을 인용하지 않는다. 프로젝트 자체의 하드웨어 안전 규칙(`CLAUDE.md`)이다.
- **산출물.**
  - **A04a 측정.** 두 실행 모드를 두 도구로 잰다. 온보드 모드는 Mac 앱을 닫고 `onboard-bench.py`로. Direct-bus 모드(A02 스트리밍, A09 BULK_READ, Motion Studio가 쓰는 모드)는 새 Mac 측 계측으로, E-stop 호출부터 torque-enable 읽기값 0 / present speed 0까지를 50 Hz 스트리밍 중과 `fc_motion_play_slot` 재생 중에 잰다. 어느 지연을 상한으로 삼는지, 물리적 정지를 무엇으로 관측하는지 명시한다(TEL2 phase 정지는 대리 지표일 뿐이다).
  - **A04b 수정.** Mac 핸드셰이크를 배선해 UDP fast lane이 실제로 쓰이게 한다(B-LAT1). 외부 UDP E-stop이 pilot을 disarm하게 하고 arming 타임아웃을 넣는다(B-LAT3). `motionPlaySlot`의 락 밖 실행 문제를 처리한다. `fc_emergency_stop`이 Rust `MotionPlayer`를 취소하게 한다.
  - 허용 상한은 측정 전에 소유자가 숫자로 승인한다. 그렇지 않으면 어떤 측정값이든 통과한다.
  - 세션 규약 문서: 세션당 동작 변경 1개, 롤백 단계, 배포된 바이너리 보관, 단일 변경 배포, B-FLD2 적체 처리 결정, trial 예산, 온도·배터리 한계, 낙상 보호.
  - A10용 인터록 요구: 시뮬 버스가 실제 버스와 동시에 열리거나 혼동될 수 없어야 한다.
- **수용 기준(실기 불필요).** `fc_emergency_stop`이 재생 중인 Rust `MotionPlayer`를 멈추는 테스트. 핸드셰이크 배선 테스트. 외부 UDP E-stop 뒤 pilot이 disarm 상태인지 보는 호스트 테스트.
- **수용 기준 [실기].** 두 모드 각각에서 B-LAT3에 샘플과 분포가 생기고, 사전 승인한 상한 안에 든다. 수정 뒤 다시 잰다. A02 스트리밍, A09 BULK_READ, A14는 이 전에 실기에 가지 않는다.
- **선행.** 없음.
- **위험.** 소유자의 시간이 든다. 측정값이 나쁘면 고칠 때까지 뒤 과제가 막힌다. 펌웨어 배포와 재기동은 물리적 움직임을 일으킨다.

### A03. 작업 브랜치 CI, 결정론적 시간축, 정직한 라벨 — M, Phase 0

- **현재 근거.**
  - `R/.github/workflows/ci.yml`은 `main`에만 걸려 있고 작업 브랜치는 551커밋 앞서 있다. `fitness-check.sh`, `coverage.sh`, SwiftLint, 펌웨어 호스트 테스트는 CI에 없다.
  - 57행의 `runs-on: macos-14`는 GitHub가 2026-11-02에 은퇴시킨 러너 이미지다. Swift 잡은 551커밋 적체와 무관하게 라벨을 바꿔야 돈다.
  - CI는 Rust `stable`을 설치하므로 선언된 MSRV 1.78은 어디에서도 강제되지 않는다.
  - ADR-013이 `MockClock`을 명시하지만 존재하지 않는다. Swift 소스에 `Date()`가 250번 나온다.
  - `motion/player.rs:28, 141-156`은 wall clock으로 sleep하고, WalkLab tick은 10 Hz `Timer`다(`WalkLabSession+Start.swift:269`).
  - `Expert/WalkDiagnostics/SyntheticImuGenerator.swift:130-131`의 난수에 시드가 없다.
  - 벤치가 없고 `measure`를 쓰는 파일은 `TimingBaselineTests.swift` 하나다.
  - "시뮬레이션" 모드는 연결 상태 라벨이다(`RootView.swift:159, 205`. 배지 문구는 "안전한 시뮬레이션 모드 — 실 로봇으로 명령이 가지 않아요").
  - `BalanceExperimentControls.swift:311`의 위험 문구는 하이브리드 알고리즘이 "시뮬에서만 검증됨"이라고 쓴다. 경고이긴 하나, 보정기를 무시하는 스크립트 IMU로 검증할 수 있는 범위를 과장한다.
- **기준.** 결정론적 헤드리스 스텝과 CI 회귀는 조사한 모든 벤치마크 목록에 있다.
- **산출물.**
  - 작업 브랜치와 그 PR에 CI 트리거, macOS 러너 라벨 교체.
  - `make -C firmware-patches/walklab-brokerage/tests`, fitness check, SwiftLint 잡(처음에는 경고만).
  - MSRV 잡을 추가하거나 1.78이 명목값임을 받아들이는 결정.
  - Rust `Clock` trait과 Swift 프로토콜(실제·수동 구현). `motion/player.rs`와 WalkLab tick에 먼저 적용.
  - 시드 난수 배관.
  - 배지를 "dry run / 기구학 미리보기"로 바꾸고, "시뮬에서 검증됨" 문구를 "보정기를 무시하는 스크립트 IMU에서만 실행됨"으로 고친다.
  - 임계값 없이 산출물만 저장하는 벤치 하네스.
- **수용 기준(실기 불필요).**
  - 작업 브랜치에 push하면 모든 잡이 돈다.
  - `MotionPlayer`가 수동 clock으로 3스텝 페이지를 정확한 tick 수로 재생하고 wall time 10 ms 미만이다(제안).
  - 같은 시드의 합성 IMU 실행 두 번이 바이트 단위로 같다.
  - 새 라벨을 문자열 테스트가 덮는다.
- **선행.** 없음.
- **위험.** CI를 한 번도 거치지 않은 551커밋이 빨갛게 열릴 수 있으니 분류 시간을 제한한다. 저장소가 비공개면 macOS 러너 비용이 든다 `[미확인]`. GitHub는 macos-15 이미지 은퇴 뒤(2027년 가을) x86_64 macOS 러너 지원을 끝낸다고 밝혔다.

### A06. MuJoCo 내장 코어 — 스파이크 S(Phase 0), 본체 M(Phase 1)

- **현재 근거.** 물리 라이브러리가 링크돼 있지 않다. FFI export는 36개이고 시뮬 월드용은 없다. 모든 루프가 wall-clock 타이머이며 WalkLab tick은 한 번에 100 ms를 가정한다(`WalkLabSession+Tick.swift:108`). App Store용 entitlements 파일이 있어(내용은 읽지 않았다) 샌드박스가 실제 제약이다.
- **기준.** `mjModel`/`mjData` 분리 구조의 CPU MuJoCo. DeepMind OP3 축구 연구, Unitree의 sim2sim 단계, Bit-Bots와 Rhoban이 쓴다.
- **산출물: 스파이크(1주 이내).**
  - 버전 핀. 현재 최신은 4.2.0(2026-12-16)이다. 4.0.0(2026-11-06)은 파괴적 변경이 있는 메이저 릴리스이고(중복 include 거부, cable 플러그인/composite 제거, RK4 동작 변경) 4.0.1이 sparse-Cholesky 버그를 고쳤다. 후보는 3.17.0(확인된 마지막 3.x), 4.1.0(universal2 사전 빌드가 있는 마지막), 4.2.0(사전 빌드가 arm64 전용)이다.
  - 링크 방식 두 가지를 모두 시험한다. upstream은 네이티브 정적 빌드를 지원하지 않는다(정적 링크는 WebAssembly 빌드에서만 켜진다는 설명이 upstream PR #2693에 있고, mujoco-rs는 이를 위해 수정한 포크를 유지한다. PR #2693의 병합 여부는 `[미확인]`). 그래서 (a) CMake 패치나 포크를 들고 가는 정적 아카이브, (b) `Contents/Frameworks`에 넣고 서명한 `libmujoco` dylib 하나, 둘 다 만들어 본다.
  - bindgen으로 심볼 몇 개만 바인딩한다.
  - Menagerie OP3 모델을 핀 버전에서 로드해 헤드리스로 스텝하고 실행 간 상태 해시를 비교한다. 이 모델은 외부 다운로드이므로 파일명·출처·크기를 밝히고 소유자 동의를 받는다.
  - App Store entitlements로 샌드박스 빌드를 패키징해 서명·실행되는지 본다. JIT나 unsigned-executable-memory entitlement가 필요 없는지, 플러그인 디렉터리 스캔(동적 라이브러리 로딩)이 꺼져 있는지 확인한다.
  - `-u` 유니버설 빌드를 유지할지 결정한다. 이 결정(질문 4)은 스파이크 전에 받아야 한다.
  - 번들되는 제3자 코드의 고지 목록을 만든다. 빌드 스크립트에 lodepng, tinyxml2, qhull, libccd가 보이며 각 라이선스는 `[미확인]`이다.
- **산출물: 본체.**
  - `scripts/build-mac.sh`에 빌드를 넣고 cargo feature `physics` 뒤에 둔다.
  - `forge-core::sim`: create, reset, set-ctrl, step(n), get-state, get-contacts, snapshot/restore, 시드 PRNG, sim clock, implicit 적분기.
  - `fc_sim_*` FFI와 `forge sim run|drop|stand|bench`.
  - 비-main 스레드에서 기존 SceneKit 리그로 솎아낸 스냅샷 전달.
  - 빌드·테스트하는 Linux CI 잡.
  - 모드 라벨 "physics preview (uncalibrated)".
- **수용 기준(실기 불필요).**
  - 자유낙하가 g·t²/2와 허용 오차 안에서 맞는다.
  - OP2 모델이 27 qpos / 26 qvel / 20 actuator를 보고한다.
  - 같은 시드와 제어 입력은 같은 빌드·플랫폼에서 `qpos`/`qvel` 해시가 바이트 단위로 같다. macOS arm64와 Linux 사이는 허용 대역으로 비교한다.
  - 액추에이터가 walk-ready를 유지할 때 몸통 기울기가 10초(sim 시간) 동안 명시한 상한 아래에 있고, 액추에이터를 끄면 무너진다. 이 시험은 placeholder 게인을 조정하면 통과하므로 빌드가 동작한다는 것만 보여 주고 충실도는 보여 주지 않는다.
  - 밀기 응답이 임펄스 크기에 단조롭다.
  - 벤치마크가 steps/s를 기록한다. 게이트는 처음 측정한 기준선 대비 상대 변화로 건다(8장).
  - 스텝 스레드가 MainActor가 아님을 테스트로 확인한다.
  - feature를 끄고도 앱이 빌드되고 테스트를 통과한다.
- **선행.** A03(clock, CI). OP2에는 A05. OP3 픽스처 작업은 병행.
- **위험.** 정적 빌드가 upstream 지원 밖이라 패치 유지 부담이 생긴다. 4.2.0부터 Intel·universal2 사전 빌드가 없고 x86_64 소스 빌드가 되는지는 `[미확인]`이다. App Store가 MuJoCo를 포함한 앱을 받아 주는지는 어느 쪽 근거도 없다 `[미확인]`(정적 링크한 libmpv 앱이 Mac App Store에 올라간 사례는 있다). 접촉 파라미터는 조정이 필요하다. 그럴듯하지만 틀린 플랜트는 거짓 확신을 주므로 라벨을 붙인다.

### A18s. 온보드 Walking/Action 호스트 빌드 스파이크 — S(시간 단위), Phase 0

- **무엇/왜.** 로봇의 주력 보행은 온보드 ROBOTIS Walking 엔진이고 페이지 재생은 온보드 Action 모듈이다(`main.cpp.audio-deployed:105, 162`). 이 둘은 지금 어떤 시뮬 로봇에도 물릴 수 없다. 이 스파이크의 결과가 계획의 적용 범위를 바꾸므로 가장 먼저 한다.
- **현재 근거.**
  - 소스는 이 기기에 있다. `/Volumes/DATA/vibe_coding/Darwin/firmware-backups/sda1-rootfs/robotis/Framework/src/motion/modules/`의 `Walking.cpp`·`Action.cpp`, `/Volumes/DATA/vibe_coding/Darwin/DARwIn-OP_ROBOTIS_v1.6.0/Framework/src/motion/modules/Walking.cpp`. 두 디렉터리는 gitignore돼 있고(`.gitignore:63, 101`) 파일 헤더는 'Author: ROBOTIS'뿐이며 라이선스 파일은 찾지 못했다.
  - `R/research/community/` 아래에도 사본 두 개가 있다(`darwinop-ens-darwin-op`, `_gpl-isolated/HROS5-Framework`). 라이선스 조건은 확인하지 않았고 한 디렉터리 이름이 GPL을 시사한다.
  - Webots는 ROBOTIS 로봇 측 라이브러리와 'managers' 래퍼를 호스트에서 컴파일한다. PR #7157이 gnu++98 빌드를 유지하고 PR #7158이 darwin-op의 robotis-op2·managers 라이브러리를 Linux에서 빌드 테스트한다. `Walking.cpp`가 그 트리에 있는지는 `[미확인]`.
- **산출물.** `Walking.cpp`와 `Action.cpp`를 순수 궤적 생성기로 호스트 컴파일해 본 결과(예/아니오와 빌드 로그), 그리고 CI에 넣을 수 있는지에 대한 라이선스 판단. 열린 질문은 소스 확보가 아니라 라이선스다.
- **수용 기준(실기 불필요).** 빌드 로그가 붙은 서면 결과.
- **선행.** 없음. 단, 다른 체크아웃의 경로를 명시적으로 지정해야 하고, CI에 무엇이든 넣기 전에 라이선스 결정이 필요하다.
- **성공하면.** A20(온보드 생성기가 버스 에뮬레이션 없이 `fc_sim`에 직접 입력)을 A12 앞에 추가한다. 온보드 보행과 온보드 Action 보간을 시뮬레이션할 수 있는 유일한 9개월 내 경로다.

### A05. 시뮬레이션급 OP2 모델 — M, Phase 0 시작, Phase 1 완료

- **현재 근거.**
  - `R/vendor/robotis-op2-common/urdf/robotis_op2.inertia.xacro`의 관성 텐서 23개가 전부 같고(ixx=iyy=1.0, izz=0.0) CoM이 링크 원점이다. 질량 합은 3.1269 kg이다.
  - 20개 관절 모두 effort 2.8, 범위 ±2.618 rad다. velocity는 18개가 5.6548668, 2개가 5.648668(오타로 보이는 변형)이다. 충돌 형상은 시각 메시다.
  - Swift URDF 파서는 `<mass>`와 inertial `<origin>`은 읽지만 관성 텐서·`<collision>`·`<gazebo>`는 읽지 않는다(`UI/ForgeCore/Model/RobotModel.swift`). CoM은 URDF 질량과 균일 밀도 메시 부피 중심의 곱으로 계산한다(`SelfCollision.swift:114-118`, `LinkShape.swift:73`).
  - 관절 한계가 `CORE/forge-core/src/joint/state.rs:122-147`과 `UI/ForgeCore/Kinematics.swift:51-65`에 손으로 중복돼 있다(현재 값은 같다).
  - 번들 URDF는 vendor 사본과 바이트 단위로 같아야 한다는 테스트가 있다(`RobotModelRigTests.swift:42`).
- **기준.** Menagerie `robotis_op3`(20 DoF, Apache-2.0, 단순화한 convex hull 충돌 메시. "약 300면"이라는 수치는 `[미확인]`). Webots R2027a의 URDF export는 질량·CoM·관성 행렬을 내보낸다.
- **산출물.**
  - `models/op2/op2.xml`(MJCF)과 관성 overlay, 출처 파일.
  - 관성 출처는 Webots R2027a URDF export를 우선한다(Webots는 Apache-2.0). SourceForge의 DARwIn-OP 동역학 파일은 라이선스 표기를 찾지 못했고, Webots 수치가 거기서 왔다는 것도 근거가 없다 `[미확인]`. 어느 쪽이든 OP1 시대 값이다. Webots 설치와 export는 외부 다운로드이므로 소유자 동의가 필요하다.
  - 몸통은 OP2용으로 다시 유도.
  - 발바닥은 box, 나머지 링크는 primitive 또는 convex 충돌 형상.
  - 관절별 한계를 한 표에 두고 Rust·Swift 표와 대조 테스트.
  - 출처 파일에 upstream 커밋과 라이선스를 기록한다. vendor된 `robotis-op2-common`은 Apache-2.0 LICENSE 파일이 있으나 `package.xml`의 license 태그는 'TODO'다. Menagerie나 ROBOTIS URDF에서 파생한 MJCF를 번들에 넣으면 ROBOTIS와 DeepMind에 대한 NOTICE가 필요하다.
  - URDF는 뷰어용으로 그대로 둔다.
- **수용 기준(실기 불필요).**
  - 모든 body가 질량 > 0이고 관성 텐서가 양의 정부호이며 삼각 부등식을 만족한다.
  - 총 질량이 기준의 1% 이내다. 로봇을 재기 전까지 기준은 xacro 합이며, 이것은 질량을 복사해 온 원본과의 비교일 뿐 독립 검증이 아니다.
  - URDF와 MJCF가 관절 이름과 축에서 일치한다(재계량 전까지는 질량도). 한계는 일치시킬 수 없다. URDF는 공통 ±2.618 rad 하나뿐이고 vendor 사본에 바이트 단위로 묶여 있기 때문이다.
  - 무작위 자세 N개에서 Swift `RobotModel`과 MuJoCo의 FK가 1 mm 이내로 일치한다(A06 필요).
  - 엔진 경고 0건으로 로드되고 기준 자세에서 자기 접촉이 없다.
  - walk-ready에서 CoM 투영이 발 hull 안에 있다.
- **수용 기준 [실기, 정지 상태].** 로봇 계량. 총 질량만 확인한다. 모델 충실도를 3으로 올리려면 CoM 측정(저울 두 개 또는 knife-edge)이 선택이 아니라 필수다.
- **선행.** 없음. FK 대조는 A06.
- **위험.** OP1은 2.9 kg으로 실려 있고(2.8 kg으로 적는 출처도 있다) OP2도 2.9 kg으로 적는 출처가 있다. xacro 합 3.13 kg과의 차이는 공개 수치가 아니라 xacro에 근거하므로 계량이 중요하다. Webots proto의 모터 값은 읽지 않았다. 나쁜 관성은 물리를 기구학보다 못하게 만든다.

### A07. 1단계 MX-28 액추에이터 모델과 정적 처짐 식별 — M, Phase 1, [실기]

- **현재 근거.**
  - `MockBus`는 present position을 마지막 goal로 돌려준다(`MockBus.swift:225-242`).
  - I 게인, D 게인, torque limit은 레지스터 상수로만 있고 쓰기 함수가 없다(`CORE/forge-core/src/controller/mod.rs:77-87`).
  - 프로젝트 자체 메모가 P=32, 20 ms 스텝에서의 진동을 걱정한다(`WalkDenseStreaming.swift:30-45`).
  - IMU 스케일 상수가 "provisional"이고 pitch 부호가 미해결이다(`controller/cm.rs`). 캡처한 IMU zero는 기록만 되고 적용되지 않는다(`ImuZeroCalibration.swift:20-21`).
  - Direct-bus 관절 폴링 주기는 USB 200 ms, 네트워크 500 ms다(`ConnectionStore.swift:570-574`). 더 중요한 것은 기본 cadence가 `.light`여서 관절 4개(headPan, headTilt, rShoulderPitch, rKnee)만 읽는다는 점이다(`:748, :1033, :3192-3193`). 전 관절 읽기(`.full`)는 자동 복구 안에서만 켜진다. 기존 실기 세션 3개도 관절 4개뿐이다.
- **기준.** Rhoban BAM, Yu et al. 2019, RoboCup 가상 리그 모델 명세 v1.03의 MX-28 예제(12 V 데이터시트의 maxTorque/maxVelocity, 토크-속도 곡선에서 구한 damping), MX-28 데이터시트.
- **산출물.**
  - 관절별 액추에이터 명세(버전·출처 포함). 전압 제한 DC 모터로 모델링한다: 구동이 포화하고, 토크가 stall에서 무부하까지 속도에 따라 선형으로 떨어지며, 버스 전압에 비례한다. MuJoCo `dcmotor` 액추에이터는 3.7.0부터 있으므로 핀이 그 이상이면 쓸 수 있다.
  - 2.5 N·m는 가용 토크가 아니라 clamp다(ROBOTIS는 stall 토크를 과도 상태의 피크라고 적는다). 과부하 셧다운은 이벤트로 다룬다.
  - 오차→구동 스케일, 로터 관성, damping, frictionloss, 명령 지연은 "미식별 placeholder"로 명시해 출하한다. `Kp = P/8` 관계는 공식 페이지에서 확인하지 못했다 `[미확인]`.
  - 제어 경로 모드 두 개: Mac 스트리밍 50 Hz(링크 지연 포함)와 온보드 8 ms 루프.
  - **정적 처짐 실험을 식별로 재정의한다.** 처짐은 중력 토크를 바로 그 미지 게인으로 나눈 값이므로 sim 대 실기 처짐 비교는 placeholder를 재는 것이 된다. 그래서 자세 N개로 관절군별 오차→구동 게인을 맞추고, 다른 자세 M개를 예측해 오차를 엔코더 카운트로 보고한다. 양자화 한계(0.0879°/count)를 옆에 적는다. P=32에서 처짐은 몇 카운트 수준일 것으로 추정된다.
  - 지지 조건을 명시한다. 크래들에 매달린 상태와 서 있는 상태는 관절 하중이 다르므로 sim도 같은 조건을 모델링한다. 중력 토크가 팔 링크 질량만으로 정해지는, 크래들에서 팔을 뻗은 자세를 우선한다. 자세별 유지 시간과 온도 상한을 둔다.
  - IMU: 크래들에서 정지·정적 기울기 캡처로 가속도계 스케일과 장착 부호를 정한다. 자이로는 로봇을 손으로 각 축에 대해 알려진 각도만큼 돌리고 적분한 각속도와 비교해 provisional 상수(2000/512 dps)와 부호를 대체한다.
- **수용 기준(실기 불필요).**
  - 시뮬 단일 서보 진자가 설정한 stall 토크와 무부하 속도를 5% 이내로 재현한다(제안).
  - 순수 P 루프의 중력 처짐이 해석값과 일치한다.
  - 강성이 P 게인에 단조롭다.
  - 파라미터 스키마와 로더 테스트가 통과한다.
- **수용 기준 [실기, 유지 자세만].**
  - 맞춤 자세와 held-out 자세의 관절별 예측 오차표를 공개한다. 통과 임계값은 두지 않는다.
  - 10° 정적 기울기가 측정 상수로 `ImuFilter`를 거쳐 약 10°로 읽힌다.
  - 자이로 적분 각이 손으로 돌린 각과 일치하는 정도를 보고한다.
- **선행.** A06. 세션에는 A04. 그리고 전 관절 읽기: `.full` cadence 전환 또는 A09의 BULK_READ. 기존 텔레메트리와 기존 로그로는 관절별 표를 만들 수 없다.
- **위험.** 데이터시트 수치(193:1, 12 V/1.4 A에서 2.5 N·m, 12 V에서 55 rpm, P 기본값 32)는 검색 요약으로 확인했으므로 원문을 다시 읽는다. ROBOTIS e-manual은 ROBOTIS Docs로 이전한다는 공지가 있어 페이지를 보관해 둔다. `present_load`는 토크 측정값이 아니다. 오래된 서보는 마모와 온도로 편차가 있다. 유지 자세만 하고 기존 부하 watchdog을 쓰며 로봇에 새 게인을 쓰지 않는다.

### A19. 관절 영점 오프셋 반영 — S, Phase 1

- **무엇/왜.** 로봇마다 서보 영점이 조금씩 어긋나 있다. 이를 반영하지 않으면 A15의 몸통 기울기·CoM·발 위치 비교에 관절별 편향이 그대로 들어간다.
- **현재 근거.** `offset.ini`, `jointOffset`, `zeroOffset`, `servoOffset`을 app/ui Sources, forge-core/src, firmware-patches/walklab-brokerage에서 찾았으나 무관한 synth 파일만 나왔다. 초안에는 IMU zero와 장착 부호만 있고 관절 항목이 없었다.
- **기준.** 로봇별 캘리브레이션(예: 영점 보정)은 조사에서 기본 요건으로 꼽혔다.
- **산출물.** 로봇의 서보 오프셋 표(온보드 프레임워크 설정)를 로봇 프로필로 읽어 들이고, sim 대 실기 비교에 적용하고, 각 로그에 함께 기록한다.
- **수용 기준(실기 불필요).** 픽스처 오프셋 표가 프로필로 왕복하고, 비교 코드가 오프셋을 적용했는지 테스트로 확인한다.
- **수용 기준 [실기].** 로봇에서 오프셋 표를 읽어 온다(읽기 전용. 로봇 접속은 소유자 확인 뒤).
- **선행.** 없음.
- **위험.** 오프셋 표의 위치와 형식을 아직 읽지 않았다.

### A09. 소스 타임스탬프, direct-bus BULK_READ, MCAP — M, Phase 1에서 Phase 2로

- **현재 근거.**
  - FFI 센서 구조체에 타임스탬프가 없다(`CORE/forge-ffi/src/lib.rs:488-498, 676-694`). Swift가 도착 시각에 `Date()`를 찍는다.
  - 관절은 순차로 읽는다(`ConnectionStore.swift:3478-3488`). BULK_READ는 인코딩돼 있지만 호출자가 없다(`dynamixel/sync.rs:53`, `control/mod.rs:174`).
  - 세션은 Mac wall clock 기준 10 Hz로 기록된다(`WalkLabSession+Logging.swift:60`).
  - 기록기 4개가 레이아웃 4종을 쓴다는 초안의 수치는 검증하지 않았다 `[미확인]`. 시계 오프셋 추정은 없다.
  - 워크스페이스 Rust 버전은 1.78이다.
- **기준.** MCAP은 ROS 2 Iron부터 기본 bag 형식이다. Isaac ROS 3.0의 기본 로깅 형식이라는 것은 MCAP을 만든 Foxglove의 블로그 서술이다.
- **산출물(이 순서로).**
  1. `FfiImuRaw`와 `FfiJointState`에 단조 소스 타임스탬프.
  2. `JointController`에 BULK_READ. 어떤 주기도 약속하기 전에 달성 주기를 먼저 잰다. 실기에 가기 전에 `LoopbackBus`에 미리 만든 BULK_READ 상태 프레임(짧은 응답과 빠진 응답 포함)을 넣어 프로토콜 수준에서 테스트한다.
  3. Rust MCAP writer. sim과 실기가 한 스키마를 쓴다(command, joint state, IMU raw, FSR, gait state, event, 소스·수신 타임스탬프). ROS 2 / Foxglove JointState 관례를 따르고 도착 주기대로 기록한다.
  4. TEL `ts_ms`와 V2 `t_tx` 필드로 로봇–Mac 시계 오프셋 추정.
  5. JSONL→MCAP 변환기. 변환기가 검증될 때까지 JSONL 쓰기를 유지한다.
- **수용 기준(실기 불필요).** MCAP 쓰기/읽기 왕복. 타임스탬프 단조성 테스트. 기존 실기 세션 3개가 손실 없이 변환된다. 외부 뷰어에서 한 번 수동으로 연다. "20개 관절을 프레임당 타임스탬프 하나로 50 Hz 이상 기록"(제안) 시험은 A10이 생긴 뒤에 한다.
- **수용 기준 [실기, 크래들].** 달성한 BULK_READ 주기를 잰다. IMU 폴링과 E-stop 지연이 A04 기준선보다 나빠지지 않는다. 정지 기록에서 오프셋 추정값과 지터를 낸다.
- **선행.** A01, A04.
- **위험.** `mcap` 크레이트(0.26.0, MIT)는 Rust 1.81이 필요하다. 1 Mbps 버스에서 20관절 bulk read의 예산은 미측정이다. 스키마는 바뀔 것이므로 버전을 붙인다. Direct-bus BULK_READ는 Mac이 구동하는 모드에서만 데이터를 준다. 직렬선이 공유되고 보행 모드와 관절 편집 모드가 배타적이기 때문이다. 버스 트래픽이 늘어나므로 A04가 먼저다.

### A16a. 기하 검증기 — M 이하(분할 후 재산정), Phase 1

- **무엇/왜.** 물리 롤아웃 없이 모델 기구학만으로 할 수 있는 게이트 개선을 5–7개월까지 미룰 이유가 없다. LLM이 합성한 페이지가 지금 각도 규칙 4개만 거쳐 로봇에 간다.
- **현재 근거.** 정적 안정성 검증기는 hip-pitch 프록시다(A02 근거 참조). Swift OBB 자기충돌은 표시 전용이다(`R/PROGRESS.md:314`). `ZMPMonitor`는 `h·sin(tilt)` 기울기 투영이고 CoM 높이로 0.30 m를 쓰는데 `HUDMetrics.swift:26`은 220 mm를 쓴다. `forge synth simulate`는 관절 5개의 텍스트를 출력한다(`CORE/forge-cli/src/synth.rs:944-1006`).
- **기준.** 하드웨어 전 시뮬레이션. 접촉 렌치에서 구한 CoP/ZMP.
- **산출물.** A02 게이트가 부르는 Rust 검증기: 키프레임에서 충돌 primitive 자기충돌, 바닥 관통, 지지 다각형 위의 준정적 CoM. `ZMPMonitor`와 `HUDMetrics`가 쓰는 모델 유도 CoM 출처 하나. 출하되는 모든 빌드가 반드시 포함해야 하는 검증기 목록(MuJoCo 없는 App Store 빌드가 각도 규칙 4개로 조용히 후퇴하지 않게 한다).
- **수용 기준(실기 불필요).** CoM이 지지 밖인 픽스처가 걸린다. 공식 16개 페이지에서 충돌 FAIL이 없다. 실행 간 판정이 같다. 0.30 m와 220 mm 상수가 사라졌음을 grep 수준 테스트로 확인한다. 리포트가 어느 검증기가 돌았는지 밝힌다.
- **선행.** A02, A05, A06. 액추에이터 모델은 필요 없다.
- **위험.** 거짓 거부가 나올 수 있으므로 모든 소견에 해당 프레임과 수치를 보인다. 모두 권고다.

### A15a. 최초 갭 수치 — M 이하(분할 후 재산정), Phase 1 끝

- **무엇/왜.** 첫 sim 대 실기 수치로 가는 길에 Dynamixel 수준 에뮬레이터(A10)와 벤치 식별(A11)을 끼울 필요가 없다. 기록된 goal position을 `fc_sim_*`에 직접 재생하면 된다.
- **현재 근거.** 텔레메트리는 기록만 되고 재생이 없다. 기존 테스트는 로직을 검증할 뿐 보행을 검증하지 않는다.
- **기준.** 추종 오차 갭, 성공 일치율, sim-실기 상관계수(arXiv 2510.20808). 표준 지표는 없다.
- **산출물.** `forge sim replay <log>`: 관절별 추종 RMSE와 IMU 대비 몸통 roll·pitch 오차를 1단계 액추에이터 모델로 보고한다. 지표와 임계값을 적은 ADR. 표본 수를 적은 첫 스코어카드.
- **수용 기준(실기 불필요).** sim이 만든 로그를 재생하면 같은 플랫폼에서 정확히 재현된다.
- **수용 기준 [실기].** 로봇이 이미 수행하는 동작의 감독하 기준 기록(전 관절)과 첫 공개 스코어카드. 추종 RMSE와 기울기 여유만 쓰므로 실제 낙상은 필요 없다.
- **선행.** A06, A07, 전 관절 로그(A09 1–2단계), A19.
- **위험.** 임계값은 이 프로젝트의 선택이다. 로봇 1대에서 몇 번의 실행으로는 일치율 90%와 70%를 구분할 수 없다.

### A08. 뷰포트 측정 기준선, 시뮬 디버그 시각화, 수정 3건 — M, Phase 1

- **현재 근거.**
  - `UI/DarwinForgeUI/Visualization/**`에 signpost나 타이밍 코드가 없다. GPU 프레임 시간, draw call, idle CPU는 미측정으로 문서화돼 있다(`R/docs/design/3d-viewport-enhancement.md:427-442`. 같은 표에 헤드리스 스냅샷 렌더 시간은 기록돼 있다).
  - 메시 로드가 동기이고 캐시가 없다(`RobotSceneCoordinator.swift:142`, `MeshRig.swift:506-511`). STL 21개, 삼각형 101,004개, 리그당 비인덱스 정점 303,012개, 5,051,964바이트.
  - `updateNSView`가 diff 없이 모든 apply를 부른다(`RobotScene3D.swift:114-123`). `applyOverlays`는 변경 가드가 있지만 `applyPose`(`:204`)와 `applyHighlightPublic`(`:211`)에서 오버레이 갱신이 두 번 일어난다.
  - 30 fps 상한이 있고(`RobotScene3D.swift:90`) WalkLab 자세는 보간 없이 10 Hz로 온다.
  - `Robot3DViewport`는 공용 뷰포트로 문서화돼 있으나 쓰는 화면이 없다.
  - `RobotSnapshotTests`는 파일 존재만 확인하고 헤드리스 테스트는 STL 로봇이 아니라 fallback 리그를 렌더한다.
- **기준.** 인용할 벤치마크는 없다. Foxglove의 URDF 표시에는 Visual/Collision 표시 모드가 있다(v1.62.0에서 충돌 표시 추가). Apple은 SceneKit을 soft-deprecated(중요 버그 수정만 하는 유지보수 모드, 강제 폐기 일정 없음)로 밝혔다.
- **산출물.**
  - 메시 로드, `updateNSView`, `applyPose`, `refreshOverlays`에 signpost. 실제 `.app` 실행에서 얻은 기준선 리포트 커밋. 상대 임계값의 XCTest 성능 테스트.
  - A05/A06을 조정하려면 필요한 시뮬 디버그 시각화: 시각/충돌 형상 전환, 접촉점과 힘 화살표, sim 상태에서 그린 CoM/CoP, 실제 STL 리그의 골든 이미지 테스트.
  - 수정 3건(9개월 컷 밖): 공유 geometry 캐시와 비동기 로드, dirty-check 씬 동기화와 단일 오버레이 갱신, 보간이 있는 상태 버퍼.
  - sim 스냅샷에 필요한 만큼만의 얇은 렌더러 프로토콜.
- **수용 기준(실기 불필요).** 프레임 시간·draw call·뷰포트 열기 정지·idle CPU가 든 기준선 리포트가 있다. 일부러 넣은 2배 감속이 성능 테스트를 실패시킨다. 수정 3건을 할 경우: 두 번째 뷰포트 열기에서 STL 파싱 0회, 자세 변경당 오버레이 갱신 정확히 1회, 무관한 `@Published` 변경에 씬 쓰기 0회, 10 Hz 소스에서 보간 버퍼가 초당 60개 이상의 서로 다른 자세를 낸다(버퍼 카운터로 재며 렌더된 프레임 수가 아니다).
- **선행.** A03.
- **위험.** 코드 주석은 60 Hz가 main actor를 포화시켜 상한을 뒀다고 한다. 갱신 작업을 옮기기 전에 상한을 풀면 퇴행한다. 상한의 원인이 GPU가 아니라 main thread라는 것은 추정이다. 10 Hz 텔레메트리를 보간하면 표시가 적어도 한 샘플 주기만큼 늦어지므로 실기 뷰에는 "지연/보간" 표시가 필요하고, 보간한 자세를 측정 상태처럼 보여서는 안 된다.

### A14. 온보드 관절 텔레메트리 — M, Phase 2(3–5개월), [실기]

- **무엇/왜.** 온보드 보행 모드의 관절 데이터를 얻는 유일한 길이고, 벤치 서보가 없을 때의 유일한 식별 데이터다.
- **현재 근거.**
  - TEL과 TEL2에 관절 상태가 없다(`R/firmware-patches/walklab-brokerage/WalkLabTransport.cpp:395-448`). Mac은 온보드 스냅샷을 `joints: [:]`로 만든다(`ConnectionStore.swift:2302`).
  - 디스크의 프레임워크 소스 `/Volumes/DATA/vibe_coding/Darwin/firmware-backups/sda1-rootfs/robotis/Framework/src/CM730.cpp:390-416`에서 `MakeBulkReadPacket`의 관절별 `P_PRESENT_POSITION` 루프가 주석 처리돼 있다. CM 보드(30바이트)와 FSR ID만 읽는다. 관절마다 6바이트를 읽는 변형 `MakeBulkReadPacketWb`(703행)가 있으나 호출하는 곳이 없다. 즉 8 ms bulk-read 버퍼에 관절 위치가 들어 있다는 가정은 이 소스와 맞지 않는다. 이 rootfs 백업이 OP2 기체의 것인지는 확인하지 않았다 `[미확인]`.
  - 추정: 약 12바이트 상태 패킷 20개는 1 Mbps에서 return delay 전에 8 ms 주기의 약 2.4 ms다.
  - 온보드 코드는 C++03이고 `R/firmware-patches/walklab-brokerage/`가 정본이다.
- **기준.** 동기화된 명령 대 실제 관절 궤적은 액추에이터 식별의 원자료다(BAM, Yu et al.).
- **산출물.** 버퍼 확인은 7개월이 아니라 지금 책상에서 한다. 프레임워크 수준 변경(bulk-read 패킷 교체 또는 확장)으로 범위를 다시 잡고, 솎아 내거나 round-robin으로 관절을 읽는다. 관절별 goal과 present position을 담는 TEL3 UDP 레코드 또는 요청 시 ring-buffer 덤프. 호스트 테스트와 A09 스키마로의 Mac 수집.
- **수용 기준(실기 불필요).** `make -C <fw>/tests`가 C++03에서 통과하고 프레임 형식과 파싱을 덮는다. 픽스처 줄이 올바르게 수집된다.
- **수용 기준 [실기].** 유선 경로에서 달성 주기와 손실을 잰다. `loop_ms`는 "변화 없음"이 아니라 측정한 p99 상한으로 판정한다. 8 ms 루프의 버스 부하를 바꾸므로 단독 세션으로 하고 A04 규약을 따른다. 재기동은 물리적 움직임을 일으키므로 소유자의 명시적 승인과 크래들이 필요하다.
- **선행.** A04, A09.
- **위험.** 추가 읽기가 버스 시간을 쓴다. 정본 펌웨어 트리만 편집하고 stale 사본은 건드리지 않는다. TEL 파일이 쓸 때마다 덮어써진다는 초안의 주장은 검증하지 않았다 `[미확인]`.

### A11. MX-28 벤치 식별과 버전 있는 `actuator_model` — M, Phase 2, [벤치]

- **현재 근거.** 식별 코드도 데이터도 없다. `velocity_calibration.json`은 공식 모션 파일의 통계이지 서보 측정이 아니다(이 파일은 14–15행에 `/* */` 주석이 있어 엄격한 JSON이 아니다). `torque_ramp.rs`의 게인은 스스로 미검증이라고 적는다. `harness/op2/BOM.md`의 예비품은 mSATA SSD 하나뿐이고 예비 MX-28이나 지그가 없다.
- **기준.** BAM의 진자 지그 방법(토크 센서 불필요, Apache-2.0, MuJoCo 연동 있음, MX-28 파라미터는 없음). Yu et al. 2019.
- **산출물.**
  - 예비 MX-28 구매와 지그 제작을 1주차 소유자 결정으로 올린다.
  - 단일 서보 진자 지그 절차와 한 ID에 대한 고속 로깅 CLI.
  - 지연, 오차→구동 게인, armature, 점성·쿨롱 마찰, 전압 대비 토크·속도 한계를 맞추는 오프라인 도구. 개발자 측 Python 스크립트를 허용한다(앱 안에는 Python을 넣지 않는다). Stribeck, backlash, 전압 강하 항은 잔차가 요구할 때만 넣는다.
  - 잔차, held-out 점수, 범위로 표현한 파라미터를 담은 `actuator_model vN`.
  - I/D 게인과 torque limit 쓰기는 벤치 도구에만 두고 앱의 로봇 경로에는 두지 않는다.
  - **플랜 B(벤치 서보가 없을 때).** 로봇이 이미 수행하는 동작의 관절 궤적(A14 또는 BULK_READ 로그)으로 수동 식별한다. Yu et al.이 OP2에서 쓴 방식이고 "조립된 로봇에 가진하지 않는다"는 규칙을 깨지 않는다.
- **수용 기준(실기 불필요).** 맞춤 도구가 A06이 만든 합성 로그에서 알려진 파라미터를 명시한 허용 오차 안에서 복원한다(CI).
- **수용 기준 [벤치].** held-out 궤적에서 위치 RMSE를 보고하고 1단계 모델보다 낫다. 첫 목표 제안은 진자 세트에서 2° 미만이며 첫 데이터 뒤에 고친다.
- **선행.** A06, A07, A09.
- **위험.** 서보 한 개의 결과다. 로봇에 달린 마모된 20개와 다르고 backlash는 제외돼 있으므로 "한 개체에서 식별"이라고 적는다. 크래들에 건 팔다리를 포함해 조립된 로봇에는 가진하지 않는다.

### A10. 가상 로봇 `SimBus` — L(또는 3분할), Phase 2, A15a 뒤

- **현재 근거.**
  - `LoopbackBus`는 바이트 FIFO이고(`CORE/forge-core/src/serial/loopback.rs`) FFI의 `Loopback` variant는 죽은 코드다(`lib.rs:235`).
  - `RobotPort.swift:9-11`에 DXL·Replay 어댑터가 예정으로만 적혀 있다. 구현은 `MockRobotAdapter`뿐이고 운영 코드는 `robotPort: nil`로 호출한다.
  - 가짜 신호원은 WalkLab 정현파 IMU, 선형 온도 램프, `SyntheticImuGenerator.swift` 세 개다.
  - 버스가 없는 모드에서 밸런스 보정기는 표시되는 자세에만 적용된다(`WalkLabSession+Tick.swift:153-155`). 로봇 경로에서는 명령 자세에 들어간다(`WalkLabSession+StartCycle.swift:475-479`).
  - 결함 주입은 테스트 mock의 1회성 플래그뿐이다.
- **기준.** 제어기 하나에 백엔드 둘(Unitree 배포 바이너리).
- **산출물(3분할 권고).**
  1. 프로토콜·컨트롤 테이블 에뮬레이터: Rust `SimBus: SerialPort`. Protocol 1.0의 PING / READ / WRITE / SYNC_WRITE / BULK_READ를 CM 보드와 ID 1–20의 컨트롤 테이블 이미지에 대해 처리한다. goal, P 게인, torque-enable 쓰기가 A07 액추에이터를 구동한다. `fc_bus_open_sim`, A04 인터록.
  2. 센서 합성: present position·speed·voltage는 sim에서 채운다. `present_temperature`와 `present_load`는 상수 또는 "대리값"으로 선언한다(열 모델은 범위 밖이고 `present_load`는 토크가 아니다). IMU 레지스터 38..49는 시드 노이즈·바이어스·장착 변환을 넣은 raw 10비트로 낸다. FSR 보드(111/112) 에뮬레이션은 질문 3의 답이 나올 때까지 1차 범위에서 뺀다. 저장된 실기 세션 3개에는 FSR이 없다.
  3. lockstep/실시간 모드와 시드 결함 스케줄(drop, delay, dead ID).
  - 3상태 배지: "dry run", "physics sim (uncalibrated)", "physics sim (calibrated vN)". 버스 없는 모드의 스크립트 IMU와 온도 램프는 제거하거나 "기구학 미리보기"로 라벨한다.
- **수용 기준(실기 불필요).** `forge scan`이 기대한 ID를 찾는다. 수정하지 않은 `ConnectionStore` 텔레메트리 루프가 채워진다. goal 쓰기가 즉시가 아니라 지연을 두고 수렴한다. torque-off에서 팔다리가 떨어진다. 서 있는 로봇이 실제 디코드 경로로 약 1 g를 읽는다. 10° 기울기가 `ImuFilter`를 거쳐 약 10°로 읽힌다. 고정 시드 A/B에서 밸런스 보정기를 켜면 시뮬 몸통 기울기가 측정 가능하게 달라진다(지금의 버스 없는 모드에서는 통과할 수 없는 시험이다). L3 기울기 게이트(`imuTrustedForEmergency`이고 50° 이상이 3샘플 연속)가 시뮬 낙상에서 걸린다. 결함 실행이 시드로 재현된다. BULK_READ가 20개 관절을 50 Hz 이상으로 기록한다(제안).
- **선행.** A03, A06, A07. 일정상 A15a 뒤.
- **위험.** 앱의 wall-clock 루프와 sim clock의 충돌. 드물게 쓰는 레지스터의 충실도. 에뮬레이터의 빈틈이 실제 프로토콜 버그를 가릴 수 있으므로 실제 버스 테스트를 유지한다. 인터록.

### A15b. 골든 스위트, 재생 어댑터, stock MuJoCo export — M, Phase 2

- **산출물.** 결과 대역을 `actuator_model`과 함께 버전 관리하는 골든 라이브러리(공식 페이지, 프로젝트 모션, 보행 프리셋). 모델 버전별 스코어카드(A11 뒤 재채점). 명령·측정·시뮬 자세의 ghost 오버레이. stock MuJoCo에서 열리는 export 패키지(MJCF, 액추에이터 파라미터, 궤적). `RobotPort` 뒤의 `ReplayAdapter`와, 그 전제인 `RobotPort`의 운영 코드 채택(지금은 채택돼 있지 않아 어댑터만 만들면 앱이 구동되지 않는다). 선택 사항으로 Webots OP2 모델과 판정을 비교하는 개발자 스크립트.
- **첫 스코어카드에서 빼는 것.** 낙상 일치율(낙상 기록 277건은 실기/시뮬 구분이 없고, 온보드 모드는 초기 상태와 명령 스트림이 없어 재현할 수 없다). FSR 대비 CoP 오차(질문 3 전까지).
- **수용 기준(실기 불필요).** 기록된 세션의 재생이 기록된 안전 파이프라인 결정을 재현한다. 스위트가 Linux CI에서 10분 안에 돈다(제안). 바닥 마찰을 절반으로 줄이면 골든 테스트가 하나 이상 실패한다. export가 stock MuJoCo에서 로드된다.
- **수용 기준 [실기].** 감독하 기준 기록의 추가분.
- **선행.** A15a, A09, A11. 온보드 보행 모드에는 A14.
- **위험.** A15a와 같다. Webots OP2 모터 파라미터는 읽지 않았다.

### A13. 저작 모션의 단일 샘플러와 문서 신뢰성 — M, Phase 2

- **현재 근거.**
  - 재생기 3개가 보간 동작 3종을 가진다: 로봇의 Action, Rust의 키프레임 송신 후 sleep(`motion/player.rs:79-88`), Swift의 60 Hz cubic(`MotionPlayer.swift:97, 187-244`).
  - `motion/timeline.rs`의 easing은 모듈 밖 호출자가 없다.
  - Swift 미리보기는 INVALID 슬롯을 중앙으로 스냅한다(`MotionPlayer.swift:200`의 `toPose()`). hold를 올바르게 처리하는 `MotionStep.toPose(previous:)`와 체인 헬퍼가 이미 있고(`MotionDoc.swift:178, 242-248`) 재생기가 부르지 않을 뿐이다.
  - undo는 메모리 스냅샷 50개다(`MotionDocumentStore.swift:49-57`). 자동 저장이 없다. `.mtn` import는 undo 스냅샷 없이 문서를 교체한다(`MotionImportActions.swift:169-170`). 앱은 JSON을 저장하지만(`MotionStudioView.swift:494-508`) 파일로는 `.mtn`만 연다(`:559-573`. Synth 화면에서 JSON 페이지가 들어오는 경로는 있다).
  - provenance digest는 SipHash placeholder다(`synth/provenance.rs`).
- **기준.** 제어기 하나에 백엔드 둘. R+ Motion 2.0은 Motion Page를 타임라인 하나를 가진 'Motion Unit'으로 바꿨다(7스텝 제한이 없다는 것과 OP2 지원 여부는 `[미확인]`).
- **산출물.** 미리보기·A02 executor·시뮬레이터가 함께 쓰는 Rust `sample(t)` 하나(INVALID와 TORQUE_OFF hold 포함). 스키마 버전과 마이그레이션 테스트(A16b보다 먼저 한다). 호스트 보간 스트리밍은 문서별 opt-in이고 기존 동작이 기본값이다. 자동 저장과 크래시 복구, JSON 열기, undo 가능한 import. SHA-256 digest와, UI에 보이고 송신 시 기록되는 revision id. 관절 채널별 Clip 타입은 9개월 컷 밖이다.
- **수용 기준(실기 불필요).** FFI와 CLI 샘플이 1e-9로 일치한다. 같은 샘플 시각에 미리보기 자세·sim 제어·버스 payload가 같다는 property 테스트. 저장 후 다시 열기가 모든 픽스처에서 같다. 강제 종료 뒤 재실행이 마지막 자동 저장으로 복원한다. import 후 undo가 이전 문서를 되돌린다. 옛 스키마 문서가 로드된다. digest가 독립 SHA-256과 같다.
- **수용 기준 [실기].** 같은 페이지의 호스트 스트리밍 재생과 온보드 Action 재생을 크래들에서 비교한다. A09와 A14의 관절 로깅이 필요하므로 그 뒤에 한다.
- **선행.** A02. 시뮬레이터 소비자에는 A06.
- **위험.** 보간을 바꾸면 로봇의 동작이 바뀌므로 opt-in과 크래들 확인을 둔다. 자동 저장 위치는 컨테이너나 사용자가 고른 파일이어야 한다.

### A16b. 물리 롤아웃 판정 — M, Phase 2, A15 뒤

- **산출물.** 롤아웃 판정: 낙상 여부, 최소 CoP 여유, 한계 대비 최대 관절 토크, 추종 오차, 포화, 자기 접촉을 시드 섭동 몇 개 아래에서 본다. 개별로는 안전한 두 키프레임 사이를 팔이 몸통을 지나가는 경우를 잡는 swept 자기충돌(중간 경로가 정의돼야 하므로 A13 샘플러가 먼저다). 구간별 접촉 annotation(`MotionPage`에 접촉 필드가 없으므로 문서 스키마 변경이다). Rust 재생기의 의미(스텝 목표를 보내고 서보가 움직임)를 먼저 시뮬한다. predictor 점수를 trial과 함께 저장하고 보정 리포트를 낸다(지금은 저장하지 않는다). 온보드 `Action::Start`로 실행되는 페이지의 판정은 그 재생이 모델링되기 전까지 잠정이라는 UI 문구.
- **수용 기준(실기 불필요).** 토크가 포화하는 깊은 스쿼트, 두 키프레임 사이의 팔–몸통 통과 픽스처가 걸린다. 페이지당 실행 시간이 기록된 상한 아래다. walk-ready와 sit이 모델 경로에서 넘어지지 않는다.
- **수용 기준 [실기].** 소유자 감독하의 소규모 판정 세트 확인. 차단으로의 승격은 AD9를 따른다.
- **선행.** A02, A05, A06, A07, A13(스키마·샘플러), A15.
- **위험.** A15 전의 거짓 확신. `physics` feature가 꺼지면 게이트가 A16a와 각도 규칙으로 돌아가므로 리포트가 어느 검증기가 돌았는지 밝혀야 한다.

### A12. Rust 코어의 단일 보행 생성기 — M, Phase 2, 9개월 컷 밖

- **현재 근거.** 보행 생성기가 셋이다. `CORE/forge-core/src/walk/engine.rs`는 sin파 MVP이고 발 궤적·phase·ZMP box·합성 IMU에 쓰인다. `WalkMotionLibrary.swift`는 3D 자세와 로봇에 쓰인다. `Expert/WalkDiagnostics/WalkDiagnosticsView.swift:1208-1239`에 세 번째가 있고 100 ms마다 관절 12개를 개별 `setPosition`으로 보낸다. ADR-010은 보행 엔진을 Rust에 둔다.
- **산출물.** Swift 구현에서 먼저 골든 벡터를 뜬다. 궤적과 다리 IK 수학을 `forge-core::walk`로 옮긴다. 동등성 확인 뒤 sin 엔진과 diagnostics 중복을 지운다. Swift 경로는 한 릴리스 동안 플래그 뒤에 둔다. `forge sim walk`.
- **수용 기준(실기 불필요).** 모든 프리셋 10주기에서 전후가 같다. `MockBus`는 바이트가 아니라 구조화된 호출을 기록하므로 (관절, raw) 시퀀스를 비교하거나 Rust `LoopbackBus`로 바이트를 잡는다. 1 raw count 이하 편차는 프리셋별로 나열해 소유자가 승인한다. 골든 벡터는 macOS에서 뜨고 Linux CI에서 재생되므로(libm이 다르다) 어느 플랫폼이 기준인지 테스트에 적는다. 30초 헤드리스 보행이 Linux CI에서 돈다.
- **수용 기준 [실기].** 바닥 보행 전에 크래들에서 관절 수준 A/B, 소유자 확인.
- **선행.** A06, A10.
- **위험.** 실기에서 걷는 유일한 보행의 퇴행. 언어 간 수치 표류. 온보드 ROBOTIS Walking 엔진은 이 과제가 다루지 않는 별개 구현이다.

### A17. 접촉 식별과 시드 강건성 스윕 — M, Phase 2 후반, 9개월 컷 밖

- **현재 근거.** 외란 주입이 없다. 스크립트 IMU는 보정기 강도·밸런스 게인·발 높이를 무시한다(진폭은 명령 x에, 주파수는 주기에 따라 변한다). 그래서 sim trial 결과가 튜닝하는 보정 파라미터에 의존하지 않는다. "coordinate descent"는 trial 개수의 나머지로 축과 부호를 고른다(`WalkTrialRecommender.swift:151-158`). vendor된 Gazebo xacro의 마찰 0.5는 쓰이지 않는다.
- **기준.** 도메인 랜덤화와 밀기는 기본 강건성 실무다(Figure, DeepMind OP3, Agility).
- **산출물.** 마찰을 재는 발–바닥 미끄럼/기울임 시험(발바닥 compliance는 맞춤 파라미터). `forge sim sweep`: 모델 하나를 공유하는 시드 멀티스레드 롤아웃, 마찰·링크 질량·액추에이터 파라미터(범위는 A11의 산포)·지연·버스 전압·밀기의 랜덤화. 송신 전에 보이는 생존·추종 점수. sim trial 생성기를 이 위에 다시 만든다. 실기 trial 최적화기는 만들지 않는다.
- **수용 기준(실기 불필요).** 같은 시드 세트가 같은 생존표를 낸다. 분당 롤아웃 수를 기록한다. 보정기 강도·밸런스 게인·발 높이가 시뮬 결과를 바꾼다.
- **수용 기준 [실기].** 마찰 측정. 예측 안정성과 실제 안정성의 비교는 소유자의 trial 예산 안에서 기울기 여유로만 한다.
- **선행.** A11, A15.
- **위험.** Mac CPU에서는 수천이 아니라 수백 롤아웃이다. 근거 없는 범위는 점수를 장식으로 만든다. 실기 trial이 늘면 낙상과 발열이 는다.

### A18. 펌웨어 인더루프 전체 / A20. 온보드 생성기를 `fc_sim`에 직접 연결 — 조건부

- **현재 근거.** 펌웨어 호스트 테스트는 순수 함수만 덮는다. `commandedDistanceMm`은 명령 속도의 적분이다(`CockpitPilotTestData.swift:26-27`). Twist 게인은 미보정 1.0이다(`WalkLabTransport.h`).
- **A20(A18s가 성공하면, 소규모·미산정).** 호스트에서 컴파일한 Walking·Action 생성기의 출력을 버스 에뮬레이션 없이 `fc_sim`에 넣는다. 온보드 보행과 온보드 Action 보간을 처음으로 시뮬레이션한다.
- **A18 전체(L, 9개월 컷 밖).** brokerage와 Walking의 호스트 빌드를 TCP 브리지로 A10에 연결한다. 거리·방향의 fiducial 실측은 stretch다. 수용 기준: 래치 진폭과 phase 시퀀스가 TEL2 스키마와 맞는 시뮬 보행, slew 상수를 바꾸면 골든 지표가 바뀜. [실기]: 프리셋 3개의 실측 대 시뮬 보행 속도.
- **선행.** A18s. 전체에는 A10, A14, A15.
- **위험.** 라이선스. 최신 컴파일러에서의 C++03 shim. 카메라 추적은 캘리브레이션 부담을 더한다.

---

## 5. 단계별 계획

**모든 단계에 걸치는 규칙.**

- A15 스코어카드가 생기기 전에는 어떤 물리 판정도 실기 송신을 막거나 풀지 않는다.
- 시뮬 PASS가 기존 확인 절차를 없애지 않는다.
- 로봇 세션 하나에 하드웨어 동작 변경 하나, 각각 롤백을 둔다.
- 펌웨어 편집은 `R/firmware-patches/walklab-brokerage`에서만 한다.
- 소유자의 동의 없이는 아무것도 지우지 않는다. 외부 다운로드(Menagerie OP3 픽스처, Webots)는 파일명·출처·크기를 밝히고 동의를 받는다.
- 첫 6개월 동안 새 네이티브 의존성은 MuJoCo와 `mcap`으로 제한한다. 개발자 측 Python 스크립트는 여기에 해당하지 않는다.

| 단계 | 기간 | 과제 | 실기 세션(각 1변경) | 종료 조건 | 데모 |
|---|---|---|---|---|---|
| Phase 0 | 0–1개월 | A01, A02, A04(a·b), A03, A06 스파이크, A18s, A05 착수. 전제: 대상 트리 결정(AD12) | ① A04a 측정(계량과 정지 IMU 캡처를 함께) ② A04b 수정 뒤 재측정 ③ A02 executor 스모크 | 아래 본문 | Motion Studio가 0 ms 점프를 버스 쓰기 0회로 거부 |
| Phase 1 | 1–3(4)개월 | A05, A06 본체, A07, A19, A09 1–2단계, A16a, A08 기준선·디버그 시각화, A15a | ④ A09 BULK_READ 주기와 E-stop 재확인 ⑤ A07 처짐·IMU·자이로 ⑥ A15a 기준 기록 | 아래 본문 | 기존 뷰포트의 "physics preview (uncalibrated)"와 첫 갭 표 |
| Phase 2 | 3–9개월 | A14, A11, A10, A15b, A13, A16b. 여력이 있으면 A12, A17, A20 | ⑦ A14 배포 ⑧ A13 호스트 보간 스트리밍. 컷 밖: A12 A/B, A17 마찰 | 아래 본문 | 명령·측정·시뮬 ghost와 관절별 RMSE |

### Phase 0 (0–1개월): 데이터 손실을 멈추고, 위험한 경로를 막고, 시계를 만든다

- **용량.** A02·A03·A04가 모두 M이라 상한을 합치면 4주 창을 크게 넘는다. 밀리는 순서: A05를 Phase 1로, `player.rs` 밖의 `Clock` 적용, 다섯 번째 충돌 규칙. A04b와 허용 목록 테스트는 밀지 않는다.
- **종료 조건.**
  - 버스 API 허용 목록 테스트가 통과한다: 위치를 쓰는 모든 호스트 호출자가 분류돼 있고, 게이트 대상 경로는 게이트 없이 송신하지 못한다.
  - `swift test`가 운영 저장소를 바꾸지 않는다.
  - CI가 작업 브랜치에서 돌고, 초록이거나 분류돼 있다.
  - B-LAT3에 두 모드의 샘플이 있고, 사전 승인한 상한 안에 들며, A04b 수정이 반영돼 있다.
  - 내장 MuJoCo의 go/no-go가 핀 버전·링크 방식(정적 또는 내장 dylib)과 함께 기록돼 있다.
  - A18s 결과가 기록돼 있다.
- **데모.** Motion Studio가 0 ms 점프를 버스 쓰기 0회로 거부하고 검증 리포트를 화면에 보인다. `forge sim drop`이 Menagerie OP3를 헤드리스로 떨어뜨리고 두 실행의 상태 해시가 같다. 배지가 "dry run"이다.

### Phase 1 (1–3개월, A15a는 3–4개월): 플랜트와 첫 실수치

- **용량.** 초안 기준으로도 8주에 12–14주 분량이었고 A05가 M으로 커졌다. 종료 조건은 A05, A06, A07, A09 1–2단계, A15a에만 건다. 밀리는 순서: A09의 MCAP writer, A08 디버그 시각화(기준선 리포트는 유지), A16a.
- **종료 조건.**
  - OP2 모델이 Linux CI 잡에서 10초 서 있고, 토크를 끄면 무너지고, 플랫폼 안에서 결정론적이다. 이것은 빌드가 동작한다는 증거이지 충실도의 증거가 아니다.
  - 정적 처짐의 held-out 예측 오차표가 공개돼 있다.
  - A15a의 첫 스코어카드(관절별 RMSE, 몸통 기울기 오차, 표본 수)가 1단계 모델로 공개돼 있다.
  - 뷰포트 기준선 리포트가 커밋돼 있다.
- **데모.** 기존 뷰포트에서 서기, torque-off 붕괴, 밀기 응답을 보이고 옆에 첫 갭 표를 둔다. 서 있는 것은 placeholder 게인을 조정한 결과라고 화면과 문구에 밝힌다.

### Phase 2 (3–9개월): 식별, 소프트웨어 인더루프, 증명

- **순서.** 3–5개월: A14, A11, A09 나머지. 5–7개월: A10, A15b, A13 스키마·샘플러. 7–9개월: A16b, A13 나머지, 여력이 있으면 A20·A12·A17.
- **용량.** 초안의 Phase 2는 6개월에 M 8개와 L 1개였고 A10이 L로 커졌다. 9개월 컷에서 빠지는 것: A08 수정 3건, A12, A13 Clip, A17, A18 전체. 전부 하려면 12–15개월 계획으로 다시 잡아야 한다.
- **종료 조건(9개월 컷).**
  - `actuator_model` 버전 하나 이상에 대해 표본 수가 적힌 스코어카드가 공개돼 있다.
  - A14로 온보드 모드의 관절 데이터가 수집되고 p99 `loop_ms` 상한이 측정돼 있다.
  - 소유자가 AD9의 승격 결정을 내렸다.
  - 진행 과제(A10의 수정 없는 앱 구동과 폐루프 밸런스 시험, 골든 스위트의 CI 게이트)는 달성하면 보고하되 종료 조건에 걸지 않는다.
- **데모.** 모션 하나를 한 타임라인에 명령·측정·시뮬 ghost로 겹쳐 보이고 관절별 RMSE를 붙인다. 송신 전 리포트에 낙상·CoP 여유·토크 여유 소견이 나온다. 배지는 AD9의 수치 기준을 만족한 동작 클래스에서만 "calibrated vN"이다.

**실기 세션 수.** 세션당 변경 1개 규칙으로 세면 전체 목록 기준 약 9–10회다(A04 측정, A04 수정 재측정, A02, A09 BULK_READ, A07, A14 배포, A15 기록, A12 A/B, A13 호스트 보간, A17 마찰). 9개월 컷에서 A12와 A17을 빼면 위 표의 ①–⑧, 8회다. 소유자 입회 일정은 아직 정해지지 않았다(B-FLD1/B-FLD2). 이 숫자가 컷 목록을 결정한다.

---

## 6. 먼저 내려야 할 아키텍처 결정

| # | 결정 | 권고안 | 기각한 대안 |
|---|---|---|---|
| AD1 | 물리 엔진 | MuJoCo C 라이브러리를 cargo feature 뒤에서 `forge-core`에 링크, 버전 하나로 핀 | **Rapier:** 순수 Rust지만 보행 로봇 sim-to-real 근거를 찾지 못했고(근거 부재이지 측정된 결함은 아님) rapier3d 0.36.1의 MSRV가 1.86이다. **SceneKit/RealityKit 물리:** 게임용이고 뷰포트에 묶인다(판단). **Drake:** macOS arm64를 지원하나 의존성이 크다(판단). **Bullet:** Snyk의 pybullet 패키지 평가가 'Inactive'이나 같은 페이지가 최근 릴리스도 보고해 근거가 약하다. **DART 7:** 개발 중(6 LTS는 유지보수됨). **Webots/Gazebo를 제품 시뮬레이터로:** 번들할 수 없는 외부 앱 |
| AD2 | 바인딩과 버전 핀 | 핀한 `mujoco.h` 위의 얇은 자체 `bindgen` 계층. 핀 후보는 3.17.0 / 4.1.0 / 4.2.0이며 `-u` 요구(질문 4)와 스파이크 결과로 정한다 | **`mujoco-rs`:** 7.2.1+mj-3.17.0, MSRV 1.95, 7.1.0부터 라이선스 필드가 'non-standard', MuJoCo 4.x를 따라가지 않음 |
| AD3 | 시뮬 로직의 위치와 이음매 | Rust 코어, 헤드리스 우선. 이음매는 둘: 배치·CI·재생용 `fc_sim_*`(먼저), 풀스택 소프트웨어 인더루프용 `SerialPort` 뒤의 `SimBus`(나중). Swift는 스냅샷만 렌더 | **Swift에서 MuJoCo framework 호출:** 로직이 Rust 코어와 갈리고 CLI/MCP/CI가 쓸 수 없다. **`RobotPort` mock만:** 프로토콜·타이밍·안전 코드를 건너뛴다. **직접 API만:** 앱 스택이 시험되지 않는다 |
| AD4 | 모델 정본과 기하 검증 | 동역학은 MJCF가 정본, URDF는 뷰어용. CI 테스트가 이름·축(재계량 전까지 질량)의 일치를 확인. 기하 검증기는 MuJoCo의 기구학·충돌을 쓴다. 스파이크에서 MuJoCo를 모든 빌드에 넣을 수 없다고 나오면 Rust와 parry3d(Apache-2.0, 선언된 MSRV 없음)로 옮긴다. 그 경우에도 MSRV 상승이 필요할 수 있다 | **지금 Swift FK/IK/OBB를 Rust로 이식:** 동등성을 유지해야 할 세 번째 구현. **URDF를 동역학 모델로 직접 로드:** vendor된 관성이 placeholder. **USD:** AOUSD Core Spec 1.0은 물리를 포함하지 않는다 |
| AD5 | 시간축 | 코어가 소유한 고정 스텝 sim clock, 전용 스레드, 주입 가능한 `Clock`, 시드 PRNG, lockstep과 실시간 모드. 물리 스텝은 수 ms이며 벤치마크로 정한다. 제어 경로는 실행 경로별로 모델링(지연이 있는 50 Hz 스트리밍 또는 8 ms 온보드) | **MainActor의 wall-clock 타이머:** 재현 불가, UI 부하에 의존, 실시간보다 빨리 못 돈다. **"8 ms 제어" 단일 설정:** Mac 스트리밍 경로를 덮지 못한다 |
| AD6 | 로그 형식과 툴체인 | `mcap` 크레이트로 MCAP, sim·실기 한 스키마. 워크스페이스 MSRV를 1.81로 올리고 CI에 MSRV 잡을 둔다. BULK_READ 데이터가 생길 때 도입 | **JSONL만:** 뷰어 상호운용이 없다. **Foxglove·Rerun SDK 의존:** MSRV가 더 높다(1.88 / 1.98). **rosbag:** ROS가 필요. **첫 달에 MCAP:** 아직 필요한 곳이 없다 |
| AD7 | 모션 표현과 미리보기/실행 | Rust 샘플러 하나. 페이지는 저장·export 형식으로 남긴다. 호스트 스트리밍 실행은 정확, 온보드 Action은 측정 전까지 "근사"로 라벨 | **재생기 3개를 그대로:** 미리보기가 오도한다. **로봇 데이터 없이 ROBOTIS Action 보간 모사:** 충실도를 알 수 없다(A18s가 성공하면 A20으로 대체). **지금 Clip·커브 모델 전체:** 출력을 판정할 수단이 없다 |
| AD8 | 액추에이터 모델 형태 | 마찰·armature·지연이 있는 전압 제한 DC 모터 파라메트릭 모델. 관절군별 식별, 버전 관리, 범위로 저장 | **고정 힘 범위의 position 액추에이터:** 토크-속도 직선이 없어 빠른 동작을 과대 예측. **신경망 액추에이터 모델 먼저:** 있는 것보다 훨씬 많은 데이터가 필요. **데이터시트만:** 검증되지 않음 |
| AD9 | 판정 권한과 "sim에서 검증됨"의 의미 | 주장에는 모델 버전과 스코어카드 참조가 필요하다. A15 전에는 판정이 권고다. 그 뒤 소유자가 동작 클래스별로 물리 FAIL을 차단으로 올릴 수 있고 PASS는 정보로 남는다. "calibrated" 배지는 수치로 정의한 뒤에만 만든다: held-out RMSE 임계값, 대상 동작 클래스, 최소 실행 횟수 | **미검증 물리로 강제 차단:** 무시되거나 잘못 신뢰된다. **규칙 없이 라벨만:** 초록 결과가 과대 해석될 수 있는 기간이 생긴다 |
| AD10 | 렌더러 | 얇은 렌더러 프로토콜 뒤에서 SceneKit 유지. 합성 카메라가 제품 목표가 될 때 RealityKit 대 wgpu를 정한다 | **지금 이전:** 몇 달이 들고 측정된 것이 없고 충실도 이득이 없다. **Filament:** C++ 툴체인이 크고 Swift API가 없다(초안의 판단, 미검증) |
| AD11 | 배포 | 플러그인 로딩 없음, 모델은 번들 리소스. 정적 링크를 선호하되, upstream이 지원하지 않으므로 앱이 직접 넣고 서명한 MuJoCo dylib 하나를 허용한다. Developer ID 빌드를 대비책으로 유지. 제3자 고지 묶음 포함. 모든 출하 빌드가 포함할 검증기 목록을 정한다 | **내장 CPython이나 서브프로세스 엔진:** 샌드박스 방침과 충돌한다(`SynthBridge.swift`는 지금 `cargo run`을 서브프로세스로 띄운다) |
| AD12 | 대상 트리 | 코드는 `R`(`feature/gen2-wireless-ssh`)에 넣는다. Phase 0의 전제다 | **이 세션의 체크아웃(`claude/ally-w1-core`):** 대상 브랜치보다 54커밋 앞서고 63커밋 뒤처져 있으며 그 안의 `firmware-patches/`는 stale 사본이다. 단, A14·A18s에 필요한 ROBOTIS 프레임워크 소스와 rootfs 백업은 그쪽에만 있고 gitignore돼 있어 명시적 경로와 라이선스 결정이 필요하다 |

---

## 7. 하지 않을 것 (이번 9개월)

- **Isaac Sim 복제나 물리 엔진 자작.** 개발자 1인에게 현실적이지 않고 검증된 엔진이 있다.
- **RL 정책이나 GPU 병렬 학습.** Isaac Sim은 macOS에서 로컬로 돌지 않고 mjlab은 macOS에서 CPU 전용이며 학습이 권장되지 않는다. C++03 온보드 툴체인은 로봇 위 추론을 어렵게 한다. 학부 논문 한 편이 sim-to-real 전이 실패를 보고하지만 근거로는 약하다.
- **ROS 2, Zenoh, Gazebo 통합.** ROS 2의 macOS 지원은 2차 요약 기준 Tier 3/실험적 수준이다. Gazebo는 Homebrew로 배포되고 사전 빌드 bottle은 Apple Silicon의 macOS Sequoia용뿐이다. Zenoh의 macOS 지원은 `[미확인]`. 어느 것도 샌드박스 앱에 넣어 출하할 수 없다.
- **렌더러 이전, HDR/AO, 포토리얼리즘, USD 파이프라인.**
- **시뮬 헤드 카메라나 환경 저작.**
- **멀티로봇·멀티포맷 허브**(OP1, Bioloid, USD/SDF import).
- **커브/그래프 편집기, QP 전신 IK, TOPP-RA·Ruckig 리타이밍, 모캡 리타게팅.** 기각이 아니라 보류다. 물리 판정이 출력을 평가할 수 있고 가속도 한계가 식별될 때까지 기다린다.
- **궤적 최적화 사이드카**(Drake, Crocoddyl, OCS2)와 **앱에 내장하는 Python.** 개발자 측 맞춤 스크립트는 허용한다.
- **실기 trial 최적화기.**
- **열 모델링**(선택적 전압 강하 항 제외).
- **조립된 로봇에 대한 가진이나 새 게인 쓰기.**
- **기구학 "sim" trial을 추천기나 자동 튜너에 넣는 것.**
- **stale 펌웨어 사본의 편집이나 배포.**
- **FSR 보드 에뮬레이션과 FSR 기반 지표**(질문 3의 답이 나올 때까지).
- **첫 스코어카드의 낙상 일치율.**

---

## 8. 성능 목표치와 측정 방법

오늘 뷰포트와 물리에 대한 측정값은 없다. 아래 숫자는 모두 개발용 Mac에서 A03/A08 기준선으로 확인하거나 다시 잡을 제안 예산이다. 게이트는 절대값이 아니라 저장된 기준선 대비 상대 퇴행(예: 2배)으로 건다. 기존 타이밍 테스트의 헤더가 공유 러너에서 절대 수치가 약 50% 흔들린다고 적고 있기 때문이다.

| 지표 | 예산(제안) | 현재 | 측정 방법 |
|---|---|---|---|
| 뷰포트 프레임 시간 | p95 ≤ 16.7 ms(60 fps), 로봇 1대, 오버레이 전부 켬. 120 Hz는 약속하지 않음 | 30 fps 상한, 미측정 | 실제 `.app`(`scripts/run-app.sh`)에서 signpost와 Instruments. XCTest 상대 임계값 |
| 보간 버퍼 자세율 | 10 Hz 소스나 sim 스냅샷에서 초당 60개 이상의 서로 다른 자세 | 10 Hz, 계단식 | 보간 버퍼의 카운터(렌더 프레임 수가 아님). 단위 테스트 |
| 자세 갱신당 씬 동기화 | 오버레이 갱신 정확히 1회. 무관한 상태 변경에 씬 쓰기 0회 | 갱신 2회, 무조건 동기화 | 테스트에서 signpost 개수 |
| 물리 실시간 배율(헤드리스, 1스레드) | 첫 측정값을 기준선으로 삼고 상대 퇴행으로 게이트. 10배는 하한 참고값일 뿐이다(20-DoF 모델에서 MuJoCo가 내는 값보다 훨씬 낮을 가능성이 커 퇴행을 못 잡는다) | 물리 없음 | `forge sim bench`가 steps/s와 RTF 출력, CI 산출물로 저장 |
| 물리 실시간 모드 | 60초 동안 RTF 1.00 ± 1%, p99 스텝 지각 ≤ 2 ms | 해당 없음 | 스텝 스레드에서 sim clock 대 단조 시계 |
| 페이지 롤아웃 판정 | 롤아웃 1회당 wall time ≤ sim 길이 / 10. 가장 긴 단일 페이지(28.56초 = 7 × (255+255) × 8 ms)는 1회 3초 이내. 시드 섭동 k개를 돌리면 k배이므로 A16b에서 섭동 수와 함께 다시 정한다 | 텍스트 출력뿐 | 픽스처 라이브러리에 대한 Rust 벤치 |
| CI 골든 스위트 | ≤ 10분 | 없음 | CI 잡 시간 |
| 강건성 스윕 | 5초 보행 200롤아웃을 4스레드 이상에서 30초 이내(측정 전 제안) | 없음 | `forge sim sweep` wall time 기록 |
| IK 풀이(팔다리 DLS) | 드래그 이벤트당 p95 ≤ 4 ms. 골반 이동(다리 2회 풀이) ≤ 8 ms | 최대 80회 반복, 매번 전체 트리 FK. 미측정 | 지금은 XCTest `measure`, 이식하면 Rust 벤치 |
| 자세당 자기충돌 검사 | OBB 약 200쌍에 p95 ≤ 1 ms | 미측정, main thread에서 실행 | XCTest `measure` |
| 7스텝 페이지의 기구학 lint | ≤ 50 ms | 없음 | Rust 벤치 |
| 뷰포트 열기 | main thread 정지 ≤ 1프레임. cold에서 로봇이 500 ms 이내에 보임. 두 번째 열기는 STL 파싱 0회 | 뷰포트마다 STL 21개(약 5 MB)를 동기 파싱. 미측정 | 메시 로드의 signpost 구간, 파싱 카운터 |
| sim 모델 로드 | MJCF 로드와 첫 스텝 ≤ 200 ms | 해당 없음 | `forge sim bench` |
| geometry 메모리 | 뷰포트 수와 무관하게 공유 사본 하나 | 리그당 정점 약 7.3 MB와 인덱스 1.2 MB(추정), 비공유 | Allocations instrument, 캐시 적중 카운터 |
| sim 코어 메모리 | `mjModel`과 `mjData` 하나 ≤ 16 MB. 10분 sim 세션에서 상주 메모리 증가 ≤ 50 MB | 해당 없음 | Instruments, `XCTMemoryMetric` |
| 관절 피드백 주기 | `SimBus`에서 20개 관절 ≥ 50 Hz. 실기 주기는 약속하지 않고 측정한다 | USB 200 ms, 네트워크 500 ms 주기로 기본 4개 관절만. 온보드는 없음 | A09 파일의 로그 분석 |
| E-stop 지연 | 허용 상한을 측정 전에 소유자가 숫자로 승인. 이 문서는 숫자를 제안하지 않는다 | 샘플 0건(B-LAT3) | 온보드: `onboard-bench.py`(Mac 앱 닫음). Direct-bus: 새 Mac 측 계측 |
| 온보드 제어 루프 | A14 적용 뒤 p99 `loop_ms` 상한을 측정해 기록 | 미측정 | TEL2 `loop_ms` |

---

## 9. 사용자 결정이 필요한 질문

1. **대상 트리(Phase 0의 전제).** 작업을 `/Volumes/DATA/vibe_coding/Darwin-gen2-wireless`의 `feature/gen2-wireless-ssh`에 넣는 권고안(AD12)에 동의하는가? 그 브랜치에 CI를 켜도 되는가?
2. **기간과 범위.** 9개월 컷(A08 수정 3건, A12, A13 Clip, A17, A18 전체 제외)으로 갈 것인가, 전부 넣은 12–15개월 계획으로 갈 것인가?
3. **벤치 서보(1주차 결정).** 예비 MX-28을 사고 진자 지그를 만들 것인가? 없으면 액추에이터와 sim-to-real 목표는 레벨 2에서 멈추고 플랜 B(수동 식별)로 간다. "calibrated" 라벨은 만들 수 없다.
4. **로봇 사실과 접근.** FSR 보드(ID 111/112)가 달려 있는가? 9개월 동안 감독하 세션을 몇 번 낼 수 있는가(전체 목록 기준 약 9–10회, 9개월 컷 기준 약 8회)? trial 예산과 낙상 보호는? 텔레메트리 변경 전에 미배포 펌웨어 적체(B-FLD2)를 어떻게 처리할 것인가?
5. **E-stop 허용 상한.** 측정 전에 승인할 숫자는 얼마인가? 물리적 정지는 무엇으로 관측할 것인가?
6. **배포(A06 스파이크 전에 결정).** 물리 기능이 App Store 빌드에 들어가야 하는가, MuJoCo 포함 빌드가 서명이나 심사에서 막히면 Developer ID 빌드로 충분한가? 유니버설(`-u`) x86_64 빌드가 여전히 필요한가(MuJoCo 4.2.0부터 Intel 사전 빌드가 없고 GitHub의 Intel macOS 러너도 2027년 가을 이후 사라진다)? Rust MSRV를 1.81로 올려도 되는가?
7. **외부 자료.** Menagerie OP3 모델과 Webots(R2027a) 다운로드를 허용하는가? 이 기기에 있는 ROBOTIS Walking/Action 소스를 호스트에서 컴파일해 보고, 라이선스가 허락하면 CI에 넣어도 되는가?
8. **기존 데이터.** 311 MB 저장소를 분류해도 되는가(분류 먼저, 삭제는 동의가 있을 때만)? 다른 기기나 백업에 실기 기록이 있는가?
9. **순서의 대가.** 눈에 보이는 저작 기능(커브 편집기, Motion Studio의 IK, 렌더링 품질)이 9개월 이후로 밀리고 측정 루프가 먼저 오는 것을 받아들이는가?

---

## 10. 검증 기록

**방법과 한계.** 아무것도 빌드하거나 실행하지 않았다. 코드 검증은 2026-12-23에 `d9682da`를 읽고 grep한 결과다. 외부 검증은 WebFetch를 쓸 수 없어 검색 결과 요약에 의존했고 직접 읽은 것은 crates.io API 응답뿐이다. PyPI JSON과 GitHub releases API 직접 조회는 막혀서 MuJoCo 버전과 배포물 사실은 changelog와 2차 페이지에 근거한다.

**코드로 확인한 주장.** 초안의 코드 주장 65건을 전부 대조했다. 그대로 확인 59건, 부분 확인 6건(정적 안정성 검증기의 판정, FK/IK/OBB의 "뷰어 전용", 관절 폴링, 로컬 저장소 수치, sim trial 결과의 파라미터 의존성, 테스트 개수), 틀림 0건이다. 부분 확인 6건과 행 번호 오차는 본문에서 고쳤다. 검증 과정에서 새로 확인돼 본문에 반영한 코드 사실은 22건이다: 리포트 타입의 직렬화 불가, `precheck_motion`의 실제 범위, 위치 쓰기 호출자 12개 파일, `MockBus`의 기록 방식, 기존 E-stop 선점 테스트, `fc_emergency_stop`의 재생 미취소, `onboard-bench.py`의 측정 범위, 이미 있는 저장소 주입점, `toPose(previous:)`의 존재, `RobotPort`의 운영 미채택, `R/research/community`의 Walking.cpp 사본, 로봇 경로의 보정기 배선, 번들 URDF의 바이트 고정 테스트, B-LAT1·B-LAT3의 세부, `CM730.cpp`의 bulk-read 패킷, 다른 체크아웃의 ROBOTIS 소스, 관절 오프셋 코드 부재, 낙상 기록기의 출처 필드 부재, 두 워크트리의 커밋 차이, `ci.yml`의 러너 라벨과 toolchain, `EStopVerifier`의 동작, 스냅샷 테스트의 범위.

**외부 출처로 확인한 주장.** 46건(번호가 붙은 43건과 본문 주장 3건)을 대조했다. 확인 22건, 부분 확인 17건(본문 수정), 틀림 2건(정적 빌드 플래그, Webots PR 번호. 둘 다 수정), 확인 불가 5건이다. 인용 오류 5건(sim 대 실기 지표 논문, Webots PR, Foxglove 버전, Unitree 저장소, 정적 빌드 플래그)을 바로잡았다.

**미확인으로 남긴 항목.**

1. App Store가 MuJoCo를 포함한 샌드박스 앱(정적 링크든 내장 dylib든)을 받아 주는지.
2. MuJoCo upstream PR #2693의 병합 여부와, 4.2 이후 x86_64 소스 빌드가 되는지.
3. MuJoCo에 번들되는 제3자 코드(lodepng, tinyxml2, qhull, libccd)의 라이선스.
4. 20-DoF 모델의 Apple Silicon 단일 스레드 MuJoCo 처리량.
5. Menagerie OP3 충돌 hull의 "약 300면" 수치와 position 액추에이터 사용 여부. ROBOTIS의 `robotis_mujoco_menagerie`에 OP2가 있는지.
6. SBAI 2017의 MX-28AT 모델 논문(PDF를 열지 못해 근거에서 뺐다).
7. MX-28의 `Kp = P/8` 관계가 공식 페이지에 있는지. e-manual 구 사이트의 제거 연도.
8. goal position 쓰기가 Protocol 1.0 서보의 토크를 다시 켜는지.
9. Yu et al. 2019의 신경망 PD 액추에이터 세부.
10. Webots `RobotisOp2.proto`가 DARwIn-OP 모델의 얇은 래퍼인지, 그 PROTO의 라이선스 헤더와 모터 값. Webots 트리에 `Walking.cpp`가 있는지.
11. Webots의 remote-control 모드가 DARwIn-OP에 제공됐는지(cross-compilation은 확인).
12. SourceForge DARwIn-OP 동역학 파일의 라이선스와, Webots 수치가 거기서 왔는지.
13. Unitree나 Webots의 명령 경로에 검증 게이트가 내장돼 있는지.
14. Agility의 스트레스 시나리오가 "수천 개"라는 수치.
15. R+ Motion 2.0에 7스텝 제한이 없는지와 OP2 지원 여부.
16. ROS 2의 macOS 지원 수준을 가리키는 정확한 표현, Zenoh의 macOS 지원, 새 Gazebo용 OP2 패키지의 유무.
17. 전이 실패를 보고한 학부 논문의 로봇 종류.
18. parry3d의 실제 최소 Rust 버전. Jolt에 로봇 포맷 로더가 없다는 것. Filament에 Swift API가 없다는 것.
19. 이 기기의 ROBOTIS Walking/Action 소스의 라이선스. rootfs 백업이 OP2 기체의 것인지.
20. 테스트가 운영 저장소를 오염시켰다는 인과(코드 경로로는 따라 나오나 실행해 확인하지 않음).
21. 로봇에 FSR 보드가 달려 있는지. 낙상 기록 277건의 실기/시뮬 구분.
22. 공식 16개 페이지에 0 ms 스텝이 있는지.
23. 세션·trial의 `schemaVersion` 부재와 TEL2 필드 미저장, "기록기 4개·레이아웃 4종", TEL 파일의 덮어쓰기 동작, entitlements 파일의 내용.
24. 저장소가 비공개인지(macOS 러너 비용). 30 fps 상한의 원인이 main thread라는 것. geometry 메모리 추정치.
25. 낙상 기록기가 경로를 하드코딩하는지. 로봇의 서보 오프셋 표 위치와 형식.

---

## 11. 참고 출처

검증에서 실제로 조회된 URL만 적는다. 대부분 검색 요약으로 확인했고 crates.io API만 직접 읽었다.

**MuJoCo와 모델**

- https://github.com/google-deepmind/mujoco
- https://mujoco.readthedocs.io/en/stable/changelog.html
- https://mujoco.readthedocs.io/en/3.7.0/changelog.html
- https://github.com/google-deepmind/mujoco/releases/tag/4.0.0
- https://github.com/google-deepmind/mujoco/pull/2693
- https://github.com/Homebrew/homebrew-cask/pull/312218
- https://mujoco.readthedocs.io/en/stable/mjx.html
- https://crates.io/api/v1/crates/mujoco-rs
- https://mujoco-rs.readthedocs.io/en/latest/installation.html
- https://github.com/google-deepmind/mujoco_menagerie/blob/main/robotis_op3/README.md
- https://github.com/ROBOTIS-GIT/robotis_mujoco_menagerie
- https://www.cyberbotics.com/doc/reference/changelog-r2027?version=released
- https://cyberbotics.com/doc/blog/Webots-2027-a-release
- https://github.com/cyberbotics/webots/pull/7157
- https://github.com/cyberbotics/webots/pull/7158
- https://github.com/cyberbotics/webots/issues/7038
- https://sourceforge.net/projects/darwinop/
- https://emanual.robotis.com/docs/en/platform/op/references/
- https://emanual.robotis.com/docs/en/platform/op/simulation/

**1군 실무**

- https://arxiv.org/html/2304.13653v2
- https://github.com/unitreerobotics/unitree_rl_mjlab
- https://deepwiki.com/unitreerobotics/unitree_rl_gym
- https://hsl.robocup.org/wp-content/uploads/2026/04/BitBots_small_TDP.pdf
- https://hsl.robocup.org/wp-content/uploads/2026/03/Rhoban_16.pdf
- https://www.nvidia.com/en-us/customer-stories/agility-robotics-digit-humanoid-robot/
- https://figure.ai/news/reinforcement-learning-walking
- https://docs.isaacsim.omniverse.nvidia.com/6.3.0/installation/download.html
- https://github.com/mujocolab/mjlab
- https://mujocolab.github.io/mjlab/main/source/faq.html
- https://newton-physics.github.io/newton/1.2.0/guide/installation.html
- https://arxiv.org/html/2510.20808v1
- https://www.arxiv.org/abs/2512.12437

**액추에이터**

- https://arxiv.org/html/2410.08650v4
- https://bam.readthedocs.io/en/latest/usage/actuators.html
- https://bam.readthedocs.io/en/stable/identification/setup.html
- https://arxiv.org/pdf/1903.01390
- https://faculty.cc.gatech.edu/~turk/paper_pages/2019_sim_to_real_biped/index.html
- https://arxiv.org/html/2502.01143v3
- https://emanual.robotis.com/docs/en/dxl/mx/mx-28/
- https://cdn.robocup.org/hl/wp/2021/05/v-hsc_model_specification_v1.03.pdf

**로깅, 렌더링, 배포**

- https://foxglove.dev/blog/mcap-as-the-ros2-default-bag-format
- https://foxglove.dev/blog/nvidia-announces-mcap-as-the-default-logging-format-for-isaac-ros-3-0
- https://docs.ros.org/en/iron/p/rosbag2_storage_mcap
- https://crates.io/api/v1/crates/mcap
- https://crates.io/api/v1/crates/foxglove
- https://crates.io/api/v1/crates/rerun
- https://docs.foxglove.dev/changelog/foxglove/v1.62.0
- https://foxglove.dev/blog/announcing-foxglove-studios-improved-urdf-support
- https://developer.apple.com/videos/play/wwdc2025/288/
- https://developer.apple.com/forums/thread/795520
- https://developer.apple.com/forums/thread/89872
- https://developer.apple.com/forums/thread/688650
- https://developer.apple.com/forums/thread/661852
- https://developer.apple.com/forums/thread/22833
- https://dev.to/yamayu-dev/shipping-a-libmpv-based-video-player-on-the-mac-app-store-1f2l
- https://github.blog/changelog/2026-10-01-github-actions-macos-14-runner-image-retirement
- https://github.blog/changelog/2025-09-19-github-actions-macos-13-runner-image-is-closing-down/

**기각한 대안**

- https://github.com/dimforge/rapier
- https://crates.io/api/v1/crates/rapier3d
- https://crates.io/api/v1/crates/parry3d
- https://crates.io/api/v1/crates/clarabel
- https://crates.io/api/v1/crates/rsruckig
- https://dart.readthedocs.io/en/latest/architecture.html
- https://snyk.io/advisor/python/pybullet
- https://drake.mit.edu/release_notes/v1.48.0.html
- https://gazebosim.org/docs/latest/install_osx
- https://www.linuxfoundation.org/press/alliance-for-openusd-announces-core-specification-1.0-the-universal-language-for-building-3d-worlds
- https://emanual.robotis.com/docs/en/software/rplus2/motion/
- https://reps.openrobotics.org/rep-2000/

**주요 코드 경로**

- `/Volumes/DATA/vibe_coding/Darwin-gen2-wireless/app/core/forge-core/src/` (`walk`, `motion`, `serial`, `control`, `synth/validator`, `safety`)
- `/Volumes/DATA/vibe_coding/Darwin-gen2-wireless/app/core/forge-ffi/src/lib.rs`
- `/Volumes/DATA/vibe_coding/Darwin-gen2-wireless/app/ui/DarwinForge/Sources/DarwinForgeUI/` (`WalkLab`, `Motion`, `Visualization`, `ConnectionStore.swift`)
- `/Volumes/DATA/vibe_coding/Darwin-gen2-wireless/app/ui/DarwinForge/Sources/ForgeCore/Model/`
- `/Volumes/DATA/vibe_coding/Darwin-gen2-wireless/vendor/robotis-op2-common/urdf/robotis_op2.inertia.xacro`
- `/Volumes/DATA/vibe_coding/Darwin-gen2-wireless/firmware-patches/walklab-brokerage/`
- `/Volumes/DATA/vibe_coding/Darwin-gen2-wireless/.github/workflows/ci.yml`
- `/Volumes/DATA/vibe_coding/Darwin-gen2-wireless/BLOCKERS.md`
- `/Volumes/DATA/vibe_coding/Darwin-gen2-wireless/PROGRESS.md`
