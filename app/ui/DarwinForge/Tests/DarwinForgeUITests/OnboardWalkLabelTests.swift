import XCTest
import SwiftUI
import ViewInspector
@testable import DarwinForgeUI

/// A03 리뷰 지적 — "드라이런 / 실 로봇 미연결" 문구가 `bus == nil` 에 걸려 있었다.
///
/// 버스가 없는 상태는 둘이다: (1) 라이브 연결 없음, (2) SSH 온보드 보행 모드 — 버스는
/// 원래 없지만 로봇은 연결돼 있고 보행·정지 명령이 실제로 나간다. (2) 에서 "드라이런 ·
/// 명령이 전송되지 않아요" 라고 쓰면 걷는 로봇을 두고 "아무 일도 안 일어난다" 고 말하는
/// 셈이다. 이 테스트들은 (2) 상태의 store 를 실제로 만들어 문구를 확인한다.
@MainActor
final class OnboardWalkLabelTests: XCTestCase {

    /// 보행 모드에서 절대 나오면 안 되는 말 — 로봇이 연결돼 있는데 아니라고 하는 구절.
    private static let falseInWalkMode = [
        "드라이런", "실 로봇 미연결", "로봇 미연결", "실 robot 미연결",
        "연결되어 있지 않", "실 로봇 연결 후", "시뮬",
    ]

    private func assertTrueInWalkMode(_ text: String?, file: StaticString = #filePath, line: UInt = #line) {
        guard let text else { return XCTFail("문구 없음", file: file, line: line) }
        for phrase in Self.falseInWalkMode {
            XCTAssertFalse(text.contains(phrase), "보행 모드 문구에 “\(phrase)”: \(text)", file: file, line: line)
        }
    }

    private func telemetry(_ tsMs: Int64) -> OnboardTelemetry {
        OnboardTelemetry(tsMs: tsMs, gyroX: 512, gyroY: 512, gyroZ: 512,
                         accelX: 512, accelY: 512, accelZ: 512,
                         voltageDeciVolts: 0, walking: true, fallen: 0)
    }

    /// 첫 샘플은 기준점, 둘째(ts 전진)부터 라이브 — 실제 온보드 연결과 같은 경로로 모드를 올린다.
    private func goOnboardLive(_ store: ConnectionStore) {
        store.ingestOnboardTelemetry(telemetry(1_000))
        store.ingestOnboardTelemetry(telemetry(1_200))
    }

    private func makeWalkModeStore() -> ConnectionStore {
        let store = ConnectionStore(harness: RecordingHarness())
        goOnboardLive(store)
        return store
    }

    // MARK: - 전제: 보행 모드는 버스가 없고 로봇은 연결돼 있다

    func testWalkModeStore_버스는_없고_로봇은_연결됨() {
        let store = makeWalkModeStore()
        XCTAssertNil(store.bus, "보행 모드는 버스가 원래 없다 — 이 테스트 묶음의 전제")
        XCTAssertEqual(store.telemetryMode, .onboard)
        XCTAssertEqual(store.currentMode, .walk)
        XCTAssertTrue(store.isRobotConnected)
        XCTAssertEqual(store.noBusState, .onboardWalk)
    }

    func testOfflineStore_는_notConnected() {
        let store = ConnectionStore(harness: RecordingHarness())
        XCTAssertEqual(store.currentMode, .offline)
        XCTAssertEqual(store.noBusState, .notConnected)
    }

    func testNoBusState_파생() {
        XCTAssertEqual(NoBusState.from(.offline), .notConnected)
        XCTAssertEqual(NoBusState.from(.walk), .onboardWalk)
        // 버스가 있으면 이 문구 분기에 오지 않는다. 그래도 "미연결" 로 떨어지면 안 된다.
        XCTAssertEqual(NoBusState.from(.jointEdit), .onboardWalk)
    }

    // MARK: - 모드 배지 (Conversation 헤더)

    func testDispatcherMode_연결모드에서_파생() {
        XCTAssertEqual(IntentDispatcher.Mode.from(.offline), .simulation)
        XCTAssertEqual(IntentDispatcher.Mode.from(.walk), .onboardWalk)
        XCTAssertEqual(IntentDispatcher.Mode.from(.jointEdit), .hardware)
    }

    func testFollowConnectionMode_오프라인이면_드라이런() {
        let store = ConnectionStore(harness: RecordingHarness())
        let dispatcher = IntentDispatcher(harness: RecordingHarness())
        dispatcher.mode = .hardware   // 구독 즉시 현재 값으로 덮이는지 보려고 틀린 값에서 시작
        dispatcher.followConnectionMode(of: store)
        XCTAssertEqual(dispatcher.mode, .simulation)
    }

    func testFollowConnectionMode_온보드_라이브가_되면_보행모드_내려가면_드라이런() {
        let store = ConnectionStore(harness: RecordingHarness())
        let dispatcher = IntentDispatcher(harness: RecordingHarness())
        dispatcher.followConnectionMode(of: store)
        XCTAssertEqual(dispatcher.mode, .simulation)

        goOnboardLive(store)
        XCTAssertEqual(dispatcher.mode, .onboardWalk, "버스가 없어도 로봇이 연결됐으면 드라이런이 아니다")

        // disconnect() 는 UserDefaults(마지막 endpoint)를 건드리므로 온보드 업링크만 내린다.
        store.stopOnboardTelemetry()
        XCTAssertEqual(store.currentMode, .offline, "전제: 업링크 중지가 온보드 텔레메트리 모드를 내린다")
        XCTAssertEqual(dispatcher.mode, .simulation)
    }

    func testFollowConnectionMode_이미_보행모드인_store를_뒤늦게_따라가도_반영() {
        let dispatcher = IntentDispatcher(harness: RecordingHarness())
        dispatcher.followConnectionMode(of: makeWalkModeStore())
        XCTAssertEqual(dispatcher.mode, .onboardWalk)
    }

    func testConnectionModePublisher_바뀔_때만_새_값을_낸다() {
        let store = ConnectionStore(harness: RecordingHarness())
        var seen: [ConnectionMode] = []
        let subscription = store.connectionModePublisher.sink { seen.append($0) }
        goOnboardLive(store)
        store.ingestOnboardTelemetry(telemetry(1_400))   // 같은 모드 — 다시 내지 않는다
        subscription.cancel()
        XCTAssertEqual(seen, [.offline, .walk])
    }

    func testModeBadge_보행모드는_로봇_연결됨이라고_쓴다() throws {
        let dispatcher = IntentDispatcher(harness: RecordingHarness())
        dispatcher.followConnectionMode(of: makeWalkModeStore())

        let badge = try ModeBadge(dispatcher: dispatcher).inspect()
        let strings = badge.findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertEqual(strings, ["보행(온보드) · 로봇 연결됨"])

        let description = KoreanUX.Mode.onboardWalkDescription
        assertTrueInWalkMode(KoreanUX.Mode.onboardWalk)
        assertTrueInWalkMode(description)
        XCTAssertTrue(description.contains("로봇이 연결돼 있고 움직일 수 있어요"), description)
        XCTAssertTrue(description.contains("관절·자세 명령만 전송되지 않아요"), description)
        XCTAssertFalse(description.contains("명령이 실 로봇으로 전송되지 않아요"),
                       "드라이런 설명을 그대로 쓰면 보행 명령까지 안 나간다는 뜻이 된다")
    }

    // MARK: - 문구표 (KoreanUX.NoBus) — 보행 모드 쪽은 "미연결" 을 말하지 않는다

    func testNoBus_보행모드_문구는_미연결이라고_말하지_않는다() {
        let s = NoBusState.onboardWalk
        let texts = [
            KoreanUX.NoBus.tag(s),
            KoreanUX.NoBus.pilotActionBarSubtitle(s),
            KoreanUX.NoBus.armNotApplicable(s),
            KoreanUX.NoBus.armFellBackToPreview(s),
            KoreanUX.NoBus.armStageLabel(s),
            KoreanUX.NoBus.motionPreviewOnly("인사", s),
            KoreanUX.NoBus.poseSendSkipped("walk_ready", s),
            KoreanUX.NoBus.dpadStop(s),
            KoreanUX.NoBus.dpadDirectionUnavailable(s),
            KoreanUX.NoBus.walkPreflightLink(s),
            KoreanUX.NoBus.walkPreflightCradle(s),
            KoreanUX.NoBus.walkPoseNotSent("idle", s),
            KoreanUX.NoBus.walkCycleNotSent("제자리 걸음", s),
            KoreanUX.NoBus.posePreviewOnly("기본 자세", s),
            KoreanUX.NoBus.busOnlyQueryUnavailable("ping을 보낼", s),
            KoreanUX.NoBus.busOnlyReadUnavailable(s),
            KoreanUX.NoBus.jointMoveNotSent(joint: "왼쪽 어깨", position: 2048, s),
            KoreanUX.NoBus.torqueNotSent(s),
            KoreanUX.NoBus.wakeUpNotSent(s),
            KoreanUX.NoBus.sleepNotSent(s),
        ]
        for text in texts {
            assertTrueInWalkMode(text)
            XCTAssertTrue(text.contains("보행") || text.contains("SSH 온보드"),
                          "어느 상태인지 말해야 한다: \(text)")
        }
    }

    func testNoBus_보행모드에서_멈추지_못하는_버튼은_그_사실과_대안을_말한다() {
        let stop = KoreanUX.NoBus.dpadStop(.onboardWalk)
        XCTAssertTrue(stop.contains("Stop 미전송"), stop)
        XCTAssertTrue(stop.contains("긴급 정지"), stop)

        let sleep = KoreanUX.NoBus.sleepNotSent(.onboardWalk)
        XCTAssertTrue(sleep.contains("보내지 않았어요"), sleep)
        XCTAssertTrue(sleep.contains("긴급 정지"), sleep)
        XCTAssertFalse(sleep.contains(KoreanUX.Motion.sleepStart),
                       "'앉을게요' 라고 하면 로봇이 멈춘 것처럼 들린다")
    }

    func testNoBus_미연결_문구는_드라이런_표기를_유지() {
        let s = NoBusState.notConnected
        XCTAssertEqual(KoreanUX.NoBus.tag(s), "[드라이런]")
        XCTAssertEqual(KoreanUX.NoBus.pilotActionBarSubtitle(s), "드라이런 — 실 로봇 미연결 (자세 기구학 미리보기만)")
        XCTAssertEqual(KoreanUX.NoBus.armNotApplicable(s), "드라이런 모드 — ARM 불필요, 버튼 누르면 기구학 미리보기")
        XCTAssertEqual(KoreanUX.NoBus.armStageLabel(s), "드라이런 준비 — 실 로봇 미연결")
        XCTAssertEqual(KoreanUX.NoBus.motionPreviewOnly("인사", s), "인사 — 기구학 미리보기 (실 로봇 미연결, 명령 미전송)")
        XCTAssertEqual(KoreanUX.NoBus.dpadStop(s), "Stop 드라이런 — 실 로봇 미연결 (walkReady 시각만)")
        XCTAssertEqual(KoreanUX.NoBus.walkPreflightLink(s), "드라이런 모드 — 실 로봇 미연결, 명령 미전송")
        XCTAssertEqual(KoreanUX.NoBus.walkPreflightCradle(s), "드라이런 모드 — 거치 확인 불필요")
        XCTAssertEqual(KoreanUX.NoBus.walkPoseNotSent("idle", s), "ℹ️ 드라이런 모드 — 로봇 미연결, 명령 미전송 (idle)")
        XCTAssertEqual(KoreanUX.NoBus.walkCycleNotSent("제자리 걸음", s),
                       "🛑 드라이런만 — 로봇 미연결. 제자리 걸음 보행 신호는 송출 안 됨. 사이드바에서 연결 후 재시도")
        XCTAssertEqual(KoreanUX.NoBus.torqueNotSent(s), "로봇이 연결되어 있지 않아 토크 명령을 보내지 않았어요.")
    }

    /// 상태를 알 수 없는 순수 값의 메시지는 두 상태 모두에서 참인 말만 한다.
    func testPure_결과_메시지는_로봇_미연결이라고_단정하지_않는다() {
        let pose = ConnectionStore.PoseApplyResult.notConnected.userMessage
        XCTAssertEqual(pose, "관절 버스 미연결 — 자세 명령 미전송, 기구학 미리보기만 실행됨")
        let walk = WalkLabSession.WalkPreflightFailure(cause: .noConnection).userMessage
        XCTAssertEqual(walk, "ℹ️ 관절 버스 미연결 — Mac 보행 cycle 미실행 (명령 미전송)")
        for text in [pose, walk] {
            XCTAssertFalse(text.contains("로봇 미연결"), text)
            XCTAssertFalse(text.contains("드라이런"), text)
        }
    }

    // MARK: - 대화 응답 (IntentDispatcher) — 보행 모드 store 를 실제로 물린다

    private func speak(_ tool: ForgeTool, args: [String: ArgValue] = [:],
                       store: ConnectionStore) async throws -> String {
        let dispatcher = IntentDispatcher(harness: RecordingHarness())
        dispatcher.connectionStore = store
        let plan = CommandPlan(tool: tool, args: args, speak: "", needs_confirmation: false)
        return try await dispatcher.execute(plan).speak
    }

    func testDispatcher_보행모드_응답은_미연결_드라이런이라고_하지_않는다() async throws {
        let store = makeWalkModeStore()
        let cases: [(ForgeTool, [String: ArgValue])] = [
            (.wake_up, [:]),
            (.sleep, [:]),
            (.ping, [:]),
            (.scan, [:]),
            (.board_snapshot, [:]),
            (.joint_state, [:]),
            (.joint_torque, ["id": .string("all")]),
            (.joint_set_position, ["id": .int(1), "position": .int(2048)]),
            (.apply_named_pose, ["pose_id": .string("idle")]),
        ]
        for (tool, args) in cases {
            let text = try await speak(tool, args: args, store: store)
            assertTrueInWalkMode(text)
            XCTAssertTrue(text.contains("보행"), "\(tool): \(text)")
        }
        XCTAssertNil(store.bus, "어느 도구도 버스를 만들지 않았다")
    }

    func testDispatcher_보행모드_sleep은_멈췄다고_말하지_않는다() async throws {
        let text = try await speak(.sleep, store: makeWalkModeStore())
        XCTAssertEqual(text, KoreanUX.NoBus.sleepNotSent(.onboardWalk))
        XCTAssertTrue(text.hasPrefix("[미전송 · 보행 모드] "), text)
    }

    func testDispatcher_오프라인_store_응답은_종전_드라이런_문구() async throws {
        let store = ConnectionStore(harness: RecordingHarness())
        let wake = try await speak(.wake_up, store: store)
        XCTAssertEqual(wake, "[드라이런] " + KoreanUX.Motion.wakeUpStart)
        let ping = try await speak(.ping, store: store)
        XCTAssertEqual(ping, "로봇이 연결되어 있지 않아요. 드라이런 모드에서는 ping을 보낼 수 없어요.")
        let pose = try await speak(.apply_named_pose, args: ["pose_id": .string("idle")], store: store)
        XCTAssertTrue(pose.hasSuffix("기구학 미리보기만 진행 (실 로봇 미연결 — 명령 미전송)"), pose)
    }

    // MARK: - Pilot (TeleopChannel · ActionBar)

    private func makeChannel(store: ConnectionStore) -> (TeleopChannel, PilotSafetyGate) {
        let channel = TeleopChannel()
        let gate = PilotSafetyGate(harness: RecordingHarness())
        channel.attach(store: store, gate: gate)
        return (channel, gate)
    }

    func testTeleopChannel_보행모드_arm은_게이트를_열지_않고_로봇_연결됨을_말한다() async {
        let store = makeWalkModeStore()
        let (channel, gate) = makeChannel(store: store)

        await channel.arm()

        XCTAssertFalse(gate.armed, "문구만 바뀐다 — 버스 없이 ARM 되지 않는 동작은 그대로")
        XCTAssertEqual(channel.armStage, .simReady)
        XCTAssertEqual(channel.noBusState, .onboardWalk)
        XCTAssertEqual(channel.lastToast, KoreanUX.NoBus.armNotApplicable(.onboardWalk))
        assertTrueInWalkMode(channel.lastToast)
    }

    func testTeleopChannel_오프라인_arm은_종전_드라이런_문구() async {
        let store = ConnectionStore(harness: RecordingHarness())
        // gate 는 channel 이 weak 로 잡는다 — 버리면 arm() 이 아무것도 하지 않고 돌아간다.
        let (channel, gate) = makeChannel(store: store)
        await channel.arm()
        XCTAssertFalse(gate.armed)
        XCTAssertEqual(channel.noBusState, .notConnected)
        XCTAssertEqual(channel.lastToast, "드라이런 모드 — ARM 불필요, 버튼 누르면 기구학 미리보기")
    }

    func testTeleopChannel_보행모드_sendPose는_버스가_없어서라고_말한다() async {
        let store = makeWalkModeStore()
        let (channel, gate) = makeChannel(store: store)

        let sent = await channel.sendPose(.walkReady, label: "walk_ready")
        XCTAssertFalse(gate.armed)

        XCTAssertFalse(sent)
        XCTAssertEqual(channel.lastError, "보행(온보드) 모드 — 관절 버스가 없어 'walk_ready' 송출 skip")
        assertTrueInWalkMode(channel.lastError)
    }

    func testTeleopChannel_store가_없으면_notConnected() {
        XCTAssertEqual(TeleopChannel().noBusState, .notConnected)
    }

    func testPilotActionBar_보행모드_부제는_로봇_연결됨() throws {
        let store = makeWalkModeStore()
        let (channel, gate) = makeChannel(store: store)
        let view = PilotActionBar(channel: channel, gate: gate, flags: .v1_0)
            .environmentObject(store)

        let strings = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        XCTAssertTrue(strings.contains(KoreanUX.NoBus.pilotActionBarSubtitle(.onboardWalk)),
                      "보행 모드 부제 없음. 실제: \(strings)")
        XCTAssertFalse(strings.contains { $0.contains("드라이런") || $0.contains("실 로봇 미연결") },
                       "실제: \(strings)")
    }

    func testPilotActionBar_오프라인_부제는_드라이런() throws {
        let store = ConnectionStore(harness: RecordingHarness())
        let (channel, gate) = makeChannel(store: store)
        let view = PilotActionBar(channel: channel, gate: gate, flags: .v1_0)
            .environmentObject(store)

        let strings = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }

        XCTAssertTrue(strings.contains("드라이런 — 실 로봇 미연결 (자세 기구학 미리보기만)"), "실제: \(strings)")
    }

    // MARK: - 자동 튜닝 안내 (리뷰 지적: "SIM 모드" · "(SIM)")

    func testGyroCorrector_자동반영_문구는_SIM이라_부르지_않는다() {
        let text = GyroCorrectorCopy.autoApplyWhenNotOnRobot
        XCTAssertFalse(text.contains("SIM"), text)
        XCTAssertFalse(text.contains("시뮬"), text)
        XCTAssertTrue(text.contains("실 로봇에 송출하지 않는"), text)
        XCTAssertTrue(text.contains("Mac 보정기"), text)
    }
}
