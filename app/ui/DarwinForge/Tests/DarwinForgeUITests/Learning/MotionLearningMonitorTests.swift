import XCTest
import ForgeCore
@testable import DarwinForgeUI

/// 학습 모니터의 판단 규칙(순수 함수). 화면은 이 결과를 그리기만 한다.
final class MotionLearningMonitorTests: XCTestCase {
    private func step(_ generation: Int, improved: Bool = false, confirm: MotionLearnConfirm? = nil,
                      passRate: Double = 0.5) -> MotionLearnStep {
        MotionLearnStep(generation: generation, centerCost: 1161.04, bestCost: 388, baselineCost: 1392,
                        improved: improved, sigma: 1.5, passRate: passRate, bestOffsetsDeg: [], state: "s",
                        confirm: confirm)
    }

    private func history(_ improvedAt: Set<Int>, count: Int) -> [MotionLearnStep] {
        (1...count).map { step($0, improved: improvedAt.contains($0)) }
    }

    func testHealthFollowsTheLastImprovement() {
        XCTAssertEqual(MotionLearningMonitor.health(history: []), .waiting)
        XCTAssertEqual(MotionLearningMonitor.health(history: history([], count: 5)), .searching(generations: 5))
        XCTAssertEqual(MotionLearningMonitor.health(history: history([5], count: 5)), .improving(since: 0))
        XCTAssertEqual(MotionLearningMonitor.health(history: history([3], count: 10)), .improving(since: 7))
        // 여덟 세대째 새 최고가 없으면 정체다(경계).
        XCTAssertEqual(MotionLearningMonitor.health(history: history([3], count: 11)), .stalled(since: 8))
        XCTAssertNil(MotionLearningMonitor.generationsSinceImprovement(history([], count: 4)))
    }

    func testHealthSentencesNameTheGenerations() {
        XCTAssertEqual(MotionLearningMonitor.Health.improving(since: 0).detail, "방금 세대에서 더 나은 동작을 찾았어요.")
        XCTAssertEqual(MotionLearningMonitor.Health.improving(since: 3).detail, "3세대 전에 더 나은 동작을 찾았어요.")
        XCTAssertTrue(MotionLearningMonitor.Health.stalled(since: 9).detail.hasPrefix("9세대째 새 최고가 없어요."))
    }

    func testStagesTrackThePhase() {
        typealias State = MotionLearningMonitor.Stage.State
        func states(_ phase: MotionLearningController.Phase, mirror: Bool = true,
                    validation: Bool = false) -> [State] {
            MotionLearningMonitor.stages(phase: phase, hasMirror: mirror, hasValidation: validation).map(\.state)
        }
        XCTAssertEqual(states(.idle), [.pending, .pending, .pending, .pending])
        XCTAssertEqual(states(.preparing), [.active, .pending, .pending, .pending])
        XCTAssertEqual(states(.learning), [.done, .active, .pending, .pending])
        XCTAssertEqual(states(.validating), [.done, .done, .active, .pending])
        XCTAssertEqual(states(.mirrorValidating), [.done, .done, .done, .active])
        // 짝 비교는 실제로 비교했을 때만 끝남으로 센다. 결과가 없으면 대기.
        XCTAssertEqual(states(.finished(stoppedEarly: false), validation: true), [.done, .done, .done, .pending])
        func finished(_ mirror: MotionLearningMonitor.MirrorOutcome) -> MotionLearningMonitor.Stage.State? {
            MotionLearningMonitor.stages(phase: .finished(stoppedEarly: false), hasMirror: true,
                                         hasValidation: true, mirror: mirror).last?.state
        }
        XCTAssertEqual(finished(.compared), .done)
        XCTAssertEqual(finished(.skipped), .skipped)
        XCTAssertEqual(finished(.failed), .failed)
        XCTAssertEqual(MotionLearningMonitor.mirrorOutcome(mirror: nil, skippedAsWorse: false, error: nil), .none)
        XCTAssertEqual(MotionLearningMonitor.mirrorOutcome(mirror: nil, skippedAsWorse: true, error: nil), .skipped)
        XCTAssertEqual(MotionLearningMonitor.mirrorOutcome(mirror: nil, skippedAsWorse: false, error: "x"), .failed)
        // 거울 관계가 아니라 옮기지 않은 응답은 "비교함"이 아니다.
        let partner = MotionLearnTask(page: 13, start: "stand", pages: [9, 13], steps: 2, joints: [7, 8],
                                      dims: 4, inReferenceSet: true)
        let notMirror = MotionLearnMirror(
            fromPage: 12, page: 13, task: partner,
            residual: MotionMirrorResidual(cells: 84, maxRaw: 75, rmsDeg: 1.51, otherMaxRaw: 76, exact: false))
        XCTAssertEqual(MotionLearningMonitor.mirrorOutcome(mirror: notMirror, skippedAsWorse: false, error: nil),
                       .skipped)
        // 나은 동작을 못 찾고 끝났으면 비교 단계는 돌지 않았다.
        XCTAssertEqual(states(.finished(stoppedEarly: true)), [.done, .done, .pending, .pending])
        XCTAssertEqual(states(.failed("x"), mirror: false), [.failed, .failed, .failed])
        // 좌우 짝이 없는 동작에는 넷째 칸이 없다.
        XCTAssertEqual(MotionLearningMonitor.stages(phase: .learning, hasMirror: false, hasValidation: false)
            .map(\.title), ["원본 재기", "학습", "전후 비교"])
    }

    func testRemainingTimeUsesTheRecentMedian() {
        XCTAssertNil(MotionLearningMonitor.remainingSeconds(stepSeconds: [], remaining: 5))
        XCTAssertNil(MotionLearningMonitor.remainingSeconds(stepSeconds: [3], remaining: 0))
        // 최근 다섯 개(2, 3, 3, 4, 40)의 중앙값 3 × 남은 10세대. 앞의 100 은 보지 않는다.
        XCTAssertEqual(MotionLearningMonitor.remainingSeconds(stepSeconds: [100, 3, 2, 40, 4, 3], remaining: 10), 30)
    }

    func testDurationText() {
        XCTAssertEqual(MotionLearningMonitor.durationText(0.2), "약 1초")
        XCTAssertEqual(MotionLearningMonitor.durationText(38.4), "약 38초")
        XCTAssertEqual(MotionLearningMonitor.durationText(60), "약 1분")
        XCTAssertEqual(MotionLearningMonitor.durationText(134), "약 2분 10초")
        XCTAssertEqual(MotionLearningMonitor.durationText(3900), "약 1시간 5분")
    }

    func testConfirmCountsAndReadout() {
        let accepted = MotionLearnConfirm(cost: 1, passed: 91, total: 100, accepted: true)
        let rejected = MotionLearnConfirm(cost: 1, passed: 75, total: 100, accepted: false)
        let steps = [step(1), step(2, improved: true, confirm: accepted), step(3, confirm: rejected)]
        let counts = MotionLearningMonitor.confirmCounts(steps)
        XCTAssertEqual(counts.accepted, 1)
        XCTAssertEqual(counts.rejected, 1)
        XCTAssertEqual(MotionLearningMonitor.readout(steps[0]), "세대 1 · 최고 388.0 · 중심 1161.0 · 통과 50%")
        XCTAssertEqual(MotionLearningMonitor.readout(steps[1]),
                       "세대 2 · 최고 388.0 · 중심 1161.0 · 통과 50% · 확인 91/100 채택")
        XCTAssertEqual(MotionLearningMonitor.readout(steps[2]),
                       "세대 3 · 최고 388.0 · 중심 1161.0 · 통과 50% · 확인 75/100 기각")
        // 확인을 켜지 않은 학습에서 최고가 바뀐 세대.
        XCTAssertEqual(MotionLearningMonitor.readout(step(4, improved: true)),
                       "세대 4 · 최고 388.0 · 중심 1161.0 · 통과 50% · 새 최고")
    }

    func testVerdictBadgesAreDistinct() {
        let titles = [MotionLearnPaired.Verdict.better, .worse, .unclear].map {
            MotionLearningMonitor.verdictBadge($0)
        }
        XCTAssertEqual(titles.map(\.title), ["나아짐", "나빠짐", "구분 안 됨"])
        XCTAssertEqual(Set(titles.map(\.symbol)).count, 3)
    }

    // MARK: 머리의 큰 숫자

    private func evaluation(_ passed: Int) -> MotionLearnEvaluation {
        MotionLearnEvaluation(cost: 1, total: 100, passed: passed, meanSaturatedSeconds: 0,
                              meanMaxTiltDeg: 0, meanMaxTorque: 0)
    }

    func testScoreIsEmptyBeforeAnythingIsMeasured() {
        let score = MotionLearningMonitor.score(phase: .idle, baselineConfirm: nil, history: [], validation: nil)
        XCTAssertNil(score.original)
        XCTAssertNil(score.current)
        XCTAssertNil(score.delta)
        XCTAssertEqual(score.total, 0)
    }

    /// 학습 중에는 확인 세트의 숫자를 잠정으로 보인다 — 지금 최고는 마지막으로 "채택된" 점수다.
    func testScoreWhileLearningUsesTheLastAcceptedConfirmation() {
        let base = MotionLearnConfirm(cost: 1, passed: 86, total: 100)
        let accepted = MotionLearnConfirm(cost: 1, passed: 91, total: 100, accepted: true)
        let rejected = MotionLearnConfirm(cost: 1, passed: 75, total: 100, accepted: false)
        let none = MotionLearningMonitor.score(phase: .learning, baselineConfirm: base,
                                               history: [step(1, confirm: rejected)], validation: nil)
        XCTAssertEqual(none.original, 86)
        XCTAssertEqual(none.current, 86)
        XCTAssertEqual(none.delta, 0)
        XCTAssertTrue(none.provisional)
        let later = MotionLearningMonitor.score(
            phase: .learning, baselineConfirm: base,
            history: [step(1, improved: true, confirm: accepted), step(2, confirm: rejected)], validation: nil)
        XCTAssertEqual(later.current, 91)
        XCTAssertEqual(later.delta, 5)
        XCTAssertEqual(later.currentLabel, "지금 최고")
    }

    /// 전후 비교가 나오면 그 숫자가 확인 세트의 잠정 숫자를 대신한다.
    func testScoreAfterValidationUsesTheHeldOutModels() {
        let paired = MotionLearnPaired(total: 100, bothPassed: 72, improved: 25, worsened: 1, bothFailed: 2,
                                       pValue: 0.0001, pText: "p<0.001", verdict: .better)
        let validation = MotionLearningController.Validation(before: evaluation(73), after: evaluation(97),
                                                             paired: paired)
        let score = MotionLearningMonitor.score(
            phase: .finished(stoppedEarly: false),
            baselineConfirm: MotionLearnConfirm(cost: 1, passed: 86, total: 100), history: [],
            validation: validation)
        XCTAssertEqual(score.original, 73)
        XCTAssertEqual(score.current, 97)
        XCTAssertEqual(score.delta, 24)
        XCTAssertFalse(score.provisional)
        XCTAssertEqual(score.currentLabel, "학습 결과")
    }

    func testGenerationSegments() {
        let rejected = MotionLearnConfirm(cost: 1, passed: 75, total: 100, accepted: false)
        let accepted = MotionLearnConfirm(cost: 1, passed: 91, total: 100, accepted: true)
        let steps = [step(1), step(2, improved: true, confirm: accepted), step(3, confirm: rejected)]
        XCTAssertEqual((0..<5).map { MotionLearningMonitor.segment(index: $0, history: steps) },
                       [.done, .improved, .rejected, .pending, .pending])
    }

    func testCompareHeadlinePercent() {
        XCTAssertEqual(MotionLearningCompareHeadline.percent(evaluation(73)), 73)
        let empty = MotionLearnEvaluation(cost: 0, total: 0, passed: 0, meanSaturatedSeconds: 0,
                                          meanMaxTiltDeg: 0, meanMaxTorque: 0)
        XCTAssertEqual(MotionLearningCompareHeadline.percent(empty), 0)
    }
}
