import XCTest
@testable import ForgeCore
@testable import DarwinForgeUI

/// `MotionSendController` — Motion Studio 가 로봇 송신을 시작하고, 멈추고, 확인받고,
/// 거부를 보여 주는 흐름.
///
/// 처음 구현에서는 이 흐름이 `MotionStudioView` 안에 있어 테스트가 없었고, 리뷰가
/// 찾은 문제(화면을 떠나도 계속 송신, Space 로 안 멈춤, E-STOP 뒤 슬라이더 송신,
/// HighRisk 키프레임 무확인 송신, LIVE 편집이 INVALID 관절을 보냄)가 전부 여기였다.
/// 게이트는 실제 Rust 게이트(FFI)다.
@MainActor
final class MotionSendControllerTests: XCTestCase {

    // MARK: - Fixtures

    private let noInterlock: MotionSendController.Interlock = { false }

    private let legs: Set<JointID> = Set(JointID.allCases.filter {
        $0.bodyPart == .rightLeg || $0.bodyPart == .leftLeg
    })

    /// 1 초짜리 느린 상체 동작 — 도중에 멈출 시간이 충분하다 (약 62 프레임).
    private func longPage(safety: MotionSafetyClass = .safe) -> MotionPage {
        MotionPage(id: 50, name: "long", steps: [
            .from(pose: RobotPose.center.with(.headPan, raw: 2300), playMs: 496),
            .from(pose: RobotPose.center, playMs: 496),
        ], safetyClass: safety)
    }

    /// 96 ms 짜리 — 끝까지 보내는 테스트용.
    private func shortPage(safety: MotionSafetyClass = .safe) -> MotionPage {
        MotionPage(id: 51, name: "short", steps: [
            .from(pose: RobotPose.center.with(.headPan, raw: 2080), playMs: 48),
            .from(pose: RobotPose.center, playMs: 48),
        ], safetyClass: safety)
    }

    private func assertNoWrites(_ bus: MockBus, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(bus.batchPositionCalls.count, 0, "sync writes", file: file, line: line)
        XCTAssertEqual(bus.positionWrites.count, 0, "position writes", file: file, line: line)
        XCTAssertEqual(bus.torqueWrites.count, 0, "torque writes", file: file, line: line)
    }

    /// 프레임이 `count` 개 나갈 때까지 기다린다 (최대 2 초).
    private func waitForFrames(_ count: Int, on bus: MockBus) async {
        for _ in 0..<400 where bus.batchPositionCalls.count < count {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // MARK: - 정지

    func testStopHaltsARunningPage() async {
        let bus = MockBus()
        let send = MotionSendController()
        let total = MotionFramePlan.build(page: longPage(), startPose: RobotPose.center.positions).frames.count
        send.runPage(longPage(), mask: [], on: bus, interlock: noInterlock)
        XCTAssertTrue(send.isSending, "시작 요청 직후부터 송신 중이다")
        await waitForFrames(3, on: bus)

        send.stop()
        await send.waitUntilIdle()

        XCTAssertFalse(send.isSending)
        XCTAssertGreaterThanOrEqual(bus.batchPositionCalls.count, 3)
        XCTAssertLessThan(bus.batchPositionCalls.count, total, "정지 뒤에는 남은 프레임이 나가지 않는다")
        let afterStop = bus.batchPositionCalls.count
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(bus.batchPositionCalls.count, afterStop)
        XCTAssertNil(send.sheet, "사용자가 멈춘 것은 거부가 아니다")
    }

    /// 화면을 떠나면 멈춘다 — 실행 Task 가 아직 본문에 들어가기 전이어도.
    ///
    /// `executor.cancel()` 만으로는 이 경우를 못 막는다: `run` 이 시작하면서 취소
    /// 플래그를 지우기 때문이다. 컨트롤러가 Task 자체를 취소한다.
    func testLeavingTheViewRightAfterStartingSendsNothing() async {
        let bus = MockBus()
        let send = MotionSendController()
        send.runPage(longPage(), mask: [], on: bus, interlock: noInterlock)
        send.viewDisappeared()   // 같은 턴 — Task 는 아직 한 줄도 돌지 않았다.
        await send.waitUntilIdle()
        XCTAssertFalse(send.isSending)
        assertNoWrites(bus)
    }

    func testLeavingTheViewMidRunStopsTheStream() async {
        let bus = MockBus()
        let send = MotionSendController()
        let total = MotionFramePlan.build(page: longPage(), startPose: RobotPose.center.positions).frames.count
        send.runPage(longPage(), mask: [], on: bus, interlock: noInterlock)
        await waitForFrames(2, on: bus)
        send.viewDisappeared()
        await send.waitUntilIdle()
        XCTAssertLessThan(bus.batchPositionCalls.count, total)
    }

    /// `viewDisappeared()` 가 불리지 않더라도, 컨트롤러(= view 의 StateObject)가
    /// 해제되면 송신이 멈춘다. 실행 Task 는 컨트롤러를 붙잡지 않는다.
    func testReleasingTheControllerStopsTheStream() async {
        let bus = MockBus()
        let total = MotionFramePlan.build(page: longPage(), startPose: RobotPose.center.positions).frames.count
        var send: MotionSendController? = MotionSendController()
        weak var weakSend = send
        send?.runPage(longPage(), mask: [], on: bus, interlock: { false })
        await waitForFrames(2, on: bus)

        send = nil
        XCTAssertNil(weakSend, "실행 중인 Task 가 컨트롤러를 살려 두면 안 된다")
        try? await Task.sleep(nanoseconds: 150_000_000)
        let settled = bus.batchPositionCalls.count
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(bus.batchPositionCalls.count, settled, "해제 뒤에도 프레임이 계속 나간다")
        XCTAssertLessThan(settled, total)
    }

    // MARK: - Space / ▶ 의 의미

    /// 로봇으로 보내는 중에는 재생/일시정지 버튼(Space)이 "정지" 다 — 미리보기
    /// player 의 상태와 무관하게.
    func testPlayPauseStopsTheRobotRunFirst() {
        typealias C = MotionSendController
        XCTAssertEqual(C.playPauseAction(robotRunActive: true, previewPlaying: false), .stopRobotRun)
        XCTAssertEqual(C.playPauseAction(robotRunActive: true, previewPlaying: true), .stopRobotRun)
        XCTAssertEqual(C.playPauseAction(robotRunActive: false, previewPlaying: true), .pausePreview)
        XCTAssertEqual(C.playPauseAction(robotRunActive: false, previewPlaying: false), .startPlayback)
    }

    /// 로봇으로 보내는 중에는 ▶ 가 미리보기도 새 실행도 시작하지 않는다.
    func testPlaybackGoesNowhereWhileSending() async {
        let bus = MockBus()
        let send = MotionSendController()
        XCTAssertEqual(send.playbackRoute(live: false, hasBus: true), .preview)
        XCTAssertEqual(send.playbackRoute(live: true, hasBus: true), .robot)
        XCTAssertEqual(send.playbackRoute(live: true, hasBus: false), .preview, "버스가 없으면 미리보기")

        send.runPage(longPage(), mask: [], on: bus, interlock: noInterlock)
        XCTAssertEqual(send.playbackRoute(live: false, hasBus: true), .none)
        XCTAssertEqual(send.playbackRoute(live: true, hasBus: true), .none)

        // 실행 중의 두 번째 실행 요청은 무시된다.
        let other = MockBus()
        send.runPage(shortPage(), mask: [], on: other, interlock: noInterlock)
        send.stop()
        await send.waitUntilIdle()
        assertNoWrites(other)
        XCTAssertEqual(send.playbackRoute(live: false, hasBus: true), .preview)
    }

    // MARK: - 도중 중단 안내

    /// 인터록이 실행을 도중에 끊으면 안내가 남는다 — 종전에는 아무 표시 없이 끝났다.
    func testInterlockAbortMidRunLeavesANotice() async {
        let bus = MockBus()
        let send = MotionSendController()
        var tripped = false
        send.runPage(longPage(), mask: [], on: bus, interlock: { tripped })
        await waitForFrames(2, on: bus)
        tripped = true
        await send.waitUntilIdle()
        XCTAssertEqual(send.notice, MotionSendController.interlockAbortNotice)
    }

    /// 사용자가 멈춘 것은 안내하지 않는다 (본인이 방금 누른 것이다).
    func testUserStopLeavesNoAbortNotice() async {
        let bus = MockBus()
        let send = MotionSendController()
        send.runPage(longPage(), mask: [], on: bus, interlock: { false })
        await waitForFrames(2, on: bus)
        send.stop()
        await send.waitUntilIdle()
        XCTAssertNil(send.notice)
    }

    // MARK: - 인터록

    private final class FakeLink: MotionSendInterlockSource {
        var emergencyStopActive = false
        var bus: (any BusInterface)?
        var motionSendWalkActive = false
    }

    func testInterlockCoversEStopBusChangeWalkingAndALostStore() {
        let bus = MockBus()
        var link: FakeLink? = FakeLink()
        link?.bus = bus
        let interlock = MotionSendController.interlock(for: link!, bus: bus)
        XCTAssertFalse(interlock(), "정상 — 보낼 수 있다")

        link?.emergencyStopActive = true
        XCTAssertTrue(interlock(), "E-STOP 래치")
        link?.emergencyStopActive = false

        link?.motionSendWalkActive = true
        XCTAssertTrue(interlock(), "같은 버스로 보행 중")
        link?.motionSendWalkActive = false

        link?.bus = MockBus()
        XCTAssertTrue(interlock(), "재연결 — 다른 버스 인스턴스")
        link?.bus = nil
        XCTAssertTrue(interlock(), "연결 끊김")
        link?.bus = bus
        XCTAssertFalse(interlock())

        link = nil
        XCTAssertTrue(interlock(), "물어볼 곳이 없으면 보내지 않는다")
    }

    /// 통합 리뷰 수정 — 보행이 아니어도 같은 서보를 움직이는 송신자가 있으면 막는다.
    /// 종전 조건은 `isWalkActive` 뿐이라 자동 기립 중에도 Motion Studio 프레임이 나갔다.
    func testOtherWriterTermCoversAutoRecoveryAndSmoothPoseMove() {
        typealias S = ConnectionStore
        XCTAssertFalse(S.motionSendBlockedByOtherWriter(
            walkActive: false, recoveryPhase: .idle, movingPose: false))
        XCTAssertTrue(S.motionSendBlockedByOtherWriter(
            walkActive: true, recoveryPhase: .idle, movingPose: false))
        XCTAssertTrue(S.motionSendBlockedByOtherWriter(
            walkActive: false, recoveryPhase: .idle, movingPose: true))
        let busy: [AutoFallRecovery.RecoveryPhase] =
            [.fallen(.forward), .fallen(.backward), .settling, .gettingUp, .done, .failed]
        for phase in busy {
            XCTAssertTrue(S.motionSendBlockedByOtherWriter(
                walkActive: false, recoveryPhase: phase, movingPose: false),
                "자동 기립 단계 \(phase) 에서는 보내지 않는다")
        }
    }

    /// 실제 `ConnectionStore` 가 그 항을 보행 세션의 기립 단계에서 가져온다 (배선 확인).
    func testRealStoreInterlockTripsWhileAutoRecoveryRuns() {
        let store = ConnectionStore(harness: RecordingHarness())
        let session = WalkLabSession()
        store.walkSession = session
        XCTAssertFalse(store.motionSendWalkActive)
        session.autoRecoveryPhase = .gettingUp
        XCTAssertTrue(store.motionSendWalkActive, "자동 기립 중")
        session.autoRecoveryPhase = .idle
        XCTAssertFalse(store.motionSendWalkActive)
    }

    /// 실제 `ConnectionStore` 의 E-STOP 래치가 인터록으로 이어진다.
    func testConnectionStoreEStopLatchInterlocksSending() {
        let store = ConnectionStore(harness: RecordingHarness())
        let bus = MockBus()
        store.bus = bus
        let interlock = MotionSendController.interlock(for: store, bus: bus)
        let send = MotionSendController()

        send.applyPose(.center.with(.headPan, raw: 2100), of: nil, stepIndex: 0,
                       mask: [], on: bus, interlock: interlock)
        XCTAssertEqual(bus.batchPositionCalls.count, 1, "래치가 없으면 나간다")

        bus.resetRecordedWrites()
        store._setEmergencyStopActive(true)
        send.applyPose(.center.with(.headPan, raw: 2150), of: nil, stepIndex: 0,
                       mask: [], on: bus, interlock: interlock)
        assertNoWrites(bus)
        XCTAssertEqual(send.sheet?.kind, .refused, "왜 안 나갔는지 보여 준다")
        XCTAssertEqual(send.sheet?.summary.contains("E-STOP"), true)
    }

    func testEStopBlocksAPageRunBeforeAnyWrite() async {
        let bus = MockBus()
        let send = MotionSendController()
        send.runPage(shortPage(), mask: [], on: bus, interlock: { true })
        await send.waitUntilIdle()
        assertNoWrites(bus)
        XCTAssertEqual(send.sheet?.kind, .refused)
        XCTAssertFalse(send.isSending)
    }

    // MARK: - HighRisk 확인

    func testHighRiskPageWaitsForConfirmationAndCancelSendsNothing() async {
        let bus = MockBus()
        let send = MotionSendController()
        send.runPage(shortPage(safety: .highRisk), mask: [], on: bus, interlock: noInterlock)
        await send.waitUntilIdle()
        guard case .run = send.pendingConfirmation else {
            return XCTFail("확인 대기여야 한다: \(String(describing: send.pendingConfirmation))")
        }
        assertNoWrites(bus)
        XCTAssertNil(send.sheet, "확인 요청은 거부 sheet 가 아니다")

        send.cancelPending()
        await send.waitUntilIdle()
        XCTAssertNil(send.pendingConfirmation)
        assertNoWrites(bus)
    }

    func testConfirmingAHighRiskPageRunsIt() async {
        let bus = MockBus()
        let send = MotionSendController()
        send.runPage(shortPage(safety: .highRisk), mask: [], on: bus, interlock: noInterlock)
        await send.waitUntilIdle()
        send.confirmPending(on: bus, interlock: noInterlock)
        await send.waitUntilIdle()
        XCTAssertNil(send.pendingConfirmation)
        XCTAssertGreaterThan(bus.batchPositionCalls.count, 0)
        XCTAssertNil(send.notice, "방금 확인한 high_risk 를 다시 알리지 않는다")
    }

    /// HighRisk 페이지의 키프레임을 "로봇에 적용" · LIVE 편집으로 보낼 때도 확인을
    /// 거친다. 확인은 그 페이지에 한해 유지되고, 다른 페이지의 자세를 보내면 사라진다.
    func testHighRiskPoseNeedsConfirmationOncePerPage() {
        let bus = MockBus()
        let send = MotionSendController()
        let kick = shortPage(safety: .highRisk)
        var other = shortPage()
        other.id = 52
        other.name = "wave"
        let pose = RobotPose.center.with(.headPan, raw: 2100)

        send.applyPose(pose, of: kick, stepIndex: 0, mask: [], on: bus, interlock: noInterlock)
        guard case .pose = send.pendingConfirmation else { return XCTFail("확인 대기여야 한다") }
        assertNoWrites(bus)

        // 슬라이더를 더 끌면 대기 중인 자세가 마지막 것으로 바뀐다 — 여전히 0회.
        let latest = RobotPose.center.with(.headPan, raw: 2140)
        send.applyPose(latest, of: kick, stepIndex: 0, mask: [], on: bus, interlock: noInterlock)
        assertNoWrites(bus)

        send.confirmPending(on: bus, interlock: noInterlock)
        XCTAssertEqual(bus.batchPositionCalls.count, 1)
        XCTAssertEqual(bus.batchPositionCalls[0].first { $0.joint == .headPan }?.raw, 2140,
                       "확인하면 마지막 자세가 나간다")

        // 같은 페이지 — 다시 묻지 않는다.
        send.applyPose(pose, of: kick, stepIndex: 0, mask: [], on: bus, interlock: noInterlock)
        XCTAssertEqual(bus.batchPositionCalls.count, 2)
        XCTAssertNil(send.pendingConfirmation)

        // 다른 페이지를 거쳐 돌아오면 다시 묻는다.
        send.applyPose(pose, of: other, stepIndex: 0, mask: [], on: bus, interlock: noInterlock)
        XCTAssertEqual(bus.batchPositionCalls.count, 3)
        send.applyPose(pose, of: kick, stepIndex: 0, mask: [], on: bus, interlock: noInterlock)
        XCTAssertEqual(bus.batchPositionCalls.count, 3, "확인이 풀렸으므로 나가지 않는다")
        guard case .pose = send.pendingConfirmation else { return XCTFail("다시 확인 대기여야 한다") }

        // 화면을 떠나면 대기도 사라진다.
        send.viewDisappeared()
        XCTAssertNil(send.pendingConfirmation)
    }

    // MARK: - LIVE 편집과 INVALID 관절

    /// 팔만 쓰는 페이지(다리 INVALID)에서 팔 슬라이더를 움직여도 다리로는 아무것도
    /// 나가지 않는다 — 몇 번을 움직여도.
    ///
    /// 종전: LIVE 편집은 `saveCurrentStepFromPose` 를 먼저 부르는데, 그 함수가 표시값
    /// (INVALID → 2048)으로 step 전체를 다시 만들어 다리 슬롯이 유효한 2048 이 됐다.
    /// 그 뒤 계산한 "INVALID 관절" 은 빈 집합이어서 다리가 2048 로 명령됐다.
    func testLiveEditOfAnArmsOnlyPageNeverCommandsTheLegs() {
        var step = MotionStep.from(pose: RobotPose.center.with(.rElbow, raw: 2200), playMs: 256)
        for j in legs { step.positions[Int(j.rawValue)] = MotionStep.invalidBitMask }
        let doc = MotionDocumentStore(initialMotion: MotionDoc(pages: [
            MotionPage(id: 1, name: "arms only", steps: [step])
        ]))
        let bus = MockBus()
        // 로봇은 walkReady 로 서 있다 — 다리가 2048 에서 멀다.
        for (j, raw) in RobotPose.walkReady.positions { bus.seedPosition(j, raw: UInt16(raw)) }
        bus.seedPosition(.rElbow, raw: 2200)
        let send = MotionSendController()

        // MotionStudioView.onPoseEdit 와 같은 순서: 화면 자세 → 저장 → 송신. 두 번 민다.
        var shown = doc.motion.pages[0].steps[0].toPose()
        for raw in [2230, 2260] {
            shown = shown.with(.rElbow, raw: raw)
            MotionPageActions.saveCurrentStepFromPose(shown, in: doc)
            send.applyPose(shown, of: doc.motion.pages[0], stepIndex: doc.selectedStep,
                           mask: [], on: bus, interlock: noInterlock)
        }

        XCTAssertNil(send.sheet, "다리 때문에 거부되지도 않는다: \(send.sheet?.summary ?? "")")
        XCTAssertEqual(bus.batchPositionCalls.count, 2)
        XCTAssertTrue(bus.positionWrites.allSatisfy { !legs.contains($0.joint) }, "다리로 간 쓰기가 있다")
        XCTAssertEqual(bus.batchPositionCalls.last?.first { $0.joint == .rElbow }?.raw, 2260)
        let saved = doc.motion.pages[0].steps[0]
        XCTAssertEqual(MotionFramePlan.flaggedJoints(in: saved), legs, "저장된 step 의 다리는 여전히 INVALID")
        XCTAssertEqual(saved.raw(for: .rElbow), 2260)
    }

    // MARK: - 거부 · 권고 · 오류 표시

    func testRefusedRunShowsTheGateReport() async {
        let bus = MockBus()
        let send = MotionSendController()
        var bad = shortPage()
        bad.steps[0].positions[Int(JointID.headTilt.rawValue)] = 3000
        send.runPage(bad, mask: [], on: bus, interlock: noInterlock)
        await send.waitUntilIdle()
        assertNoWrites(bus)
        XCTAssertEqual(send.sheet?.kind, .refused)
        XCTAssertEqual(send.sheet?.report?.hardFindings.contains { $0.rule == .jointLimit }, true)
    }

    /// 막지 않는 소견도 조용히 사라지지 않는다 — 보낸 뒤 한 줄로 알린다.
    func testCompletedRunSurfacesAdvisoryFindings() async {
        let bus = MockBus()
        let send = MotionSendController()
        send.runPage(shortPage(safety: .caution), mask: [], on: bus, interlock: noInterlock)
        await send.waitUntilIdle()
        XCTAssertGreaterThan(bus.batchPositionCalls.count, 0)
        XCTAssertEqual(send.notice?.contains("주의(Caution)"), true, "\(send.notice ?? "nil")")

        send.dismissNotice()
        XCTAssertNil(send.notice)
        send.runPage(shortPage(), mask: [], on: bus, interlock: noInterlock)
        await send.waitUntilIdle()
        XCTAssertNil(send.notice, "소견이 없으면 알림도 없다")
    }

    func testBusErrorIsReported() async {
        let bus = MockBus()
        bus.failNextSetPositions = true
        let send = MotionSendController()
        send.runPage(shortPage(), mask: [], on: bus, interlock: noInterlock)
        await send.waitUntilIdle()
        XCTAssertNotNil(send.busError)
        XCTAssertFalse(send.isSending)
    }

    // MARK: - 검사 (로봇 연결 없이)

    /// "검사" 버튼: 버스 없이 게이트 결과를 보여 준다. 진입은 보지 못했다고 말한다.
    func testInspectShowsTheReportWithoutARobot() {
        let send = MotionSendController()
        var bad = shortPage()
        bad.steps[0].positions[Int(JointID.headTilt.rawValue)] = 3000

        send.inspect(bad, mask: [])
        XCTAssertEqual(send.sheet?.kind, .inspection)
        XCTAssertEqual(send.sheet?.report?.hardFindings.contains { $0.rule == .jointLimit }, true)
        XCTAssertEqual(send.sheet?.report?.entryChecked, false)
        XCTAssertEqual(send.sheet?.summary.contains("보낼 때"), true, "진입은 보낼 때 검사한다고 알린다")
        XCTAssertEqual(send.sheet?.summary.contains("걸렸습니다"), true)

        send.inspect(shortPage(), mask: [])
        XCTAssertEqual(send.sheet?.summary.contains("막는 소견이 없습니다"), true)

        send.inspect(shortPage(safety: .highRisk), mask: [])
        XCTAssertEqual(send.sheet?.summary.contains("확인을 묻습니다"), true)
        XCTAssertFalse(send.isSending)
    }
}
