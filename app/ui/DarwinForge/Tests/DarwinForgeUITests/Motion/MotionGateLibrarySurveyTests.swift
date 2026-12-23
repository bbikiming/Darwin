import XCTest
@testable import ForgeCore
@testable import DarwinForgeUI

/// 앱에 들어 있는 스타터 모션이 송신 게이트에서 어떤 판정을 받는지 고정한다.
///
/// roadmap A02 의 위험: "더 엄격한 게이트가 지금 쓰는 모션을 막을 수 있다."
/// 추측하지 않고 센다 — 어느 페이지가 막히는지, 왜 막히는지.
@MainActor
final class MotionGateLibrarySurveyTests: XCTestCase {

    private func survey() throws -> [(page: MotionPage, report: MotionGateReport)] {
        try StarterMotionLibrary.starterPages().map { page in
            // 로봇이 walkReady 에 서 있다고 보고 (스타터 페이지의 공통 출발 자세) 검사.
            let report = try MotionGate.validate(
                page: page,
                options: MotionGateOptions(currentPose: RobotPose.walkReady.positions))
            return (page, report)
        }
    }

    func testStarterLibraryVerdictsArePinned() throws {
        let results = try survey()
        XCTAssertGreaterThan(results.count, 30, "스타터 라이브러리를 제대로 읽었는지")

        var lines: [String] = []
        for (page, report) in results where report.isBlocked {
            let rules = Set(report.hardFindings.map(\.rule.rawValue)).sorted().joined(separator: ",")
            lines.append("\(page.id):\(rules)")
        }
        print("gate-blocked starter pages (\(lines.count)/\(results.count)): \(lines)")
        XCTAssertEqual(lines, Self.expectedBlocked)
    }

    /// 2026-12 기준으로 게이트에 막히는 스타터 페이지 (`id:하드 규칙`).
    /// 바뀌면 — 한계·임계를 바꿨든 페이지를 고쳤든 — 의도한 것인지 확인하고 갱신한다.
    ///
    /// 결과: 104개 중 3개, 전부 `high_risk` (확인하면 풀린다). 관절 한계·속도·자기충돌·
    /// 0 ms·진입(walkReady 출발 기준) 으로 막히는 스타터 페이지는 **없다**.
    static let expectedBlocked: [String] = ["12:high_risk", "13:high_risk", "17:high_risk"]

    /// 위 세 개는 확인하면 통과한다 — 확인으로 풀리지 않는 하드 소견은 스타터에 없다.
    func testNoStarterPageIsBlockedOnceHighRiskIsConfirmed() throws {
        for page in StarterMotionLibrary.starterPages() {
            let report = try MotionGate.validate(
                page: page,
                options: MotionGateOptions(confirmRisk: true,
                                           currentPose: RobotPose.walkReady.positions))
            XCTAssertFalse(report.isBlocked, "page \(page.id) '\(page.name)': \(report.hardFindings)")
        }
    }

    /// 공식 카탈로그 분류가 페이지 데이터에 실린다 (종전에는 UI 색상에만 있었다).
    func testOfficialCatalogPagesCarryTheirSafetyClass() {
        let pages = OfficialCatalogReference.allPages(startId: 1)
        XCTAssertEqual(pages.count, 16)
        for page in pages {
            let id = Int(page.id)
            let expected: MotionSafetyClass =
                OfficialCatalogReference.allHighRiskIDs.contains(id) ? .highRisk
                : OfficialCatalogReference.placeholderCautionIDs.contains(id) ? .caution : .safe
            XCTAssertEqual(page.safetyClass, expected, "page \(id)")
        }
        XCTAssertEqual(Set(pages.filter { $0.safetyClass == .highRisk }.map(\.id)), [12, 13, 17])
        XCTAssertEqual(Set(pages.filter { $0.safetyClass == .caution }.map(\.id)), [10, 11])
        // 분류되지 않은 공식 ID 는 Safe 로 떨어지지 않는다.
        XCTAssertEqual(OfficialCatalogReference.safetyClass(forOfficialID: 99), .highRisk)
    }
}
