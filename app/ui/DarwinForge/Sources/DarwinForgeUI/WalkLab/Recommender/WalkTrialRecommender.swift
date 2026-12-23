import Foundation

/// **v1.16.0 (2026-05-21) — Phase 2: WalkTrial Recommender**.
///
/// 사용자가 워크랩에서 다양한 trial 을 저장 + 라벨링한 결과를 활용해 **다음에 시도할 config**
/// 를 추천. Phase 1 의 `WalkTrialStore` 가 토대 — 정량 outcome + 정성 라벨 모두 학습 신호.
///
/// # 3 Strategy (architect 권고 — strategy pattern)
///
/// 1. **Rule-based** (즉시 가치, 30분 구현)
///    - `stabilityScore ≥ 0.9 AND fallEventCount == 0 AND overallScore ≥ 0.8` → "good trial"
///    - 같은 preset 의 good trial 들의 config 평균 추천
///
/// 2. **1-D Coordinate Descent** (locomotion 연구 권고 — Bayesian opt 보다 실 robot 적합)
///    - 4-D config space 에서 한 axis 만 ±10% 탐색
///    - 5~10 trial 누적 후 활성화
///    - 매 epoch 한 축씩 — period → strideMm → intensity → balanceGain
///
/// 3. **Claude critic** (정성 분석, 이미 ExperimentLoopController 에 인프라 있음)
///    - 본 Recommender 가 직접 호출하지 않고 ExperimentLoopController 와 연계
///    - Phase 2 에선 placeholder — 미래 통합 hook
///
/// # 비유
///
/// 운동 코치 — 선수의 지난 시도들을 보고 "지난 5번 중 6보 보폭 + 600ms 주기 일 때 가장
/// 안정적이었다" 같은 정량 추천. 코치가 직접 실행은 안 시키고 (사용자가 적용 여부 결정) — UI
/// 가 "이 추천 적용" 버튼만 노출.
@MainActor
public final class WalkTrialRecommender {

    public static let shared = WalkTrialRecommender()

    private let store: WalkTrialStore

    public init(store: WalkTrialStore = .shared) {
        self.store = store
    }

    // MARK: - Public entry — 통합 추천

    /// 현재 시도 중인 preset 에 대해 N개 strategy 의 추천을 모두 받는다.
    ///
    /// **A01 (Phase 0) — 기본값 뒤집힘**: 기본은 `realRobotOnly: true`. 로봇 없는 기구학
    /// 시뮬 trial 은 물리가 없어(낙상·미끄러짐·서보 한계가 나타나지 않는다) 그 점수로
    /// 고른 config 는 실기에서의 좋고 나쁨을 말해 주지 않는다. 종전 기본값(sim 포함)은
    /// 그런 trial 로 만든 추천을 실기에 적용할 수 있게 했다. sim 을 섞으려면 호출부가
    /// `realRobotOnly: false` 를 **명시**한다.
    public func recommend(for preset: String) -> [WalkTrialRecommendation] {
        return recommend(for: preset, realRobotOnly: true)
    }

    /// **A01 (Phase 0)** — 추천 또는 "왜 추천이 없는지"를 함께 돌려준다.
    ///
    /// 빈 배열만 돌려주면 UI 는 "추천 없음"과 "실기 데이터가 모자라서 안 냄"을 구분할 수
    /// 없다. 실기 trial 이 모자라 추천이 안 나온 경우 `.insufficientRealRobotData` 로
    /// 실기/온보드/시뮬 trial 수를 알려 준다 — 시뮬만 쌓인 저장소에서는 항상 이 결과다.
    ///
    /// **A01 리뷰 수정**: 빈 결과를 전부 "실기 데이터 부족"으로 돌려주지 않는다.
    /// - 실기 trial 이 좌표 하강 최소 개수(`coordinateDescentMinTrials`) 이상인데도 추천이
    ///   없으면 "더 걸으면 나온다"는 안내는 거짓이다 → `.noUsableRealTrials`.
    /// - 온보드(SSH)로 걸은 trial 은 `isRealRobot == false` 지만 시뮬이 아니다 → 따로 센다.
    ///
    /// - Parameter includeSimulated: true 면 sim trial 도 근거로 쓴다(명시적 선택).
    public func recommendOutcome(for preset: String,
                                 includeSimulated: Bool = false) -> WalkTrialRecommendationOutcome {
        let recs = recommend(for: preset, realRobotOnly: !includeSimulated)
        if !recs.isEmpty { return .recommendations(recs) }
        let all = store.query(filter: TrialFilter(preset: preset))
        if includeSimulated { return .insufficientData(trialCount: all.count) }
        let realCount = all.filter { $0.isRealRobot }.count
        let onboardCount = all.filter { $0.isOnboardLinked }.count
        let simCount = all.count - realCount - onboardCount
        guard realCount < Self.coordinateDescentMinTrials else {
            return .noUsableRealTrials(realTrialCount: realCount)
        }
        return .insufficientRealRobotData(realTrialCount: realCount,
                                          onboardTrialCount: onboardCount,
                                          simTrialCount: simCount)
    }

    /// 좌표 하강이 추천을 내기 시작하는 trial 수. 실기 trial 이 이만큼 쌓이면 (품질과
    /// 무관하게) 좌표 하강이 추천을 낸다 — "실기 데이터 부족" 안내의 기준선이기도 하다.
    public nonisolated static let coordinateDescentMinTrials = 5

    /// 사이클 149 (codex MAJOR #1 fix): realRobotOnly 명시 overload.
    /// 종전 cycle 144 가 pilotBiased(for:realRobotOnly:) overload 만 추가 — recommend(for:)
    /// aggregator 는 default false 로만 호출 → cycle 144 사실상 dead code.
    /// 본 overload 가 3 strategies 모두 realRobotOnly 일관 전파 → audit #6 의 의도 충족.
    public func recommend(for preset: String, realRobotOnly: Bool) -> [WalkTrialRecommendation] {
        var results: [WalkTrialRecommendation] = []

        if let rule = ruleBased(for: preset, realRobotOnly: realRobotOnly) {
            results.append(rule)
        }
        if let coord = coordinateDescent(for: preset, realRobotOnly: realRobotOnly) {
            results.append(coord)
        }
        if let pilot = pilotBiased(for: preset, realRobotOnly: realRobotOnly) {
            results.append(pilot)
        }
        // Claude strategy 는 Phase 2 에선 placeholder. ExperimentLoopController 와 통합 후 별도.

        return results
    }

    // MARK: - Strategy 1: Rule-based

    /// preset 에 대한 good trial 들의 config 평균. trial 부족 (< 3 개) 시 nil.
    /// **v1.16.0.1 fix (critic MAJOR #1)**: 종전 filter 가 overallScore + noFallsOnly 만
    /// → unstable trial (예: stabilityScore=0.4 + smoothnessScore=0.9 = overall 0.65 → 0.8↓
    /// 라 자동 제외) 인데, 실제로는 stabilityScore=0.5 + smoothness=1.0 + energy=0.95
    /// 같은 case 도 overall=0.755 라 제외 → OK 이지만, 가중치 (0.5/0.3/0.2) 로 stability
    /// 절반 가중이 약함. **명시 minStabilityScore=0.7 추가** — 실 robot fall 차단.
    /// **A01**: 기본은 실기 trial 만(`recommend(for:)` 문서 참조).
    public func ruleBased(for preset: String) -> WalkTrialRecommendation? {
        return ruleBased(for: preset, realRobotOnly: true)
    }

    /// **사이클 119 (audit #31, P0)**: realRobotOnly 명시 overload.
    /// sim/real trial 구분 — 추천 카드 rationale 에 비율 표시 + 실 로봇 데이터만으로
    /// 추천 받고 싶을 때 `realRobotOnly: true`.
    public func ruleBased(for preset: String, realRobotOnly: Bool) -> WalkTrialRecommendation? {
        let filter = TrialFilter(
            preset: preset,
            minOverallScore: 0.8,
            minStabilityScore: 0.7,   // critic MAJOR #1 fix — fall 위험 차단.
            noFallsOnly: true,
            realRobotOnly: realRobotOnly  // 사이클 119 audit #31.
        )
        let goodEntries = store.query(filter: filter, sort: .overallDesc)
        guard goodEntries.count >= 3 else { return nil }

        // 상위 5개 trial 로드 — index entry 만으론 config 부족.
        let topIds = goodEntries.prefix(5).map { $0.id }
        let topTrials: [WalkTrial] = topIds.compactMap { store.load(id: $0) }
        guard topTrials.count >= 3 else { return nil }

        let avgTuning = averageTuning(topTrials.map { $0.config.tuning })
        // **v1.16.0.1 fix (critic MAJOR #2)**: 종전 정수 나눗셈 `(sum) / count` 는 truncate
        // (예: [1,1,3] 평균 = 5/3 = 1, 기대 2 round). Double cast + round 으로 정확.
        let intensitySum = topTrials.map { $0.config.intensityLevel }.reduce(0, +)
        let avgIntensity = Int((Double(intensitySum) / Double(topTrials.count)).rounded())
        let avgOverall = topTrials.map { $0.outcome.overallScore }.reduce(0, +) / Double(topTrials.count)

        // **사이클 119 (audit #31)**: sim/real 비율 명시. 호출자/UI 가 "데이터 출처 신뢰" 판정.
        let realCount = topTrials.filter { $0.config.isRealRobot }.count
        let simCount = topTrials.count - realCount
        let breakdown = realRobotOnly
            ? "실로봇 \(realCount)개 (sim 제외)"
            : "실로봇 \(realCount)개 / 시뮬 \(simCount)개"

        return WalkTrialRecommendation(
            strategy: .ruleBased,
            preset: preset,
            tuning: avgTuning,
            intensityLevel: avgIntensity,
            balanceConfig: topTrials.first?.config.balanceConfig ?? .defaultRobotis,
            dataMaturity: min(1.0, Double(topTrials.count) / 5.0),
            rationale: "상위 \(topTrials.count) good trial 평균 (avg score \(Int(avgOverall * 100))/100, \(breakdown))",
            sourceSampleIds: topIds,
            // 사이클 147 (IMPLEMENTATION audit #16): UI 가 sim/real 비율 badge 표시.
            sourceBreakdown: WalkTrialRecommendation.SourceBreakdown(
                realRobotCount: realCount, simCount: simCount)
        )
    }

    // MARK: - Strategy 2: 1-D Coordinate Descent

    /// 4-D config space (period × stride × intensity × balanceGain) 의 한 axis 를 +10% 또는 -10%
    /// 탐색. baseline = 같은 preset 의 best trial. trial < 5 일 때 nil.
    /// **A01**: 기본은 실기 trial 만(`recommend(for:)` 문서 참조).
    public func coordinateDescent(for preset: String) -> WalkTrialRecommendation? {
        return coordinateDescent(for: preset, realRobotOnly: true)
    }

    /// **사이클 129 (codex MAJOR fix — audit #31 partial)**: realRobotOnly overload.
    /// 종전 ruleBased 만 realRobotOnly 분기 — coordinateDescent 가 fallback path 인데
    /// sim/real 구분 0 → 사용자가 sim 데이터 기반 탐색을 실 데이터로 오해.
    /// rationale 에 sim/real count + 출처 명시.
    public func coordinateDescent(for preset: String, realRobotOnly: Bool) -> WalkTrialRecommendation? {
        let filter = TrialFilter(preset: preset, realRobotOnly: realRobotOnly)
        let allEntries = store.query(filter: filter, sort: .overallDesc)
        guard allEntries.count >= Self.coordinateDescentMinTrials else { return nil }

        // Baseline = best trial.
        guard let bestId = allEntries.first?.id,
              let best = store.load(id: bestId)
        else { return nil }

        // 다음 탐색 axis 결정 — round-robin (trial 수 % 4).
        let axisIndex = allEntries.count % 4
        let axes: [CoordAxis] = [.period, .stride, .intensity, .balanceGain]
        let axis = axes[axisIndex]

        // ±10% sign 결정 — 같은 axis 의 마지막 변화 방향 반전 또는 무변화면 +.
        let sign: Double = allEntries.count % 2 == 0 ? 1.0 : -1.0
        let nudge = 0.10 * sign

        var newTuning = best.config.tuning
        var newIntensity = best.config.intensityLevel
        let rationale: String

        switch axis {
        case .period:
            let newVal = max(350, min(1000, best.config.tuning.periodMs * (1.0 + nudge)))
            newTuning = TuningSnapshot(
                strideMm: best.config.tuning.strideMm,
                sideMm: best.config.tuning.sideMm,
                turnDeg: best.config.tuning.turnDeg,
                periodMs: newVal,
                footHeightMm: best.config.tuning.footHeightMm,
                balanceGain: best.config.tuning.balanceGain
            )
            rationale = "주기 \(Int(best.config.tuning.periodMs))ms → \(Int(newVal))ms (\(sign > 0 ? "+" : "")10%)"

        case .stride:
            let newVal = max(0, min(50, best.config.tuning.strideMm * (1.0 + nudge)))
            newTuning = TuningSnapshot(
                strideMm: newVal,
                sideMm: best.config.tuning.sideMm,
                turnDeg: best.config.tuning.turnDeg,
                periodMs: best.config.tuning.periodMs,
                footHeightMm: best.config.tuning.footHeightMm,
                balanceGain: best.config.tuning.balanceGain
            )
            rationale = "보폭 \(Int(best.config.tuning.strideMm))mm → \(Int(newVal))mm (\(sign > 0 ? "+" : "")10%)"

        case .intensity:
            // intensity 는 정수 0..4, ±1 step.
            let delta = sign > 0 ? 1 : -1
            newIntensity = max(0, min(4, best.config.intensityLevel + delta))
            rationale = "보정 강도 \(best.config.intensityLevel) → \(newIntensity)"

        case .balanceGain:
            let newVal = max(0, min(5, best.config.tuning.balanceGain * (1.0 + nudge)))
            newTuning = TuningSnapshot(
                strideMm: best.config.tuning.strideMm,
                sideMm: best.config.tuning.sideMm,
                turnDeg: best.config.tuning.turnDeg,
                periodMs: best.config.tuning.periodMs,
                footHeightMm: best.config.tuning.footHeightMm,
                balanceGain: newVal
            )
            rationale = "균형 게인 \(String(format: "%.2f", best.config.tuning.balanceGain)) → \(String(format: "%.2f", newVal)) (\(sign > 0 ? "+" : "")10%)"
        }

        // **사이클 129 (codex MAJOR fix — audit #31 partial)**: sim/real 비율 명시.
        // baseline trial 의 출처가 시뮬인지 실 로봇인지 사용자가 즉시 인지.
        // realRobotOnly=true 면 "실로봇 데이터 기반 (sim 제외)" 단정, false 면 실 출처 표시.
        let baselineSource = realRobotOnly
            ? "실로봇 데이터 기반 (sim 제외)"
            : (best.config.isRealRobot ? "실로봇 baseline" : "시뮬 baseline")

        return WalkTrialRecommendation(
            strategy: .coordinateDescent,
            preset: preset,
            tuning: newTuning,
            intensityLevel: newIntensity,
            balanceConfig: best.config.balanceConfig,
            dataMaturity: min(1.0, Double(allEntries.count) / 10.0),
            rationale: "좌표 하강: \(rationale). 베이스라인 score \(Int(best.outcome.overallScore * 100))/100 (\(baselineSource))",
            sourceSampleIds: [bestId],
            // 사이클 147 (IMPLEMENTATION audit #16): 단일 baseline → real=1 or sim=1.
            sourceBreakdown: WalkTrialRecommendation.SourceBreakdown(
                realRobotCount: best.config.isRealRobot ? 1 : 0,
                simCount: best.config.isRealRobot ? 0 : 1)
        )
    }

    // MARK: - Strategy 3: Pilot-biased (Cycle 16)

    /// **v1.20.9 (2026-05-22) 사이클 16 + 사이클 16-fix (코덱스)** — pilot stick 입력의 peak abs
    /// amplitude 를 사용자 comfort zone 으로 해석. trial.config.pilotInputs (Cycle 7) + advanced
    /// 모드에서만 신뢰 가능 (CRITICAL fix).
    ///
    /// # 비유
    ///
    /// 사용자가 자전거 타며 "이 정도 속도가 편하다" 라고 결정하는 것과 같음. 단, 자전거 페달과
    /// 바퀴 연결이 풀려있으면 (advanced=false) 페달 밟은 양은 속도 신뢰 신호 못 됨 → 제외.
    ///
    /// # 필터 (사이클 16-fix 코덱스 검수 반영)
    ///
    /// - preset 일치
    /// - pilotInputs != nil (Cycle 7 이후 trial)
    /// - **wasAdvancedMode == true** (CRITICAL — slider/pilot 이 실제 walking 에 반영된 trial 만)
    /// - **moveEventCount >= 10** (HIGH 1 — stop/emergency 제외 실 move 입력)
    /// - **!emergencyTriggered** (HIGH 1 — 비상 정지 trial 제외)
    /// - overall >= 0.75 (상향 — 0.7 → 0.75, noise 차단)
    /// - minStability >= 0.7
    /// - falls == 0
    ///
    /// trial 부족 (< 3 개) 시 nil (상향 — 2 → 3).
    /// **A01**: 기본은 실기 trial 만(`recommend(for:)` 문서 참조).
    public func pilotBiased(for preset: String) -> WalkTrialRecommendation? {
        return pilotBiased(for: preset, realRobotOnly: true)
    }

    /// 사이클 144 (IMPLEMENTATION audit #6): realRobotOnly 명시 overload.
    /// 종전 pilotBiased 는 ruleBased / coordinateDescent 와 달리 realRobotOnly 분기 없음
    /// → sim 자동 생성 piloted trial 이 추천에 섞임. cycle 119/129 패턴 일치.
    /// 호출자가 robot 연결 상태 알고 있을 때 `realRobotOnly: true` 로 안전 모드 추천.
    public func pilotBiased(for preset: String, realRobotOnly: Bool) -> WalkTrialRecommendation? {
        let filter = TrialFilter(preset: preset, minOverallScore: 0.75,
                                  minStabilityScore: 0.7, noFallsOnly: true,
                                  realRobotOnly: realRobotOnly)
        let allEntries = store.query(filter: filter, sort: .overallDesc)
        // **MEDIUM 1 fix**: filter 먼저, prefix 나중 — non-pilot trial 이 top 10 점유 시 손실 차단.
        // **LOW 2 fix**: tuple (trial, pilot) 으로 force unwrap 제거.
        let candidates: [(trial: WalkTrial, pilot: PilotInputSummary)] = allEntries.compactMap { entry in
            guard let trial = store.load(id: entry.id),
                  let pilot = trial.config.pilotInputs,
                  trial.config.wasAdvancedMode,                  // CRITICAL fix
                  pilot.moveEventCount >= 10,                    // HIGH 1
                  !pilot.emergencyTriggered                      // HIGH 1
            else { return nil }
            return (trial, pilot)
        }
        let topPiloted = Array(candidates.prefix(10))
        guard topPiloted.count >= 3 else { return nil }          // 상향 2→3

        let n = Double(topPiloted.count)
        // **HIGH 2 fix**: peakAbs* — 음수 방향 입력도 신뢰 (왼쪽/시계/후진).
        let avgAbsPeakStride = topPiloted.map { $0.pilot.peakAbsStrideMm }.reduce(0, +) / n
        let avgAbsPeakSide   = topPiloted.map { $0.pilot.peakAbsSideMm   }.reduce(0, +) / n
        let avgAbsPeakTurn   = topPiloted.map { $0.pilot.peakAbsTurnDeg  }.reduce(0, +) / n
        // 다른 tuning 축은 trial 의 평균 (slider 가 결정).
        let baseTuning = averageTuning(topPiloted.map { $0.trial.config.tuning })
        let pilotTuning = TuningSnapshot(
            strideMm: avgAbsPeakStride,
            sideMm: avgAbsPeakSide,
            turnDeg: avgAbsPeakTurn,
            periodMs: baseTuning.periodMs,
            footHeightMm: baseTuning.footHeightMm,
            balanceGain: baseTuning.balanceGain
        )
        let intensitySum = topPiloted.map { $0.trial.config.intensityLevel }.reduce(0, +)
        let avgIntensity = Int((Double(intensitySum) / n).rounded())
        let totalMoveSum = topPiloted.map { $0.pilot.moveEventCount }.reduce(0, +)

        // 사이클 147 (IMPLEMENTATION audit #16): sim/real breakdown 계산.
        let pilotRealCount = topPiloted.filter { $0.trial.config.isRealRobot }.count
        let pilotSimCount = topPiloted.count - pilotRealCount

        return WalkTrialRecommendation(
            strategy: .pilotBiased,
            preset: preset,
            tuning: pilotTuning,
            intensityLevel: avgIntensity,
            // **LOW 1 partial fix**: top-score piloted trial 의 config — 향후 group-by 가능.
            balanceConfig: topPiloted.first?.trial.config.balanceConfig ?? .defaultRobotis,
            // **MEDIUM 2 fix**: dataMaturity cap 상향 (5→10), pilot noisy 라 더 보수적.
            dataMaturity: min(1.0, n / 10.0),
            rationale: "\(Int(n))개 advanced+piloted trial — abs peak avg: stride \(Int(avgAbsPeakStride))mm / side \(Int(avgAbsPeakSide))mm / turn \(Int(avgAbsPeakTurn))° (총 \(totalMoveSum) move events)",
            sourceSampleIds: topPiloted.map { $0.trial.id },
            sourceBreakdown: WalkTrialRecommendation.SourceBreakdown(
                realRobotCount: pilotRealCount, simCount: pilotSimCount)
        )
    }

    // MARK: - Helpers

    private func averageTuning(_ tunings: [TuningSnapshot]) -> TuningSnapshot {
        let n = Double(tunings.count)
        return TuningSnapshot(
            strideMm: tunings.map { $0.strideMm }.reduce(0, +) / n,
            sideMm: tunings.map { $0.sideMm }.reduce(0, +) / n,
            turnDeg: tunings.map { $0.turnDeg }.reduce(0, +) / n,
            periodMs: tunings.map { $0.periodMs }.reduce(0, +) / n,
            footHeightMm: tunings.map { $0.footHeightMm }.reduce(0, +) / n,
            balanceGain: tunings.map { $0.balanceGain }.reduce(0, +) / n
        )
    }
}

// MARK: - Recommendation 결과 (A01)

/// `recommendOutcome(for:)` 의 결과 — 추천이 있거나, 없는 이유가 있다.
public enum WalkTrialRecommendationOutcome: Equatable, Sendable {
    /// 추천 1건 이상.
    case recommendations([WalkTrialRecommendation])
    /// 실기(직결) trial 이 모자라 추천을 내지 않음. 온보드(SSH) 보행과 기구학 시뮬은
    /// 근거에서 제외되며 서로 따로 센다 — 온보드는 로봇이 실제로 걸었지만 측정값이 없다.
    case insufficientRealRobotData(realTrialCount: Int, onboardTrialCount: Int, simTrialCount: Int)
    /// 실기 trial 은 충분한데 추천을 만들지 못함(기준 trial 파일을 읽지 못하는 등).
    /// trial 을 더 쌓아도 해결되지 않으므로 "부족" 안내와 구분한다.
    case noUsableRealTrials(realTrialCount: Int)
    /// 시뮬 포함으로 물었는데도 trial 이 모자람.
    case insufficientData(trialCount: Int)

    /// 추천 목록(없으면 빈 배열).
    public var recommendations: [WalkTrialRecommendation] {
        if case .recommendations(let recs) = self { return recs }
        return []
    }

    /// 추천이 없을 때 사용자에게 보여 줄 한 줄. 추천이 있으면 nil.
    public var emptyStateMessage: String? {
        switch self {
        case .recommendations:
            return nil
        case .insufficientRealRobotData(let real, let onboard, let sim):
            var excluded: [String] = []
            if onboard > 0 { excluded.append("온보드(SSH) 보행 \(onboard)개는 측정값이 없어") }
            if sim > 0 { excluded.append("시뮬 \(sim)개는 물리가 없어") }
            let excludedText = excluded.isEmpty
                ? "" : " " + excluded.joined(separator: ", ") + " 추천 근거에서 제외."
            return "실기 데이터 부족 — 이 preset 의 실 로봇(직결) trial \(real)개 "
                + "(\(WalkTrialRecommender.coordinateDescentMinTrials)개부터 추천이 나옵니다)."
                + excludedText
        case .noUsableRealTrials(let real):
            return "추천을 만들지 못했습니다 — 이 preset 의 실 로봇 trial 은 \(real)개 있지만 "
                + "기준으로 삼을 trial 파일을 읽지 못했습니다. trial 을 더 쌓는 것으로는 해결되지 않습니다."
        case .insufficientData(let count):
            return "데이터 부족 — 이 preset 의 trial \(count)개."
        }
    }
}

// MARK: - Recommendation 데이터

/// Recommender 가 산출하는 한 건의 추천.
public struct WalkTrialRecommendation: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let strategy: Strategy
    public let preset: String
    public let tuning: TuningSnapshot
    public let intensityLevel: Int
    public let balanceConfig: BalanceExperimentConfig
    /// 0..1 — 데이터 sample 수 기반 (5+ 가 만점).
    /// **v1.16.0.1 fix (architect)**: 종전 `confidence` 는 statistical confidence 가 아니라
    /// sample-size proxy (`min(1.0, count/5)`). 사용자/외부 LLM 이 "통계 신뢰도" 로 오해 가능
    /// → `dataMaturity` 로 rename. 의미: "이 추천이 충분한 데이터에 기반하는가" (0..1).
    public let dataMaturity: Double
    public let rationale: String
    /// 추천 근거가 된 trial ID 목록 — 사용자가 클릭 시 원본 trial 로 이동.
    public let sourceSampleIds: [String]
    /// 사이클 147 (IMPLEMENTATION audit #16, #6): 실로봇/시뮬 trial 비율.
    /// 사용자가 추천을 적용하기 전 "이 추천이 시뮬 데이터 기반인가" 확인할 수 있음.
    /// nil = 분류 정보 미수집 (legacy / Phase 4 이전 추천). 대안 호환을 위해 optional.
    public let sourceBreakdown: SourceBreakdown?

    public struct SourceBreakdown: Equatable, Sendable, Codable {
        public let realRobotCount: Int
        public let simCount: Int
        public init(realRobotCount: Int, simCount: Int) {
            self.realRobotCount = realRobotCount
            self.simCount = simCount
        }
        public var total: Int { realRobotCount + simCount }
        /// 실로봇 비율 (0..1). total == 0 일 때 0.
        public var realRatio: Double {
            guard total > 0 else { return 0 }
            return Double(realRobotCount) / Double(total)
        }
        /// 사용자 표시 라벨 — "실 로봇 N · 시뮬 M".
        public var displayLabel: String {
            if realRobotCount == 0 && simCount > 0 {
                return "시뮬 \(simCount) (실 로봇 데이터 없음)"
            }
            if simCount == 0 && realRobotCount > 0 {
                return "실 로봇 \(realRobotCount)"
            }
            return "실 로봇 \(realRobotCount) · 시뮬 \(simCount)"
        }
    }

    public enum Strategy: String, Sendable, Equatable, CaseIterable {
        case ruleBased
        case coordinateDescent
        /// **v1.16.0.1 (2026-05-21) — critic Minor #4**: 본 case 는 ExperimentLoopController
        /// + WalkSessionClaudeCritic 와 미래 통합 path 의 placeholder. Phase 2 에선 미사용
        /// (Recommender 가 직접 instantiate 안 함). 추후 ClaudeCriticResponse 를 본 Recommendation
        /// 으로 wrap 하는 adapter 추가 시 사용. 현재는 enum exhaustive 완전성을 위해 보존.
        case claudeCritic
        /// **v1.20.9 (2026-05-22) 사이클 16** — pilot stick 입력 평균 기반.
        /// trial.config.pilotInputs.peak* 값들의 평균을 사용자 comfort zone 으로 해석.
        case pilotBiased

        public var label: String {
            switch self {
            case .ruleBased:          return "규칙 기반 (good trial 평균)"
            case .coordinateDescent:  return "좌표 하강 (1축 ±10%)"
            case .claudeCritic:       return "Claude 분석 (추후 통합)"
            case .pilotBiased:        return "조종 기반 (사용자 comfort)"
            }
        }

        public var icon: String {
            switch self {
            case .ruleBased:          return "chart.bar.fill"
            case .coordinateDescent:  return "arrow.up.and.down.righttriangle.up.righttriangle.down"
            case .claudeCritic:       return "brain"
            case .pilotBiased:        return "gamecontroller.fill"
            }
        }
    }

    public init(
        id: UUID = UUID(),
        strategy: Strategy,
        preset: String,
        tuning: TuningSnapshot,
        intensityLevel: Int,
        balanceConfig: BalanceExperimentConfig,
        dataMaturity: Double,
        rationale: String,
        sourceSampleIds: [String],
        sourceBreakdown: SourceBreakdown? = nil
    ) {
        self.id = id
        self.strategy = strategy
        self.preset = preset
        self.tuning = tuning
        self.intensityLevel = intensityLevel
        self.balanceConfig = balanceConfig
        self.dataMaturity = dataMaturity
        self.rationale = rationale
        self.sourceSampleIds = sourceSampleIds
        self.sourceBreakdown = sourceBreakdown
    }
}

// MARK: - Internal types

private enum CoordAxis {
    case period, stride, intensity, balanceGain
}
