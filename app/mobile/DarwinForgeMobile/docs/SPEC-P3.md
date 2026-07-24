# SPEC-P3: 다윈 파일럿 앱 — 로봇 직결 FPV 모드 (구현 계약서)

> 발주: Darwin_op_gen2 `docs/PLAN-02-ai-vision-teleop.md` §7/§9.1 P3. 검증자: 메인 세션(Fable).
> 방침(Q4 확정): **기존 DarwinForgeMobile 확장** — 신규 타겟 없음, 기존 Mac 릴레이 모드는 회귀 0.
> 서버 대응물: Darwin_op_gen2/station (df-station, relay v1.1) — SPEC-P1 §3 메시지 표가 서버 계약.

## 0. 목적

폰이 Mac 없이 로봇의 df-station과 직접 세션을 맺고 FPV 조종하는 "직결 모드" 추가:
① WS 세션(:17370 `/mobile-relay`, 기존 WebSocketRelayClient 재사용) ② UDP 핫패스(DFCMD/E-STOP 직송)
③ MJPEG FPV 뷰 ④ 모드 UI(수동/색상 추종/얼굴 추종)+검출 오버레이.

## 1. 연결 프로파일 (기존 회귀 0 원칙)

- `RelayEndpoint`에 프로파일 개념 추가(또는 별도 타입): `.macRelay`(기존, 변경 금지) / `.robotDirect`.
  직결은 host=로봇 IP/darwin-m2.local, port=17370, 동일 `/mobile-relay` 경로·봉투(v1).
- 기존 화면·FSM·하트비트는 그대로 사용. 직결에서만 아래 v1.1 메시지가 추가로 흐른다.

## 2. relay v1.1 신규 메시지 (서버 = df-station이 이미 구현 — 계약 고정)

| type | 방향 | payload |
|------|------|---------|
| `walklab.channel` | 서버→폰 (hello 직후 1회) | `{token:String(16 영숫자), robotHost:String, cmdPort:Int(17374), estopPort:Int(17372), seqNamespace:"odd", mjpegUrl:String, dialect:"v2"}` |
| `pilot.mode` | 폰→서버 | `{mode:"manual"\|"color"\|"face"}` → accepted → `mode.changed` |
| `mode.changed` | 서버→폰 | `{mode, writer:"phone"\|"vision", reason:"userRequest"\|"joystickOverride"\|"sessionDrop"\|"failsafe"}` |
| `vision.status` | 서버→폰 10Hz | `{mode, state:"search"\|"lock"\|"lost"\|"stopped", box:{x,y,w,h}(정규화)\|null, conf, sizeNorm, frameAgeMs, detFps}` |
| `telemetry.tel2` | 서버→폰 ≤15Hz | `{fields:{...}, raw:String, ageMs}` |
| `pilot.walk` (직결에서) | 폰→서버 | 서버가 `command.rejected(reason:"useUdpHotpath")` — 폰은 직결 모드에서 보내지 말 것 |

거절 사유 추가: `useUdpHotpath, sessionBusy, visionUnavailable, notArmed, estopLatched, badRequest`
(기존 RejectionReason에 관용 폴백이 있으면 활용).

## 3. UDP 핫패스 (신규 — Network.framework NWConnection .udp)

- **명령 (cmdPort)**: 페이로드 `DFCMD {token} {seq} {line}` ASCII.
  `line` = v2 트위스트 라인 — **Mac 원본 `app/ui/DarwinForge/Sources/DarwinForgeUI/WalkLab/WalkingEngine.swift:183`
  `serializedLineV2(seq:tTxMs:)` 로직을 MobilePilotKit로 포팅**하고 동일 입력→동일 출력 골든벡터로 고정
  (Mac 테스트 `WalkLabO2TwistSerializerTests.swift` 벡터 참조). 봉투 seq == 라인 seq.
- **seq 규율**: 폰은 **홀수만**(1,3,5…) — walklab.channel의 seqNamespace 준수. 20Hz 송신(조이스틱 값),
  ARM 상태에서만. 추종 모드(`mode.changed.writer == "vision"`)에서는 **송신 정지**(E-STOP 제외).
  조이스틱 터치 시: `pilot.mode(manual)` WS 송신 → accepted 수신 후 UDP 재개.
- **E-STOP (estopPort)**: 페이로드 `DF-ESTOP v1 {token} {unixMillis}` ×3연발(0/50/100ms).
  기존 `pilot.estop` WS 경로도 병행 송신(이중화). 모드·ARM 무관 상시 가능.
- ACK 수신(선택): `ACK {seq} {t_rx}` — 수신 시 레이턴시 표시에 활용(미수신 무해).
- 테스트 주입성: UDP 송신부는 프로토콜로 추상화(테스트에서 기록형 목 사용). 타이밍은 주입 클록.

## 4. FPV 뷰 (신규)

- `mjpegUrl` 스트림을 URLSession 스트리밍으로 수신, `multipart/x-mixed-replace` 경계 파싱 →
  JPEG → 이미지 갱신(메인 스레드 최소화). WKWebView 금지(오버레이 합성 필요).
- **cam.healthy**: 프레임 age > 1.5s 또는 telemetry.tel2 age > 1.5s → 화면에 "영상 끊김" 배지.
- 오버레이: `vision.status.box`(정규화)를 뷰 좌표로 스케일해 사각형+상태 배지(락/탐색/상실/정지) 표시.

## 5. 모드 UI

- 직결 조종 화면에 세그먼트(수동/색상/얼굴) + 상태 배지 + E-STOP 대형 버튼(기존 스타일 재사용).
- 추종 진입 전 기존 SafetyGate/프리플라이트 관례 준수(E-STOP 확인 모달 재사용 가능하면 재사용).
- 조이스틱 터치 → 즉시 수동 전환 요청(§3) + UI는 낙관적으로 "수동 전환 중" 표시, mode.changed로 확정.

## 6. 테스트 (완료 기준)

1. v2 직렬화 골든벡터: Mac 벡터와 바이트 동일(≥5 케이스, 클램프·플래그 포함).
2. DFCMD 봉투·E-STOP 페이로드 골든(unixMillis는 주입 클록), 3연발 타이밍(주입 스케줄러).
3. seq 홀수 규율·추종 중 송신 정지·터치→manual 재개 시퀀스(Scripted/Mock 클라이언트 확장).
4. walklab.channel/mode.changed/vision.status 디코딩 라운드트립.
5. MJPEG 파서: 합성 multipart 데이터(2~3 JPEG)로 프레임 분리 검증.
6. **기존 테스트 전체 회귀 0** — `swift test` 전체 통과.

## 7. 제약

- 기존 릴레이 경로 동작 변경 금지(순수 추가). 기존 파일 수정은 최소 diff.
- MobilePilotKit에 Network.framework 의존 추가는 허용(단, 순수 로직과 I/O 분리 유지).
- git 커밋/푸시 금지(검증자 리뷰 후 별도). 시크릿·하드코딩 IP 금지(darwin-m2.local 기본값은 상수로).
- 보고: ① `swift test` 전체 출력 ② 신규/수정 파일 목록과 요지 ③ 골든벡터 표 ④ SPEC 이탈 목록.
