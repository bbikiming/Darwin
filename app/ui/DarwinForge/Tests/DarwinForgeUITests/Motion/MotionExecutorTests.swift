import XCTest
@testable import ForgeCore
@testable import DarwinForgeUI

/// `MotionExecutor` — Motion Studio 의 단일 보호 송신 경로.
///
/// 수용 기준 (roadmap A02, MockBus):
/// - 한 번의 실행이 프레임당 정확히 한 번의 sync-write, 단일 관절 위치 쓰기 0회.
/// - 마스크된 ID 로 가는 쓰기 0회.
/// - 한계 위반 / 0 ms 점프 / 2000 카운트 진입 점프 → 버스 쓰기 0회.
/// - HighRisk 는 확인 없이 송신되지 않는다.
///
/// 게이트는 mock 이 아니라 실제 Rust 게이트(FFI)다 — 여기서 통과/거부가 갈리는 것은
/// 진짜 판정이다. 프레임 간격은 실제 `Task.sleep` 이라 페이지를 짧게 잡았다.
@MainActor
final class MotionExecutorTests: XCTestCase {

    // MARK: - Fixtures

    /// 모든 관절 2048 에서 시작하는 짧은 3-step 상체 동작 (총 96 ms).
    private func shortPage(safety: MotionSafetyClass = .safe) -> MotionPage {
        func step(_ overrides: [JointID: Int], playMs: Int = 32) -> MotionStep {
            .from(pose: RobotPose.center.with(overrides), playMs: playMs)
        }
        return MotionPage(id: 100, name: "short", steps: [
            step([.rShoulderPitch: 2060]),
            step([.rShoulderPitch: 2100, .headPan: 2080]),
            step([:]),
        ], safetyClass: safety)
    }

    private func singleWrites(_ bus: MockBus) -> Int {
        // MockBus.setPositions 는 batch 와 positionWrites 양쪽에 기록하고,
        // setPosition 은 positionWrites 에만 기록한다 — 차이가 단일 관절 쓰기 수.
        bus.positionWrites.count - bus.batchPositionCalls.reduce(0) { $0 + $1.count }
    }

    private func assertNoWrites(_ bus: MockBus, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(bus.batchPositionCalls.count, 0, "sync writes", file: file, line: line)
        XCTAssertEqual(bus.positionWrites.count, 0, "position writes", file: file, line: line)
        XCTAssertEqual(bus.speedWrites.count, 0, "speed writes", file: file, line: line)
        XCTAssertEqual(bus.torqueWrites.count, 0, "torque writes", file: file, line: line)
        XCTAssertEqual(bus.pGainWrites.count, 0, "gain writes", file: file, line: line)
    }

    private func hardRules(_ outcome: MotionExecutor.Outcome) -> [MotionGateRule] {
        guard case .refused(.hardFindings(let report)) = outcome else { return [] }
        return report.hardFindings.map(\.rule)
    }

    // MARK: - 프레임당 sync-write 1회

    func testRunSendsExactlyOneSyncWritePerFrameAndNoSingleJointWrites() async {
        let bus = MockBus()
        let page = shortPage()
        let plan = MotionFramePlan.build(page: page, startPose: RobotPose.center.positions)
        XCTAssertGreaterThan(plan.frames.count, 3, "전제: 보간 프레임이 실제로 여러 개다")

        let outcome = await MotionExecutor().run(.init(page: page), on: bus)

        guard case .completed(let sent, let report) = outcome else {
            return XCTFail("expected completed, got \(outcome)")
        }
        XCTAssertEqual(sent, plan.frames.count)
        XCTAssertEqual(bus.batchPositionCalls.count, plan.frames.count, "프레임당 sync-write 정확히 1회")
        XCTAssertEqual(singleWrites(bus), 0, "단일 관절 위치 쓰기 0회")
        XCTAssertTrue(report.entryChecked, "진입 전이를 실제로 검사했다")
        // 보낸 내용이 계획과 같다 (검사한 것 == 보낸 것).
        for (call, frame) in zip(bus.batchPositionCalls, plan.frames) {
            XCTAssertEqual(call.map(\.joint), frame.targets.map(\.joint))
            XCTAssertEqual(call.map(\.raw), frame.targets.map(\.raw))
        }
        // 마지막 프레임은 마지막 step 의 목표에 정확히 도달한다.
        let last = try? XCTUnwrap(bus.batchPositionCalls.last)
        XCTAssertEqual(last?.first { $0.joint == .rShoulderPitch }?.raw, 2048)
        XCTAssertEqual(last?.count, 20)
    }

    /// 출발점은 `.walkReady` 가정이 아니라 로봇의 지금 자세다.
    func testRunInterpolatesFromThePresentPoseNotFromWalkReady() async {
        let bus = MockBus()
        bus.seedPosition(.headPan, raw: 2000)
        var page = MotionPage(id: 1, name: "head", steps: [
            .from(pose: RobotPose.center.with(.headPan, raw: 2100), playMs: 64)
        ])
        // 머리만 보낸다.
        page = MotionFramePlan.masking(page, mask: Set(JointID.allCases).subtracting([.headPan]))

        let outcome = await MotionExecutor().run(.init(page: page), on: bus)
        guard case .completed = outcome else { return XCTFail("\(outcome)") }
        let pans = bus.batchPositionCalls.compactMap { $0.first { $0.joint == .headPan }?.raw }
        XCTAssertEqual(pans.count, 4, "64 ms / 16 ms")
        XCTAssertEqual(pans.last, 2100)
        XCTAssertTrue(pans.allSatisfy { $0 > 2000 && $0 <= 2100 }, "2000 → 2100 사이에서만 움직인다: \(pans)")
        XCTAssertEqual(pans, pans.sorted(), "단조 증가")
    }

    // MARK: - 거부: 버스 쓰기 0회

    func testJointLimitViolationIsRefusedWithZeroBusWrites() async {
        let bus = MockBus()
        var page = shortPage()
        page.steps[1].positions[Int(JointID.headTilt.rawValue)] = 3000   // ±45° 밖
        let outcome = await MotionExecutor().run(.init(page: page), on: bus)
        XCTAssertTrue(hardRules(outcome).contains(.jointLimit), "\(outcome)")
        XCTAssertTrue(outcome.wroteNothing)
        assertNoWrites(bus)
    }

    func testZeroMsJumpIsRefusedWithZeroBusWrites() async {
        let bus = MockBus()
        var page = shortPage()
        page.steps[1].playTime = 0   // 40 raw 를 0 ms 에.
        let outcome = await MotionExecutor().run(.init(page: page), on: bus)
        XCTAssertTrue(hardRules(outcome).contains(.zeroMsJump), "\(outcome)")
        assertNoWrites(bus)
    }

    func test2000CountEntryJumpIsRefusedWithZeroBusWrites() async {
        let bus = MockBus()
        // 로봇의 오른쪽 어깨가 첫 step 목표에서 2000 카운트 떨어져 있다 (한계 안).
        bus.seedPosition(.rShoulderPitch, raw: 60)
        let outcome = await MotionExecutor().run(.init(page: shortPage()), on: bus)
        XCTAssertEqual(hardRules(outcome), [.entryJump], "\(outcome)")
        if case .refused(.hardFindings(let report)) = outcome {
            XCTAssertEqual(report.hardFindings.first?.joint, Int(JointID.rShoulderPitch.rawValue))
            XCTAssertEqual(report.hardFindings.first?.step, 0)
        }
        assertNoWrites(bus)
    }

    /// 같은 페이지가 로봇이 출발 자세 근처에 있으면 통과한다 — 위 거부가 진입 검사
    /// 때문이지 페이지 자체 때문이 아님을 고정.
    func testSamePageIsSentWhenTheRobotIsNearTheStart() async {
        let bus = MockBus()
        bus.seedPosition(.rShoulderPitch, raw: 2040)
        let outcome = await MotionExecutor().run(.init(page: shortPage()), on: bus)
        guard case .completed = outcome else { return XCTFail("\(outcome)") }
        XCTAssertGreaterThan(bus.batchPositionCalls.count, 0)
    }

    func testSelfCollisionIsRefusedWithZeroBusWrites() async {
        let bus = MockBus()
        var page = shortPage()
        // 오른 무릎 역꺾임 (−45°) — 관절 한계(±150°) 안이지만 자기충돌 규칙에 걸린다.
        page.steps[2].positions[Int(JointID.rKnee.rawValue)] = UInt16(Kinematics.raw(fromDegrees: -45))
        page.steps[2].playTime = 125
        let outcome = await MotionExecutor().run(.init(page: page), on: bus)
        XCTAssertTrue(hardRules(outcome).contains(.selfCollision), "\(outcome)")
        assertNoWrites(bus)
    }

    /// 게이트를 부를 수 없으면 보내지 않는다 (fail-closed).
    func testGateFailureIsRefusedWithZeroBusWrites() async {
        struct Boom: Error {}
        let bus = MockBus()
        let executor = MotionExecutor(gate: { _, _ in throw Boom() })
        let outcome = await executor.run(.init(page: shortPage()), on: bus)
        guard case .refused(.gateUnavailable) = outcome else { return XCTFail("\(outcome)") }
        assertNoWrites(bus)
    }

    /// 게이트가 진입을 보지 않았다고 답하면 "소견 없음" 을 믿지 않는다.
    func testReportThatDidNotCheckEntryIsNotTrusted() async {
        let bus = MockBus()
        let executor = MotionExecutor(gate: { doc, _ in
            // 현재 자세를 떼고 부른 리포트 — entry_checked == false.
            try MotionGate.validate(doc, options: MotionGateOptions())
        })
        let outcome = await executor.run(.init(page: shortPage()), on: bus)
        guard case .refused(.gateUnavailable) = outcome else { return XCTFail("\(outcome)") }
        assertNoWrites(bus)
    }

    /// 현재 자세를 읽지 못하면 보내지 않는다.
    func testUnreadablePresentPoseIsRefusedWithZeroBusWrites() async {
        let bus = ReadFailingBus(failing: [.headPan])
        let outcome = await MotionExecutor().run(.init(page: shortPage()), on: bus)
        XCTAssertEqual(outcome, .refused(.currentPoseUnknown([.headPan])))
        XCTAssertEqual(bus.inner.batchPositionCalls.count, 0)
        XCTAssertEqual(bus.inner.positionWrites.count, 0)
    }

    // MARK: - HighRisk

    func testHighRiskWithoutConfirmationProducesZeroWrites() async {
        let bus = MockBus()
        let outcome = await MotionExecutor().run(.init(page: shortPage(safety: .highRisk)), on: bus)
        guard case .needsConfirmation(let report) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(report.isBlockedOnlyByHighRiskConfirmation)
        XCTAssertTrue(outcome.wroteNothing)
        assertNoWrites(bus)
    }

    func testHighRiskWithConfirmationIsSent() async {
        let bus = MockBus()
        let outcome = await MotionExecutor().run(
            .init(page: shortPage(safety: .highRisk), confirmHighRisk: true), on: bus)
        guard case .completed(_, let report) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(report.advisoryFindings.map(\.rule), [.highRisk], "확인했다는 기록은 남는다")
        XCTAssertGreaterThan(bus.batchPositionCalls.count, 0)
        XCTAssertEqual(singleWrites(bus), 0)
    }

    /// 확인은 HighRisk 만 푼다 — 다른 하드 소견이 있으면 확인해도 0회.
    func testConfirmationDoesNotOverrideOtherHardFindings() async {
        let bus = MockBus()
        var page = shortPage(safety: .highRisk)
        page.steps[1].positions[Int(JointID.headTilt.rawValue)] = 3000
        let unconfirmed = await MotionExecutor().run(.init(page: page), on: bus)
        guard case .refused(.hardFindings) = unconfirmed else {
            return XCTFail("다른 하드 소견이 있으면 '확인 필요' 가 아니라 거부여야 한다: \(unconfirmed)")
        }
        let confirmed = await MotionExecutor().run(.init(page: page, confirmHighRisk: true), on: bus)
        // (머리를 32 ms 에 한계 밖까지 보내는 픽스처라 속도 소견도 같이 나온다.)
        XCTAssertTrue(hardRules(confirmed).contains(.jointLimit), "\(confirmed)")
        XCTAssertFalse(hardRules(confirmed).contains(.highRisk), "확인한 HighRisk 는 하드가 아니다")
        assertNoWrites(bus)
    }

    // MARK: - 마스크

    private let legs: Set<JointID> = Set(JointID.allCases.filter {
        $0.bodyPart == .rightLeg || $0.bodyPart == .leftLeg
    })

    func testMaskedJointsReceiveZeroWrites() async {
        let bus = MockBus()
        var page = shortPage()
        // 다리도 움직이는 페이지 — 마스크가 없으면 다리에도 쓴다.
        page.steps[1].positions[Int(JointID.rKnee.rawValue)] = 2100
        let outcome = await MotionExecutor().run(.init(page: page, mask: legs), on: bus)
        guard case .completed = outcome else { return XCTFail("\(outcome)") }
        XCTAssertGreaterThan(bus.batchPositionCalls.count, 0)
        XCTAssertTrue(bus.positionWrites.allSatisfy { !legs.contains($0.joint) },
                      "마스크된 다리 ID 로 간 쓰기가 있다")
        XCTAssertEqual(Set(bus.positionWrites.map(\.joint)).count, 8, "팔 6 + 머리 2")
        XCTAssertEqual(bus.torqueWrites.count, 0)
    }

    /// 마스크가 없으면 같은 페이지가 다리에도 쓴다 — 위 테스트가 마스크 덕임을 고정.
    func testWithoutMaskTheSamePageWritesLegs() async {
        let bus = MockBus()
        var page = shortPage()
        page.steps[1].positions[Int(JointID.rKnee.rawValue)] = 2100
        _ = await MotionExecutor().run(.init(page: page), on: bus)
        XCTAssertTrue(bus.positionWrites.contains { $0.joint == .rKnee })
    }

    /// 게이트는 보낼 것만 본다: 마스크된 다리의 소견은 상체 송신을 막지 않고,
    /// 마스크는 보내는 관절의 소견을 숨기지 못한다.
    func testMaskScopesTheGateToWhatIsActuallySent() async {
        var page = shortPage()
        page.steps[1].positions[Int(JointID.rHipRoll.rawValue)] = 3000   // 다리: ±45° 밖

        let unmasked = await MotionExecutor().run(.init(page: page), on: MockBus())
        XCTAssertTrue(hardRules(unmasked).contains(.jointLimit))

        let bus = MockBus()
        let masked = await MotionExecutor().run(.init(page: page, mask: legs), on: bus)
        guard case .completed = masked else { return XCTFail("\(masked)") }
        XCTAssertTrue(bus.positionWrites.allSatisfy { !legs.contains($0.joint) })

        // 보내는 관절(머리)의 위반은 다리 마스크로 사라지지 않는다.
        page.steps[1].positions[Int(JointID.headTilt.rawValue)] = 3000
        let bus2 = MockBus()
        let stillBlocked = await MotionExecutor().run(.init(page: page, mask: legs), on: bus2)
        XCTAssertTrue(hardRules(stillBlocked).contains(.jointLimit), "\(stillBlocked)")
        XCTAssertTrue(stillBlocked.wroteNothing)
        assertNoWrites(bus2)
    }

    func testMaskingEverythingSendsNothing() async {
        let bus = MockBus()
        let outcome = await MotionExecutor().run(
            .init(page: shortPage(), mask: Set(JointID.allCases)), on: bus)
        XCTAssertEqual(outcome, .refused(.nothingToSend))
        assertNoWrites(bus)
    }

    /// 페이지가 INVALID 로 표시한 관절에는 쓰지 않는다 (종전 미리보기 경로는 2048 을 보냈다).
    func testInvalidSlotsAreNeverWritten() async {
        let bus = MockBus()
        bus.seedPosition(.lElbow, raw: 1500)
        var page = shortPage()
        for k in page.steps.indices {
            page.steps[k].positions[Int(JointID.lElbow.rawValue)] = MotionStep.invalidBitMask
        }
        let outcome = await MotionExecutor().run(.init(page: page), on: bus)
        guard case .completed = outcome else { return XCTFail("\(outcome)") }
        XCTAssertFalse(bus.positionWrites.contains { $0.joint == .lElbow })
    }

    // MARK: - 중단

    func testCancelStopsFurtherWrites() async {
        let bus = MockBus()
        let executor = MotionExecutor()
        var seen = 0
        let outcome = await executor.run(.init(page: shortPage()), on: bus, onFrame: { _ in
            seen += 1
            if seen == 2 { executor.cancel() }
        })
        XCTAssertEqual(outcome, .cancelled(framesSent: 2))
        XCTAssertEqual(bus.batchPositionCalls.count, 2)
        XCTAssertFalse(executor.isRunning)
    }

    func testShouldAbortStopsBeforeTheFirstWrite() async {
        let bus = MockBus()
        let outcome = await MotionExecutor().run(.init(page: shortPage()), on: bus, shouldAbort: { true })
        XCTAssertEqual(outcome, .cancelled(framesSent: 0))
        assertNoWrites(bus)
    }

    func testBusErrorStopsTheRun() async {
        let bus = MockBus()
        bus.failNextSetPositions = true
        let outcome = await MotionExecutor().run(.init(page: shortPage()), on: bus)
        guard case .busError(let sent, _) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(bus.batchPositionCalls.count, 0, "실패한 뒤 이어서 보내지 않는다")
    }

    func testSecondRunWhileRunningIsRefused() async {
        let bus = MockBus()
        let executor = MotionExecutor()
        var nested: MotionExecutor.Outcome?
        var applyWhileRunning: MotionExecutor.Outcome?
        let other = MockBus()
        let outcome = await executor.run(.init(page: shortPage()), on: bus, onFrame: { _ in
            if applyWhileRunning == nil {
                applyWhileRunning = executor.applyPose(.center, on: other)
            }
        })
        nested = await executor.run(.init(page: shortPage()), on: other)   // 끝난 뒤에는 다시 가능
        guard case .completed = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(applyWhileRunning, .refused(.busy))
        if case .completed = nested {} else { XCTFail("\(String(describing: nested))") }
    }

    // MARK: - 단일 자세 적용 (LIVE 편집 · 로봇에 적용)

    func testApplyPoseSendsOneSyncWriteAndNoSingleJointWrites() {
        let bus = MockBus()
        let pose = RobotPose.center.with(.headPan, raw: 2200)
        let outcome = MotionExecutor().applyPose(pose, on: bus)
        guard case .completed(1, _) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(bus.batchPositionCalls.count, 1)
        XCTAssertEqual(singleWrites(bus), 0)
        XCTAssertEqual(bus.batchPositionCalls[0].count, 20)
        XCTAssertEqual(bus.batchPositionCalls[0].first { $0.joint == .headPan }?.raw, 2200)
    }

    /// 보간이 없으므로 60° 넘는 점프는 보내지 않는다.
    func testApplyPoseRefusesAJumpBeyond60Degrees() {
        let bus = MockBus()
        let limit = MotionExecutor.singlePoseMaxDeltaRaw
        XCTAssertEqual(limit, 683)

        let ok = MotionExecutor().applyPose(.center.with(.rShoulderPitch, raw: 2048 + limit), on: bus)
        guard case .completed = ok else { return XCTFail("\(ok)") }
        bus.resetRecordedWrites()
        bus.seedPosition(.rShoulderPitch, raw: 2048)

        let tooFar = MotionExecutor().applyPose(.center.with(.rShoulderPitch, raw: 2048 + limit + 1), on: bus)
        XCTAssertEqual(hardRules(tooFar), [.entryJump])
        assertNoWrites(bus)
    }

    /// 텔레메트리가 아는 자세를 쓰고, 모르는 관절만 버스에서 읽는다.
    func testApplyPoseUsesKnownPoseForTheEntryCheck() {
        let bus = MockBus()   // 버스는 2048 이라고 답하지만 …
        let known: [JointID: Int] = [.headPan: 1000]   // … 텔레메트리는 1000 이라고 안다.
        let outcome = MotionExecutor().applyPose(.center, knownPose: known, on: bus)
        XCTAssertEqual(hardRules(outcome), [.entryJump], "1000 → 2048 은 60° 를 넘는다")
        assertNoWrites(bus)
    }

    func testApplyPoseHonoursTheMask() {
        let bus = MockBus()
        let pose = RobotPose.center.with(.rKnee, raw: 2600)   // 마스크가 없으면 다리도 쓴다
        let outcome = MotionExecutor().applyPose(pose, mask: legs, on: bus)
        guard case .completed = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(bus.batchPositionCalls.count, 1)
        XCTAssertEqual(bus.batchPositionCalls[0].count, 8)
        XCTAssertTrue(bus.positionWrites.allSatisfy { !legs.contains($0.joint) })
    }

    func testApplyPoseRefusesAJointLimitViolation() {
        let bus = MockBus()
        bus.seedPosition(.headTilt, raw: 2560)
        // RobotPose.with 는 한계로 clamp 하므로 raw dict 로 직접 만든다.
        var raw = RobotPose.center.positions
        raw[.headTilt] = 2600   // 한계 2560 밖, 현재 자세에서는 40 raw
        let outcome = MotionExecutor().applyPose(RobotPose(positions: raw), on: bus)
        XCTAssertEqual(hardRules(outcome), [.jointLimit])
        assertNoWrites(bus)
    }

    // MARK: - 문구

    func testRefusalSummariesAreNotEmptyAndCarryTheReport() async {
        let bus = MockBus()
        var page = shortPage()
        page.steps[1].positions[Int(JointID.headTilt.rawValue)] = 3000
        guard case .refused(let refusal) = await MotionExecutor().run(.init(page: page), on: bus) else {
            return XCTFail("expected refusal")
        }
        XCTAssertTrue(refusal.koreanSummary.contains("보내지 않았습니다"))
        let report = try? XCTUnwrap(refusal.report)
        XCTAssertEqual(report?.hardFindings.first?.koreanDescription.contains("관절 한계"), true)
        XCTAssertNil(MotionExecutor.Refusal.busy.report)
        XCTAssertEqual(MotionExecutor.targetLabel, "호스트 스트리밍")
    }
}

/// `readState` 가 지정한 관절에서 항상 실패하는 버스 — 나머지는 MockBus 에 위임.
private final class ReadFailingBus: BusInterface, @unchecked Sendable {
    let inner = MockBus()
    let failing: Set<JointID>
    init(failing: Set<JointID>) { self.failing = failing }

    func readState(_ joint: JointID) throws -> JointState {
        if failing.contains(joint) { throw ForgeError.timeout }
        return try inner.readState(joint)
    }
    func ping(id: UInt8) throws { try inner.ping(id: id) }
    func scan(lo: UInt8, hi: UInt8) throws -> [UInt8] { try inner.scan(lo: lo, hi: hi) }
    func boardSnapshot() throws -> BoardSnapshot { try inner.boardSnapshot() }
    func readImu() throws -> ImuRaw { try inner.readImu() }
    func readFsrLeft() throws -> FsrReading { try inner.readFsrLeft() }
    func readFsrRight() throws -> FsrReading { try inner.readFsrRight() }
    func setDxlPower(_ on: Bool) throws { try inner.setDxlPower(on) }
    func setTorque(_ joint: JointID, enable: Bool) throws { try inner.setTorque(joint, enable: enable) }
    func emergencyStop() throws { try inner.emergencyStop() }
    @discardableResult
    func setPosition(_ joint: JointID, raw position: UInt16) throws -> UInt16 {
        try inner.setPosition(joint, raw: position)
    }
    func setPositions(_ targets: [(JointID, UInt16)]) throws { try inner.setPositions(targets) }
    func setMovingSpeed(_ joint: JointID, speed: UInt16) throws { try inner.setMovingSpeed(joint, speed: speed) }
    func setPGain(_ joint: JointID, value: UInt8) throws { try inner.setPGain(joint, value: value) }
    func motionPlaySlot(slot: UInt8, binPath: String?, dryRun: Bool, confirmRisk: Bool,
                        singleFootOk: Bool, followChain: Bool, maxChainDepth: Int) throws {
        try inner.motionPlaySlot(slot: slot, binPath: binPath, dryRun: dryRun, confirmRisk: confirmRisk,
                                 singleFootOk: singleFootOk, followChain: followChain,
                                 maxChainDepth: maxChainDepth)
    }
    func motionPlayCancel() throws { try inner.motionPlayCancel() }
    var isMotionPlaying: Bool { inner.isMotionPlaying }
}
