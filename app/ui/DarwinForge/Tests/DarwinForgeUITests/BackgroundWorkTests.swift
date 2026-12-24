import XCTest
import Combine
import SceneKit
@testable import DarwinForgeUI

/// 안 보이는 화면·가려진 창에서 일이 돌지 않게 한 수정들의 회귀 테스트.
///
/// 각 항목은 실제 앱을 샘플링해 찾았거나(조종 화면 연속 렌더) 코드에서 확인한
/// 누수(진행 점 타이머·@Published inout 되쓰기)다.
@MainActor
final class BackgroundWorkTests: XCTestCase {

    // MARK: - 진행 점

    func testProgressDotsPhaseCyclesWithoutATimer() {
        let step = DFProgressDots.stepSeconds
        let base = Date(timeIntervalSinceReferenceDate: 3 * step * 1000)   // 위상 0 시작점
        XCTAssertEqual(DFProgressDots.phase(at: base.addingTimeInterval(step * 0.5)), 0)
        XCTAssertEqual(DFProgressDots.phase(at: base.addingTimeInterval(step * 1.5)), 1)
        XCTAssertEqual(DFProgressDots.phase(at: base.addingTimeInterval(step * 2.5)), 2)
        XCTAssertEqual(DFProgressDots.phase(at: base.addingTimeInterval(step * 3.5)), 0)
        // 기준 시각 이전이어도 0...2 를 벗어나지 않는다.
        for k in 0..<12 {
            let phase = DFProgressDots.phase(at: Date(timeIntervalSinceReferenceDate: -Double(k) * step - 0.01))
            XCTAssertTrue((0...2).contains(phase))
        }
    }

    // MARK: - 조종 화면 3D — 창이 가려지면 쉰다

    func testChaseViewStopsContinuousRenderingWhileOccluded() {
        let view = CockpitChaseSCNView(frame: .zero)
        view.rendersContinuously = true
        view.preferredFramesPerSecond = CockpitChaseSCNView.visibleFramesPerSecond

        view.setOccluded(true)
        XCTAssertFalse(view.rendersContinuously)
        XCTAssertEqual(view.preferredFramesPerSecond, 1)

        view.setOccluded(false)
        XCTAssertTrue(view.rendersContinuously, "다시 보이면 추종 카메라가 이어져야 한다")
        XCTAssertEqual(view.preferredFramesPerSecond, CockpitChaseSCNView.visibleFramesPerSecond)
    }

    // MARK: - 온보드 래치 — 같은 값은 다시 게시하지 않는다

    private func tel2(_ tsMs: Int64, stride: Double) -> OnboardTelemetry {
        OnboardTelemetry(tsMs: tsMs, gyroX: 512, gyroY: 512, gyroZ: 512,
                         accelX: 512, accelY: 512, accelZ: 512,
                         voltageDeciVolts: 0, walking: true, fallen: 0,
                         isTel2: true, phase: 1, seqApplied: 7,
                         latStrideMm: stride, latSideMm: 0, latTurnDeg: 0, latPeriodMs: 600,
                         activeSource: "udp")
    }

    /// 종전 `setIfChanged(&onboardLatch, …)` 는 inout 되쓰기 때문에 값이 같아도 매번 게시했다.
    func testUnchangedOnboardLatchIsNotRepublished() {
        let store = ConnectionStore(harness: RecordingHarness())
        store.ingestOnboardTelemetry(tel2(1_000, stride: 10))   // 기준점
        store.ingestOnboardTelemetry(tel2(1_100, stride: 10))   // 여기서 래치가 잡힌다
        XCTAssertNotNil(store.onboardLatch)

        var publishes = 0
        let cancellable = store.$onboardLatch.dropFirst().sink { _ in publishes += 1 }
        defer { cancellable.cancel() }

        store.ingestOnboardTelemetry(tel2(1_200, stride: 10))
        store.ingestOnboardTelemetry(tel2(1_300, stride: 10))
        XCTAssertEqual(publishes, 0, "래치 값이 같으면 게시하지 않는다")

        store.ingestOnboardTelemetry(tel2(1_400, stride: 25))
        XCTAssertEqual(publishes, 1, "값이 바뀌면 한 번 게시한다")
        XCTAssertEqual(store.onboardLatch?.strideMm, 25)
    }
}
