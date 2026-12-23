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

        XCTAssertEqual(outcome, .insufficientRealRobotData(
            realTrialCount: 0, onboardTrialCount: 0, simTrialCount: 8))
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
                       .insufficientRealRobotData(realTrialCount: 2, onboardTrialCount: 0,
                                                  simTrialCount: 8))
    }

    /// 온보드(SSH)로 걸은 trial 은 실기(직결)는 아니지만 시뮬도 아니다 — "시뮬 N개"에 섞어
    /// 세면 로봇을 스무 번 걷게 한 사람에게 "실 로봇 0개, 시뮬 20개"라고 말하게 된다.
    func testOnboardWalksAreCountedSeparatelyFromKinematicSim() {
        for i in 0..<3 {
            store.append(DataProtectionFixtures.makeTrial(
                id: "onboard\(i)", isRealRobot: false, robotLink: .onboard))
        }
        store.append(DataProtectionFixtures.makeTrial(
            id: "unconfirmed", isRealRobot: false, robotLink: .onboardUnconfirmed))
        seed(count: 2, isRealRobot: false, prefix: "sim")
        seed(count: 1, isRealRobot: true, prefix: "real")

        let outcome = recommender.recommendOutcome(for: "march")

        XCTAssertEqual(outcome, .insufficientRealRobotData(
            realTrialCount: 1, onboardTrialCount: 4, simTrialCount: 2))
        let message = try? XCTUnwrap(outcome.emptyStateMessage)
        XCTAssertEqual(message?.contains("온보드(SSH) 보행 4개"), true, message ?? "")
        XCTAssertEqual(message?.contains("시뮬 2개"), true, message ?? "")
        XCTAssertEqual(message?.contains("시뮬 6개"), false, "온보드 보행을 시뮬로 셌다")
        // 온보드 trial 은 측정값이 없어 여전히 추천 근거가 아니다.
        XCTAssertTrue(outcome.recommendations.isEmpty)
    }

    /// 실기 trial 이 충분한데 추천을 못 만든 경우는 "부족"이 아니다 — "더 걸으면 나온다"는
    /// 안내가 거짓이 된다. (기준이 될 best trial 의 파일이 사라진 index 로 재현.)
    func testEnoughRealTrialsButNoRecommendationIsNotReportedAsInsufficient() throws {
        // 품질 기준(규칙 기반)에는 못 미치는 실기 trial 6개 — 좌표 하강만 가능한 상태.
        for i in 0..<6 {
            store.append(DataProtectionFixtures.makeTrial(
                id: "real\(i)", isRealRobot: true, score: 0.30 + Double(i) * 0.01,
                endReason: .emergencyStop))
        }
        // 양성 대조: 이 상태에서는 좌표 하강 추천이 나온다(품질 하한이 없다).
        XCTAssertEqual(recommender.recommendOutcome(for: "march").recommendations.map(\.strategy),
                       [.coordinateDescent])

        // best trial(real5)의 파일만 지운다 — index 항목은 남는다.
        try FileManager.default.removeItem(
            at: root.appendingPathComponent("trials/real5.trial.json"))

        let outcome = recommender.recommendOutcome(for: "march")
        XCTAssertEqual(outcome, .noUsableRealTrials(realTrialCount: 6))
        let message = try XCTUnwrap(outcome.emptyStateMessage)
        XCTAssertFalse(message.contains("실기 데이터 부족"), message)
        XCTAssertTrue(message.contains("6개"), message)
    }

    /// "부족" 안내의 기준선은 좌표 하강이 켜지는 개수와 같아야 한다(안내와 동작이 어긋나지 않게).
    func testInsufficientThresholdMatchesCoordinateDescentActivation() {
        let minimum = WalkTrialRecommender.coordinateDescentMinTrials
        for i in 0..<(minimum - 1) {
            store.append(DataProtectionFixtures.makeTrial(
                id: "low\(i)", isRealRobot: true, score: 0.3, endReason: .emergencyStop))
        }
        XCTAssertEqual(recommender.recommendOutcome(for: "march"), .insufficientRealRobotData(
            realTrialCount: minimum - 1, onboardTrialCount: 0, simTrialCount: 0))

        store.append(DataProtectionFixtures.makeTrial(
            id: "low-last", isRealRobot: true, score: 0.3, endReason: .emergencyStop))
        XCTAssertFalse(recommender.recommendOutcome(for: "march").recommendations.isEmpty,
                       "실기 trial 이 \(minimum)개면 추천이 나와야 한다")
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
