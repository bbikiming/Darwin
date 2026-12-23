import Foundation
import XCTest
@testable import DarwinForgeUI

/// **A01 (Phase 0)** — 추천기·자동 튜너의 기본값은 실기 데이터만 쓴다.
///
/// 로봇 없는 기구학 시뮬 trial 은 물리가 없어 그 점수로 고른 값이 실기에서 좋다는 근거가
/// 되지 못한다. 시뮬만 쌓인 저장소에서는 추천 대신 "실기 데이터 부족"이 나와야 한다.
@MainActor
final class RealRobotOnlyDefaultsTests: XCTestCase {

    private var root: URL!
    private var store: WalkTrialStore!
    private var recommender: WalkTrialRecommender!

    override func setUp() async throws {
        try await super.setUp()
        root = try DataProtectionFixtures.makeTempRoot("defaults")
        store = WalkTrialStore(testDirectory: root)
        recommender = WalkTrialRecommender(store: store)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        store = nil
        recommender = nil
        try await super.tearDown()
    }

    private func seed(count: Int, isRealRobot: Bool, prefix: String) {
        for i in 0..<count {
            store.append(DataProtectionFixtures.makeTrial(
                id: "\(prefix)\(i)", isRealRobot: isRealRobot, score: 0.9))
        }
    }

    // MARK: - 추천기

    /// **수용 기준**: sim 뿐인 인덱스에서 추천기가 "실기 데이터 부족"을 반환한다.
    func testSimOnlyIndexYieldsInsufficientRealRobotDataNotARecommendation() {
        // 종전 기본값이라면 규칙 기반 + 좌표 하강 추천이 둘 다 나올 만큼 충분한 sim trial.
        seed(count: 8, isRealRobot: false, prefix: "sim")

        let outcome = recommender.recommendOutcome(for: "march")

        XCTAssertEqual(outcome, .insufficientRealRobotData(realTrialCount: 0, simTrialCount: 8))
        XCTAssertTrue(outcome.recommendations.isEmpty)
        XCTAssertEqual(recommender.recommend(for: "march"), [], "기본 aggregator 도 sim 을 근거로 쓰면 안 된다")
        XCTAssertNil(recommender.ruleBased(for: "march"))
        XCTAssertNil(recommender.coordinateDescent(for: "march"))
        XCTAssertNil(recommender.pilotBiased(for: "march"))
        let message = outcome.emptyStateMessage
        XCTAssertEqual(message?.contains("실기 데이터 부족"), true)
        XCTAssertEqual(message?.contains("시뮬 8개"), true, "제외된 sim trial 수를 사용자에게 알려야 한다")
    }

    /// 양성 대조: 같은 trial 이 실기면 추천이 나온다(위 결과가 "데이터가 모자라서"가 아님을 보인다).
    func testSameTrialsFlaggedRealYieldRecommendations() {
        seed(count: 8, isRealRobot: true, prefix: "real")

        let outcome = recommender.recommendOutcome(for: "march")

        let strategies = Set(outcome.recommendations.map(\.strategy))
        XCTAssertTrue(strategies.contains(.ruleBased))
        XCTAssertTrue(strategies.contains(.coordinateDescent))
        XCTAssertNil(outcome.emptyStateMessage)
        // 근거는 전부 실기 trial 이다.
        for rec in outcome.recommendations {
            XCTAssertEqual(rec.sourceBreakdown?.simCount, 0)
        }
    }

    /// 실기 trial 이 조금 있어도 임계에 못 미치면 여전히 "부족" — sim 이 빈자리를 메우지 않는다.
    func testFewRealTrialsAreNotToppedUpWithSimulatedOnes() {
        seed(count: 2, isRealRobot: true, prefix: "real")
        seed(count: 8, isRealRobot: false, prefix: "sim")

        XCTAssertEqual(recommender.recommendOutcome(for: "march"),
                       .insufficientRealRobotData(realTrialCount: 2, simTrialCount: 8))
    }

    /// sim 을 근거로 쓰려면 호출부가 명시해야 한다.
    func testSimulatedTrialsAreUsedOnlyWhenExplicitlyRequested() {
        seed(count: 8, isRealRobot: false, prefix: "sim")

        let outcome = recommender.recommendOutcome(for: "march", includeSimulated: true)

        XCTAssertFalse(outcome.recommendations.isEmpty)
        XCTAssertNil(outcome.emptyStateMessage)
        XCTAssertFalse(recommender.recommend(for: "march", realRobotOnly: false).isEmpty)
    }

    func testEmptyStoreWithSimulatedIncludedReportsGenericInsufficientData() {
        XCTAssertEqual(recommender.recommendOutcome(for: "march", includeSimulated: true),
                       .insufficientData(trialCount: 0))
    }

    // MARK: - 자동 튜너

    private func stabilitySummary(id: String) -> WalkSessionSummary {
        WalkSessionSummary(
            id: id, preset: "march", startTimeIso: "2026-05-30T00:00:00Z",
            durationSec: 10, sampleCount: 100, intensityLevelUsed: 2,
            meanAbsRoll: 2, meanAbsPitch: 2, rollStdev: 1, pitchStdev: 1,
            peakAbsRoll: 5, peakAbsPitch: 5, oscillationScore: 0.5,
            correctorEffectivenessScore: 0.3,
            recommendedIntensityLevel: 3, recommendationReason: "x", confidence: 0.8,
            derivativeTimeSecUsed: 0.12, recommendedDerivativeTimeSec: 0.15,
            baselineTauSecUsed: 5.0, recommendedBaselineTauSec: 5.0,
            stabilityRecommendationReason: "test", stabilityConfidence: 0.7, cautionRatio: 0.2
        )
    }

    /// 시뮬 세션의 summary 는 자동 튜닝 근거가 되지 않는다.
    func testAutoTunerIgnoresSimulatedSessionSummaries() {
        let tuner = WalkSessionAutoTuner(storageRoot: root)
        tuner.record(stabilitySummary(id: "sim"), currentLevel: 2, isRealRobot: false)
        XCTAssertNil(tuner.pendingRecommendation)
        XCTAssertNil(tuner.pendingStabilityRecommendation)
        XCTAssertTrue(tuner.recentSummaries.isEmpty)

        // 양성 대조: 같은 summary 가 실기면 권고가 생긴다.
        tuner.record(stabilitySummary(id: "real"), currentLevel: 2, isRealRobot: true)
        XCTAssertEqual(tuner.pendingRecommendation?.level, 3)
        XCTAssertNotNil(tuner.pendingStabilityRecommendation)
        XCTAssertEqual(tuner.recentSummaries.map(\.id), ["real"])
    }

    /// 시작 시 디스크에서 읽는 history 도 실기 세션만이다.
    func testAutoTunerLoadsOnlyRealRobotSummariesFromDisk() throws {
        for (isReal, preset) in [(true, "slowWalk"), (false, "march")] {
            let logger = try WalkSessionLogger(preset: preset, intensityLevel: 1, appVersion: "test",
                                               isRealRobot: isReal, storageRoot: root)
            try logger.writeSummary(DataProtectionFixtures.makeSummary(
                id: isReal ? "real-session" : "sim-session", preset: preset))
            logger.close()
        }

        let tuner = WalkSessionAutoTuner(storageRoot: root)

        XCTAssertEqual(tuner.recentSummaries.map(\.id), ["real-session"])
    }
}
