import ForgeCore
import XCTest
@testable import DarwinForgeUI

/// "시뮬에서 확인" 의 상태 전이와 문장. 물리 엔진 없이 가짜 실행기로 본다.
@MainActor
final class MotionSimControllerTests: XCTestCase {

    private let assets = MotionSimAssets(model: URL(fileURLWithPath: "/tmp/scene.xml"),
                                         motions: URL(fileURLWithPath: "/tmp/motion.bin"))

    private func page(_ id: Int, upright: Bool) -> MotionSimPage {
        MotionSimPage(page: id, name: "p\(id)", seconds: 1.5, upright: upright, endTiltDeg: 1,
                      endHeight: 0.34, maxTiltDeg: 12, minHeight: 0.3, maxTorque: 2.1,
                      saturatedSeconds: 0.2, clippedTicks: 0, drift: 0.01, yawChangeDeg: 0,
                      maxTrackingErrorDeg: 3, maxTrackingJoint: 14)
    }

    private func report(passed: Bool, warnings: Int = 0, inSet: Bool = true) -> MotionSimReport {
        MotionSimReport(passed: passed, page: 12, start: "stand", inReferenceSet: inSet,
                        settledHeight: 0.34, warnings: warnings, finite: true,
                        pages: [page(9, upright: true), page(12, upright: passed)])
    }

    private func waitForSheet(_ sim: MotionSimController) async throws -> MotionSimSheet {
        for _ in 0..<400 {
            if let sheet = sim.sheet { return sheet }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("결과가 오지 않음")
        throw CancellationError()
    }

    func testSuccessfulRunShowsReport() async throws {
        let expected = report(passed: true)
        let sim = MotionSimController(available: true, assets: { [assets] in assets },
                                      runner: { page, got in
            XCTAssertEqual(page, 12)
            XCTAssertEqual(got.model.lastPathComponent, "scene.xml")
            return expected
        })
        sim.check(officialPage: 12)
        XCTAssertEqual(sim.runningPage, 12)
        let sheet = try await waitForSheet(sim)
        XCTAssertNil(sim.runningPage)
        XCTAssertEqual(sheet.page, 12)
        XCTAssertEqual(sheet.outcome, .report(expected))
    }

    func testRunnerFailureBecomesReadableMessage() async throws {
        let sim = MotionSimController(available: true, assets: { [assets] in assets },
                                      runner: { _, _ in throw MotionSimError.failed("쪽 200 은 비어 있다") })
        sim.check(officialPage: 200)
        let sheet = try await waitForSheet(sim)
        guard case .failure(let message) = sheet.outcome else { return XCTFail("실패여야 함") }
        XCTAssertTrue(message.contains("쪽 200 은 비어 있다"))
        XCTAssertNil(sim.runningPage)
    }

    func testUnavailableBuildNeverRuns() {
        let sim = MotionSimController(available: false, assets: { [assets] in assets },
                                      runner: { _, _ in XCTFail("돌면 안 됨"); throw MotionSimError.unavailable })
        XCTAssertFalse(sim.isAvailable)
        sim.check(officialPage: 12)
        XCTAssertNil(sim.runningPage)
        guard case .failure(let message)? = sim.sheet?.outcome else { return XCTFail("실패여야 함") }
        XCTAssertTrue(message.contains("Apple Silicon"))
    }

    func testMissingAssetsAreReported() {
        let sim = MotionSimController(available: true, assets: { nil },
                                      runner: { _, _ in XCTFail("돌면 안 됨"); throw MotionSimError.unavailable })
        sim.check(officialPage: 12)
        XCTAssertNil(sim.runningPage)
        guard case .failure(let message)? = sim.sheet?.outcome else { return XCTFail("실패여야 함") }
        XCTAssertTrue(message.contains("자료"))
    }

    func testSecondRequestWhileRunningIsIgnoredAndCancelDropsResult() async throws {
        let gate = DispatchSemaphore(value: 0)
        let sim = MotionSimController(available: true, assets: { [assets] in assets },
                                      runner: { [expected = report(passed: true)] _, _ in
            gate.wait()
            return expected
        })
        sim.check(officialPage: 12)
        sim.check(officialPage: 13)
        XCTAssertEqual(sim.runningPage, 12)
        sim.cancel()
        XCTAssertNil(sim.runningPage)
        gate.signal()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(sim.sheet, "취소한 계산의 결과는 띄우지 않는다")
    }

    // MARK: - 문장

    func testWordingDistinguishesPassFallAndUntrustworthy() {
        let pass = MotionSimSheet(page: 12, outcome: .report(report(passed: true)))
        let fall = MotionSimSheet(page: 12, outcome: .report(report(passed: false)))
        let shaky = MotionSimSheet(page: 12, outcome: .report(report(passed: true, warnings: 3)))
        let failed = MotionSimSheet(page: 12, outcome: .failure("x"))
        XCTAssertTrue(MotionSimReportView.title(pass).contains("서서 끝나요"))
        XCTAssertTrue(MotionSimReportView.title(fall).contains("넘어져요"))
        XCTAssertTrue(MotionSimReportView.title(shaky).contains("믿을 수 없어요"))
        XCTAssertTrue(MotionSimReportView.title(failed).contains("실패"))
        // 수치 경고가 난 결과는 "통과"로 읽히면 안 된다.
        XCTAssertFalse(MotionSimReportView.summary(report(passed: true, warnings: 3)).contains("서 있었어요"))
        XCTAssertTrue(MotionSimReportView.summary(report(passed: true)).contains("9 → 12"))
        XCTAssertNotEqual(MotionSimReportView.icon(pass.outcome), MotionSimReportView.icon(fall.outcome))
    }

    func testCaveatAlwaysSaysItIsTheOfficialOriginalAndFlagsUncoveredPages() {
        let covered = MotionSimReportView.caveat(report(passed: true))
        let uncovered = MotionSimReportView.caveat(report(passed: true, inSet: false))
        XCTAssertTrue(covered.contains("원본"))
        XCTAssertTrue(covered.contains("보장하지는 않아요"))
        XCTAssertFalse(covered.contains("기준 시나리오에 없어서"))
        XCTAssertTrue(uncovered.contains("기준 시나리오에 없어서"))
        XCTAssertEqual(MotionSimReportView.startLabel("prone"), "엎드린 자세")
        XCTAssertTrue(MotionSimReportView.detail(page(12, upright: true)).contains("34 cm"))
    }
}
