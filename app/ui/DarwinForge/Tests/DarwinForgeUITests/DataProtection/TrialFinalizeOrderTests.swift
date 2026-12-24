import Foundation
import ForgeCore
import XCTest
@testable import DarwinForgeUI

/// **A01 리뷰 수정** — trial 은 세션 로그가 닫히기 **전에** 확정돼야 한다.
///
/// trial 의 측정값(timeseries 참조·sample 수)은 살아 있는 세션 로거에서 나온다. 종전에는
/// 정지 버튼·비상 정지 경로만 순서를 지켰다. 보행 cycle 이 스스로 끝나거나(최대 시간·통신
/// 실패) 균형 완화가 자동으로 취소하면 로거가 먼저 닫혔고, 나중에 확정된 trial 은
/// timeseries 없이 sample 0개로 채점됐다(stability 0 / overall 0.35 자리표시).
@MainActor
final class TrialFinalizeOrderTests: XCTestCase {

    private var root: URL!
    private var store: WalkTrialStore!
    private var connection: ConnectionStore!   // session.store 는 weak — 테스트가 잡고 있는다.

    override func setUp() async throws {
        try await super.setUp()
        root = try DataProtectionFixtures.makeTempRoot("finalize-order")
        store = WalkTrialStore(testDirectory: root)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        store = nil
        connection = nil
        try await super.tearDown()
    }

    // MARK: - 헬퍼

    /// 실기 보행이 진행 중인 상태: trial capture 가 걸려 있고, 세션 로거가 sample 을 쌓았다.
    private func makeWalkingSession(withBus: Bool = false, samples: Int = 5) throws -> WalkLabSession {
        let harness = RecordingHarness()
        let session = WalkLabSession(harness: harness)
        session.trialStore = store
        if withBus {
            connection = ConnectionStore(harness: harness)
            connection.bus = MockBus()
            connection._setDxlPowerState(true)
            session.attach(store: connection)
            session.cradleConfirmed = true
        }
        session.captureTrialStart(preset: .march)
        let logger = try WalkSessionLogger(
            preset: "march", intensityLevel: 1, appVersion: "test",
            isRealRobot: true, storageRoot: session.recorder.storageRoot)
        for i in 0..<samples { logger.append(DataProtectionFixtures.makeSample(t: Double(i) * 100)) }
        session.sessionLogger = logger
        session.sessionStartedAt = logger.startedAt
        return session
    }

    private func cycleResult(_ reason: WalkLabSession.WalkCycleResult.EndReason)
        -> WalkLabSession.WalkCycleResult {
        WalkLabSession.WalkCycleResult(
            reason: reason, stepsExecuted: 12, speedWriteFailures: 0,
            positionWriteFailures: 0, lowerBodyPositionFails: [], sampleError: nil)
    }

    /// 저장된 trial 하나(없으면 실패).
    private func savedTrial(_ session: WalkLabSession,
                            file: StaticString = #filePath, line: UInt = #line) async throws -> WalkTrial {
        await session.recorder.lastTrialFinalizeTask?.value
        let ids = store.allIndex().map(\.id)
        XCTAssertEqual(ids.count, 1, "trial 이 정확히 하나 저장돼야 한다: \(ids)", file: file, line: line)
        return try XCTUnwrap(ids.first.flatMap(store.load(id:)), file: file, line: line)
    }

    private func assertMeasured(_ trial: WalkTrial, samples: Int,
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotNil(trial.timeseries, "trial 이 timeseries 참조를 잃었다", file: file, line: line)
        XCTAssertEqual(trial.timeseries?.jsonlRelativePath.hasPrefix("real/"), true, file: file, line: line)
        XCTAssertEqual(trial.outcome.sampleCount, samples,
                       "trial 이 세션의 sample 로 채점되지 않았다", file: file, line: line)
    }

    // MARK: - cycle 이 스스로 끝남

    /// preset 최대 시간 도달로 cycle 이 끝나면 그 자리에서 trial 이 확정된다 — 측정값 포함.
    func testCycleEndingOnItsOwnFinalizesTrialBeforeClosingTheLog() async throws {
        let session = try makeWalkingSession()
        let token = try XCTUnwrap(session.trialStartCapture?.token)

        session.swcHandleCycleEnded(result: cycleResult(.completedMaxDuration),
                                    presetLabel: "march", trialToken: token)

        XCTAssertNil(session.sessionLogger, "precondition: 세션 로그는 닫혔다")
        XCTAssertNil(session.trialStartCapture, "trial 이 확정되지 않고 걸려 있다")
        let trial = try await savedTrial(session)
        assertMeasured(trial, samples: 5)
        XCTAssertEqual(trial.endReason, .maxDuration)

        // 자동 종료 시점에는 라벨 시트를 띄우지 않는다(E-STOP 을 가리지 않는다).
        XCTAssertNil(session.pendingLabelTrial, "자동 종료 직후 라벨 시트가 떴다")

        // 사용자가 나중에 정지를 눌러도 두 번째(측정값 없는) trial 이 생기지 않고,
        // 그때 — 종전과 같은 시점에 — 방금 저장된 trial 의 라벨 시트가 뜬다.
        session.stop()
        await session.recorder.lastTrialFinalizeTask?.value
        XCTAssertEqual(store.allIndex().count, 1)
        XCTAssertEqual(session.pendingLabelTrial?.id, trial.id)
        XCTAssertNil(session.recorder.heldLabelPrompt)
    }

    /// 사용자가 저장(비동기)이 끝나기 **전에** 정지를 눌러도 라벨 시트는 저장이 끝나면 뜬다.
    func testHeldLabelPromptAppearsEvenWhenStopArrivesBeforeTheSaveCompletes() async throws {
        let session = try makeWalkingSession()
        session.swcHandleCycleEnded(result: cycleResult(.completedMaxDuration),
                                    presetLabel: "march",
                                    trialToken: session.trialStartCapture?.token)
        // 저장 Task 를 기다리지 않고 바로 정지 — 이 시점에 보류된 trial 은 아직 비어 있다.
        let held = try XCTUnwrap(session.recorder.heldLabelPrompt, "자동 종료가 라벨 시트를 보류하지 않았다")
        XCTAssertNil(held.trial, "precondition: 저장이 아직 끝나지 않았다")
        session.stop()
        XCTAssertNil(session.pendingLabelTrial)
        XCTAssertEqual(session.recorder.heldLabelPrompt?.userReleased, true)

        let trial = try await savedTrial(session)
        XCTAssertEqual(session.pendingLabelTrial?.id, trial.id, "정지를 먼저 눌렀다고 라벨 시트가 사라졌다")
    }

    /// 자동 종료 뒤 정지 없이 새 보행을 시작하면, 지난 trial 의 라벨 시트는 뜨지 않는다
    /// (걷는 중에 시트가 창을 덮으면 안 된다). trial 자체는 저장돼 있다.
    func testHeldLabelPromptIsDroppedWhenANewTrialStarts() async throws {
        let session = try makeWalkingSession()
        session.swcHandleCycleEnded(result: cycleResult(.completedMaxDuration),
                                    presetLabel: "march",
                                    trialToken: session.trialStartCapture?.token)
        session.captureTrialStart(preset: .slowWalk)      // 저장이 끝나기 전에 새 trial 시작.
        await session.recorder.lastTrialFinalizeTask?.value

        XCTAssertNil(session.pendingLabelTrial, "새 보행 중에 지난 trial 의 라벨 시트가 떴다")
        XCTAssertNil(session.recorder.heldLabelPrompt)
        XCTAssertEqual(store.allIndex().count, 1, "지난 trial 은 저장돼 있어야 한다")
    }

    /// 통신 실패로 끝난 cycle 은 "사용자 정지"(성공)가 아니라 통신 실패로 기록된다.
    func testCycleEndingOnBusFailureRecordsBusFailure() async throws {
        for reason in [WalkLabSession.WalkCycleResult.EndReason.busDisconnected,
                       .bulkWriteFailure, .lowerBodyWriteFailure] {
            try? FileManager.default.removeItem(at: root)
            store = WalkTrialStore(testDirectory: root)
            let session = try makeWalkingSession(samples: 3)
            session.swcHandleCycleEnded(result: cycleResult(reason), presetLabel: "march",
                                        trialToken: session.trialStartCapture?.token)
            let trial = try await savedTrial(session)
            assertMeasured(trial, samples: 3)
            XCTAssertEqual(trial.endReason, .busFailure, "\(reason)")
            XCTAssertFalse(trial.endReason.isSuccess)
        }
    }

    /// cancel 로 끝난 cycle 의 종료 처리는 trial 을 건드리지 않는다 — 취소한 쪽 책임이다.
    func testCancelledCycleEndDoesNotFinalizeTrial() async throws {
        let session = try makeWalkingSession()
        let capture = try XCTUnwrap(session.trialStartCapture)

        session.swcHandleCycleEnded(result: cycleResult(.userCancelled), presetLabel: "march",
                                    trialToken: capture.token)
        await session.recorder.lastTrialFinalizeTask?.value

        XCTAssertEqual(session.trialStartCapture?.token, capture.token)
        XCTAssertTrue(store.allIndex().isEmpty)
    }

    /// 늦게 도착한 **이전** cycle 의 종료 처리가, 그사이 새로 시작된 trial 을 조기 확정하지 않는다.
    func testStaleCycleEndDoesNotFinalizeANewerTrial() async throws {
        let session = try makeWalkingSession()
        let staleToken = try XCTUnwrap(session.trialStartCapture?.token)
        session.captureTrialStart(preset: .slowWalk)   // 새 trial 시작(이전 capture 를 대체).
        let newToken = try XCTUnwrap(session.trialStartCapture?.token)
        XCTAssertNotEqual(staleToken, newToken)

        session.finalizeTrialOnCycleEnd(reason: .completedMaxDuration, token: staleToken)
        session.finalizeTrialOnCycleEnd(reason: .completedMaxDuration, token: nil)
        await session.recorder.lastTrialFinalizeTask?.value

        XCTAssertEqual(session.trialStartCapture?.token, newToken, "새 trial 이 조기 확정됐다")
        XCTAssertTrue(store.allIndex().isEmpty)
    }

    /// 통합 리뷰 수정 — 늦게 도착한 **이전** cycle 의 종료 처리가 새 보행의 세션 로그를 닫지
    /// 않고, 새 보행의 상태(`isRobotWalking`)도 건드리지 않는다. 종전에는 trial 에만 token
    /// 보호가 있었고 바로 다음 줄의 `finalizeSessionLog()` 는 무방비였다.
    func testStaleCycleEndLeavesTheNewWalksSessionLogOpen() async throws {
        let session = try makeWalkingSession()
        let staleGeneration = session.beginWalkCycleGeneration()   // 이전 cycle
        let staleToken = session.trialStartCapture?.token
        _ = session.beginWalkCycleGeneration()                     // 정지 직후 새 cycle 시작
        session.isRobotWalking = true
        let liveLogger = try XCTUnwrap(session.sessionLogger)

        session.swcHandleCycleEnded(result: cycleResult(.userCancelled), presetLabel: "march",
                                    trialToken: staleToken, generation: staleGeneration)

        XCTAssertTrue(session.sessionLogger === liveLogger, "새 보행의 세션 로그가 닫혔다")
        XCTAssertTrue(session.isRobotWalking, "새 보행이 '걷지 않음' 으로 바뀌었다")
    }

    /// 같은 보호가 콕핏 자유 조종 경로에도 있다 — 이쪽은 종전에 token 조차 없어 새 trial 을
    /// `.maxDuration` 으로 확정하고 새 task 핸들까지 지웠다.
    func testStaleFreeformEndLeavesTheNewWalkUntouched() async throws {
        let session = try makeWalkingSession()
        let staleGeneration = session.beginWalkCycleGeneration()
        _ = session.beginWalkCycleGeneration()
        session.isRobotWalking = true
        let newTask = Task<Void, Never> {}
        session.walkCycleTask = newTask
        let liveLogger = try XCTUnwrap(session.sessionLogger)
        let token = try XCTUnwrap(session.trialStartCapture?.token)

        session.mfHandleFreeformEnded(result: cycleResult(.userCancelled),
                                      generation: staleGeneration)
        await session.recorder.lastTrialFinalizeTask?.value

        XCTAssertTrue(session.sessionLogger === liveLogger, "새 보행의 세션 로그가 닫혔다")
        XCTAssertNotNil(session.walkCycleTask, "새 task 의 핸들이 지워졌다")
        XCTAssertTrue(session.isRobotWalking)
        XCTAssertEqual(session.trialStartCapture?.token, token, "새 trial 이 조기 확정됐다")
        XCTAssertTrue(store.allIndex().isEmpty)
    }

    /// 최신 cycle 의 종료 처리는 종전대로 로그를 닫는다 (보호가 정상 경로를 막지 않는다).
    func testCurrentCycleEndStillClosesTheLog() async throws {
        let session = try makeWalkingSession()
        let generation = session.beginWalkCycleGeneration()
        let token = try XCTUnwrap(session.trialStartCapture?.token)

        session.swcHandleCycleEnded(result: cycleResult(.completedMaxDuration),
                                    presetLabel: "march", trialToken: token,
                                    generation: generation)

        XCTAssertNil(session.sessionLogger)
        _ = try await savedTrial(session)
    }

    // MARK: - 시작 guard 에서 막힌 trial

    /// 통합 리뷰 수정 — capture 는 하드웨어 guard 보다 먼저 걸린다. guard 에서 막혀 모터
    /// 명령이 나가지 않았으면 그 trial 은 실기가 아니다 (영구 보존·추천기 근거에서 빠진다).
    func testBlockedStartDowngradesTheCaptureToPreview() throws {
        let session = try makeWalkingSession(withBus: true)
        let before = try XCTUnwrap(session.trialStartCapture)
        XCTAssertTrue(before.config.isRealRobot, "precondition: bus 가 있어 실기로 걸렸다")

        session.downgradeTrialCaptureToPreview()

        let after = try XCTUnwrap(session.trialStartCapture)
        XCTAssertFalse(after.config.isRealRobot)
        XCTAssertEqual(after.config.robotLink, TrialRobotLink.none)
        XCTAssertEqual(after.token, before.token, "같은 trial 이다 — token 은 그대로")
        XCTAssertEqual(after.config.preset, before.config.preset)
    }

    // MARK: - 자동 취소 (cancelWalkCycle)

    /// 기울기 경고가 지속돼 균형 완화가 보행을 자동 정지하면, 그 자리에서 trial 이 확정된다.
    func testWarningAutoStopFinalizesTrialWithMeasurements() async throws {
        let session = try makeWalkingSession(withBus: true, samples: 4)
        let walkTask: Task<Void, Never> = Task { try? await Task.sleep(nanoseconds: 10_000_000_000) }
        defer { walkTask.cancel() }
        session.walkCycleTask = walkTask
        session.isRobotWalking = true
        session.balanceState = .warning

        for _ in 0..<3 { session.applyBalanceMitigation() }   // 3 tick 연속 → 자동 정지.

        XCTAssertNil(session.walkCycleTask, "precondition: 자동 정지가 발동했다")
        XCTAssertNil(session.sessionLogger, "precondition: 세션 로그는 닫혔다")
        let trial = try await savedTrial(session)
        assertMeasured(trial, samples: 4)
        XCTAssertEqual(trial.endReason, .fallPredictorTriggered)
        XCTAssertEqual(trial.config.isRealRobot, true)
        // 로봇이 기울어 있는 순간이다 — 창을 덮는 라벨 시트를 띄우지 않는다.
        XCTAssertNil(session.pendingLabelTrial, "자동 정지 직후 라벨 시트가 E-STOP 을 가린다")
        XCTAssertEqual(session.recorder.heldLabelPrompt?.trial?.id, trial.id)
        // 사용자가 비상 정지를 누르면 그때 뜬다.
        session.emergencyStop(trigger: .externalEStop)
        XCTAssertEqual(session.pendingLabelTrial?.id, trial.id)
        session.smoothReturnTask?.cancel()
    }

    /// danger(45°+ 지속) 자세 동결 경로도 같다.
    func testDangerAutoFreezeFinalizesTrialWithMeasurements() async throws {
        let session = try makeWalkingSession(withBus: true, samples: 4)
        let walkTask: Task<Void, Never> = Task { try? await Task.sleep(nanoseconds: 10_000_000_000) }
        defer { walkTask.cancel() }
        session.walkCycleTask = walkTask
        session.isRobotWalking = true
        session.lastSafePose = RobotPose(positions: [.rHipPitch: 2048, .lHipPitch: 2048])
        session.balanceState = .danger

        for _ in 0..<3 { session.applyBalanceMitigation() }

        XCTAssertNil(session.walkCycleTask, "precondition: 자동 동결이 발동했다")
        let trial = try await savedTrial(session)
        assertMeasured(trial, samples: 4)
        XCTAssertEqual(trial.endReason, .fallPredictorTriggered)
        session.smoothReturnTask?.cancel()
    }

    /// 사유를 넘기지 않은 cancel(= `stop()` 이 이미 확정한 경우)은 trial 을 건드리지 않는다.
    func testCancelWithoutReasonLeavesTrialToTheCaller() async throws {
        let session = try makeWalkingSession()
        let walkTask: Task<Void, Never> = Task { try? await Task.sleep(nanoseconds: 10_000_000_000) }
        defer { walkTask.cancel() }
        session.walkCycleTask = walkTask

        session.cancelWalkCycle(eventLabel: "test")
        await session.recorder.lastTrialFinalizeTask?.value

        XCTAssertNotNil(session.trialStartCapture)
        XCTAssertTrue(store.allIndex().isEmpty)
    }

    /// 정지 버튼 경로는 종전 그대로: `.userStop` 으로 한 번만, 측정값과 함께 확정된다.
    func testUserStopStillFinalizesOnceWithMeasurements() async throws {
        let session = try makeWalkingSession()
        let walkTask: Task<Void, Never> = Task { try? await Task.sleep(nanoseconds: 10_000_000_000) }
        defer { walkTask.cancel() }
        session.walkCycleTask = walkTask

        session.stop()

        let trial = try await savedTrial(session)
        assertMeasured(trial, samples: 5)
        XCTAssertEqual(trial.endReason, .userStop)
    }
}
