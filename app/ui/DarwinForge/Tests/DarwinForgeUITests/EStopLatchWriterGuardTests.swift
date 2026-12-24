import XCTest
import ForgeCore
@testable import DarwinForgeUI

/// **E-STOP 래치 중에는 관절 목표를 쓰지 않는다** (2026-12 통합 리뷰 수정).
///
/// 종전에는 래치를 확인하는 송신 경로가 Motion Studio 뿐이었다. MX-28 은 goal position 을
/// 받으면 토크를 다시 켜므로, 래치 뒤에 다른 화면에서 나간 쓰기 하나가 비상정지를 사실상
/// 풀어 버린다.
@MainActor
final class EStopLatchWriterGuardTests: XCTestCase {

    private func makeLatchedStore(bus: MockBus) -> ConnectionStore {
        let store = ConnectionStore(harness: RecordingHarness())
        store.bus = bus
        store._setDxlPowerState(true)
        store._setEmergencyStopActive(true)
        return store
    }

    private func assertNoPositionWrites(_ bus: MockBus, file: StaticString = #filePath,
                                        line: UInt = #line) {
        XCTAssertTrue(bus.positionWrites.isEmpty, "개별 위치 쓰기가 나갔다", file: file, line: line)
        XCTAssertTrue(bus.batchPositionCalls.isEmpty, "일괄 위치 쓰기가 나갔다", file: file, line: line)
    }

    func testTeachSnapshotIsNotAppliedWhileLatched() {
        let bus = MockBus()
        let store = makeLatchedStore(bus: bus)
        let teach = TeachCapture(defaults: UserDefaults(suiteName: "estop-latch-\(UUID())")!,
                                 harness: RecordingHarness())
        let snapshot = TeachCapture.PoseSnapshot(
            name: "t", pose: .center.with(.headPan, raw: 2300), capturedAt: Date())

        teach.applySnapshot(snapshot, store: store)
        assertNoPositionWrites(bus)

        // 래치가 풀리면 종전대로 나간다 (가드가 정상 경로를 막지 않는다).
        store._setEmergencyStopActive(false)
        teach.applySnapshot(snapshot, store: store)
        XCTAssertFalse(bus.positionWrites.isEmpty)
    }

    func testHeadPoseIsNotWrittenWhileLatched() async {
        let bus = MockBus()
        let store = makeLatchedStore(bus: bus)
        store.writeHeadPose(panRaw: 2100, tiltRaw: 1900, panSpeed: nil, tiltSpeed: nil)
        await store._testAwaitHeadDispatch()
        assertNoPositionWrites(bus)
        XCTAssertTrue(store.emergencyStopActive, "래치는 그대로다")
    }

    func testSmoothPoseMoveIsRejectedWhileLatched() async {
        let bus = MockBus()
        let store = makeLatchedStore(bus: bus)
        let result = await store.applyPoseSmoothly(.center.with(.headPan, raw: 2300))
        guard case .rejected = result else {
            return XCTFail("래치 중인데 \(result) 를 돌려줬다")
        }
        assertNoPositionWrites(bus)
    }

    /// SwiftUI view 안의 private 송신 함수는 직접 부를 수 없다 — 쓰기 직전에 래치를 보는
    /// 코드가 사라지지 않았는지만 소스에서 확인한다 (동작 테스트의 대체가 아니다).
    func testViewLevelWritersStillConsultTheLatch() throws {
        var root = URL(fileURLWithPath: #filePath)   // …/Tests/DarwinForgeUITests/X.swift
        for _ in 0..<3 { root.deleteLastPathComponent() }
        root.appendPathComponent("Sources/DarwinForgeUI")
        let files = [
            "Claude/IntentDispatcher.swift",
            "JointControlView.swift",
            "Studio/StudioView.swift",
            "Teach/TeachCapture.swift",
            "Pilot/PilotHeadTracker.swift",
            "Expert/WalkDiagnostics/WalkDiagnosticsView.swift",
        ]
        for file in files {
            let source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            let write = try XCTUnwrap(source.range(of: ".setPosition("), "\(file): 위치 쓰기가 없다")
            let before = source[..<write.lowerBound]
            XCTAssertTrue(before.contains("emergencyStopActive"),
                          "\(file): 위치 쓰기 앞에 E-STOP 래치 확인이 없다")
        }
    }
}
