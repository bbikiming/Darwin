import ForgeCore
import SwiftUI

// 모션 학습의 "잘 되고 있나"를 한눈에 보여 주는 모니터.
//
// 글로만 적던 진행·결과를 단계 막대, 숫자 타일, 세대별 그래프, 통과율 구간 그림으로 바꾼다.
// 판단 규칙은 전부 `MotionLearningMonitor` 의 순수 함수에 두고 시험한다 — 화면은 그 결과를 그리기만 한다.
// 색만으로 전하지 않는다: 상태에는 늘 기호와 글자가 같이 간다.

// MARK: - 판단 (순수 함수)

enum MotionLearningMonitor {
    /// 단계 막대의 한 칸.
    struct Stage: Equatable {
        /// skipped = 그 단계를 일부러 돌리지 않았다(끝났지만 한 일이 없다).
        enum State: Equatable { case done, active, pending, failed, skipped }
        let title: String
        let state: State
    }

    /// 학습 중의 건강 신호. 선별·확인 세트에서 본 것이라 "실제로 나아졌는가"는 끝의 전후 비교가 가린다.
    enum Health: Equatable {
        /// 아직 한 세대도 끝나지 않았다.
        case waiting
        /// 원본보다 나은 동작을 아직 못 찾았다(지난 세대 수).
        case searching(generations: Int)
        /// 최근에 새 최고를 찾았다(마지막으로 찾은 뒤 지난 세대 수).
        case improving(since: Int)
        /// 한동안 새 최고가 없다(마지막으로 찾은 뒤 지난 세대 수).
        case stalled(since: Int)

        var title: String {
            switch self {
            case .waiting: return "첫 세대를 기다리는 중"
            case .searching: return "아직 찾는 중"
            case .improving: return "나아지는 중"
            case .stalled: return "정체"
            }
        }

        var detail: String {
            switch self {
            case .waiting:
                return "한 세대가 끝나면 그래프가 그려져요."
            case .searching(let generations):
                return "\(generations)세대 동안 원본보다 나은 동작을 못 찾았어요. 초반에는 흔한 일이에요."
            case .improving(let since):
                return since == 0 ? "방금 세대에서 더 나은 동작을 찾았어요."
                    : "\(since)세대 전에 더 나은 동작을 찾았어요."
            case .stalled(let since):
                return "\(since)세대째 새 최고가 없어요. 멈추고 지금 결과를 비교해도 돼요."
            }
        }

        var symbol: String {
            switch self {
            case .waiting: return "hourglass"
            case .searching: return "magnifyingglass"
            case .improving: return "arrow.up.right.circle.fill"
            case .stalled: return "pause.circle"
            }
        }
    }

    /// 새 최고가 이만큼의 세대 동안 없으면 정체로 본다.
    static let stallGenerations = 8

    /// 마지막으로 최고가 바뀐 뒤 지난 세대 수. 한 번도 안 바뀌었으면 nil.
    static func generationsSinceImprovement(_ history: [MotionLearnStep]) -> Int? {
        guard let last = history.lastIndex(where: \.improved) else { return nil }
        return history.count - 1 - last
    }

    static func health(history: [MotionLearnStep]) -> Health {
        guard !history.isEmpty else { return .waiting }
        guard let since = generationsSinceImprovement(history) else {
            return .searching(generations: history.count)
        }
        return since >= stallGenerations ? .stalled(since: since) : .improving(since: since)
    }

    /// 짝 비교 단계가 어떻게 끝났는가. 끝났다고 다 "비교했다"가 아니다.
    enum MirrorOutcome: Equatable {
        /// 아직 결과가 없다.
        case none
        /// 보정을 짝 동작에 옮겨 실제로 비교했다.
        case compared
        /// 옮기지 않았다(거울 관계가 아니거나, 이 동작에서 나빠진 보정이라).
        case skipped
        /// 비교하다 오류가 났다.
        case failed
    }

    static func mirrorOutcome(mirror: MotionLearnMirror?, skippedAsWorse: Bool,
                              error: String?) -> MirrorOutcome {
        if let mirror {
            return mirror.residual.exact && mirror.comparison != nil ? .compared : .skipped
        }
        if error != nil { return .failed }
        return skippedAsWorse ? .skipped : .none
    }

    /// 단계 막대. 좌우 짝 동작이 있는 동작만 넷째 칸을 둔다.
    static func stages(phase: MotionLearningController.Phase, hasMirror: Bool,
                       hasValidation: Bool, mirror: MirrorOutcome = .none) -> [Stage] {
        var titles = ["원본 재기", "학습", "전후 비교"]
        if hasMirror { titles.append("짝 비교") }
        let active: Int?
        var failed = false
        switch phase {
        case .idle: active = nil
        case .preparing: active = 0
        case .learning: active = 1
        case .validating: active = 2
        case .mirrorValidating: active = 3
        case .finished: active = titles.count
        case .failed: active = nil; failed = true
        }
        return titles.enumerated().map { index, title in
            let state: Stage.State
            if failed {
                state = .failed
            } else if case .finished = phase {
                // 나은 동작을 못 찾고 끝났으면 비교 단계는 돌지 않았다.
                if index >= 2 && !hasValidation {
                    state = .pending
                } else if index == 3 {
                    switch mirror {
                    case .compared: state = .done
                    case .skipped: state = .skipped
                    case .failed: state = .failed
                    case .none: state = .pending
                    }
                } else {
                    state = .done
                }
            } else if let active {
                state = index < active ? .done : (index == active ? .active : .pending)
            } else {
                state = .pending
            }
            return Stage(title: title, state: state)
        }
    }

    /// 남은 시간(초). 최근 세대들의 중앙값 × 남은 세대 수. 잴 것이 없으면 nil.
    static func remainingSeconds(stepSeconds: [Double], remaining: Int) -> Double? {
        guard remaining > 0, !stepSeconds.isEmpty else { return nil }
        let recent = stepSeconds.suffix(5).sorted()
        return recent[recent.count / 2] * Double(remaining)
    }

    /// "약 40초" · "약 2분 10초" · "약 1시간 5분".
    static func durationText(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "약 \(max(total, 1))초" }
        if total < 3600 {
            let (m, s) = (total / 60, (total % 60) / 10 * 10)
            return s == 0 ? "약 \(m)분" : "약 \(m)분 \(s)초"
        }
        return "약 \(total / 3600)시간 \((total % 3600) / 60)분"
    }

    /// 확인 세트의 채택·기각 횟수.
    static func confirmCounts(_ history: [MotionLearnStep]) -> (accepted: Int, rejected: Int) {
        let checks = history.compactMap(\.confirm)
        let accepted = checks.filter { $0.accepted == true }.count
        return (accepted, checks.count - accepted)
    }

    /// 그래프 위 한 줄: 가리킨 세대의 값.
    static func readout(_ step: MotionLearnStep) -> String {
        var text = String(format: "세대 %d · 최고 %.1f · 중심 %.1f · 통과 %.0f%%",
                          step.generation, step.bestCost, step.centerCost, step.passRate * 100)
        if let confirm = step.confirm {
            text += " · 확인 \(confirm.passed)/\(confirm.total) " + (confirm.accepted == true ? "채택" : "기각")
        } else if step.improved {
            text += " · 새 최고"
        }
        return text
    }

    /// 머리의 큰 숫자: 흔든 모델 가운데 서서 끝난 벌 수, 원본 대 지금.
    struct Score: Equatable {
        /// 원본이 선 벌 수. 아직 재지 않았으면 nil.
        let original: Int?
        /// 지금(학습 중에는 지금까지의 최고, 끝나면 학습 결과)이 선 벌 수.
        let current: Int?
        /// 굴린 벌 수(0 이면 아직 없다).
        let total: Int
        /// 어느 세트의 숫자인지.
        let caption: String
        /// 오른쪽 숫자의 이름표("지금 최고" / "학습 결과").
        let currentLabel: String
        /// 학습 중의 확인 세트 숫자인가(최종 판정이 아니다).
        let provisional: Bool

        var delta: Int? {
            guard let original, let current else { return nil }
            return current - original
        }
    }

    /// 전후 비교가 끝났으면 그 숫자, 학습 중이면 확인 세트의 숫자(잠정), 그것도 없으면 빈 게이지.
    static func score(phase: MotionLearningController.Phase, baselineConfirm: MotionLearnConfirm?,
                      history: [MotionLearnStep],
                      validation: MotionLearningController.Validation?) -> Score {
        if let validation {
            return Score(original: validation.before.passed, current: validation.after.passed,
                         total: validation.after.total,
                         caption: "학습에 쓰지 않은 새 모델 \(validation.after.total)벌 중 서서 끝난 수",
                         currentLabel: "학습 결과", provisional: false)
        }
        if let baselineConfirm {
            // 지금까지의 최고 = 마지막으로 채택된 확인 점수. 채택이 없으면 원본 그대로다.
            let best = history.compactMap(\.confirm).last { $0.accepted == true } ?? baselineConfirm
            return Score(original: baselineConfirm.passed, current: best.passed, total: baselineConfirm.total,
                         caption: "확인 세트 \(baselineConfirm.total)벌 중 서서 끝난 수",
                         currentLabel: "지금 최고", provisional: true)
        }
        return Score(original: nil, current: nil, total: 0,
                     caption: phase == .idle ? "학습을 시작하면 여기에 점수가 떠요" : "원본을 재는 중이에요",
                     currentLabel: "지금 최고", provisional: true)
    }

    /// 세대 칸 하나의 상태.
    enum Segment: Equatable { case pending, done, improved, rejected }

    static func segment(index: Int, history: [MotionLearnStep]) -> Segment {
        guard history.indices.contains(index) else { return .pending }
        let step = history[index]
        if step.improved { return .improved }
        if let confirm = step.confirm, confirm.accepted != true { return .rejected }
        return .done
    }

    /// 짝 판정의 이름·기호.
    static func verdictBadge(_ verdict: MotionLearnPaired.Verdict) -> (title: String, symbol: String) {
        switch verdict {
        case .better: return ("나아짐", "checkmark.seal.fill")
        case .worse: return ("나빠짐", "xmark.octagon.fill")
        case .unclear: return ("구분 안 됨", "questionmark.circle.fill")
        }
    }
}

private extension MotionLearnPaired.Verdict {
    var tint: Color {
        switch self {
        case .better: return DFColor.success
        case .worse: return DFColor.danger
        case .unclear: return DFColor.warning
        }
    }
}

// MARK: - HUD 팔레트
//
// 상태 머리는 게임 HUD 처럼 늘 어두운 판 위에 그린다(밝은 테마에서도). 앱의 나머지는 플랫이지만 이 판은
// "지금 몇 벌이 서 있나"를 한눈에 꽂히게 하려고 일부러 튀게 둔다. 색은 이 판 안에서만 쓴다.

enum MotionLearningHUD {
    static let top = Color(red: 0.055, green: 0.085, blue: 0.150)
    static let bottom = Color(red: 0.020, green: 0.030, blue: 0.060)
    static let cyan = Color(red: 0.21, green: 0.88, blue: 1.00)
    static let green = Color(red: 0.24, green: 1.00, blue: 0.64)
    static let amber = Color(red: 1.00, green: 0.78, blue: 0.24)
    static let red = Color(red: 1.00, green: 0.35, blue: 0.43)
    static let text = Color.white
    static let dim = Color.white.opacity(0.62)
    static let track = Color.white.opacity(0.10)

    static func tint(_ verdict: MotionLearnPaired.Verdict) -> Color {
        switch verdict {
        case .better: return green
        case .worse: return red
        case .unclear: return amber
        }
    }
}

// MARK: - 상태 머리: 큰 게이지 · 원본 대 지금 · 세대 칸 · 단계

struct MotionLearningMonitorHeader: View {
    let title: String
    let detail: String
    let phase: MotionLearningController.Phase
    let history: [MotionLearnStep]
    let generations: Int
    let stepSeconds: [Double]
    let hasMirror: Bool
    var mirror: MotionLearningMonitor.MirrorOutcome = .none
    let baselineConfirm: MotionLearnConfirm?
    let validation: MotionLearningController.Validation?

    private var verdict: MotionLearnPaired.Verdict? { validation?.paired.verdict }
    private var isError: Bool {
        if case .failed = phase { return true }
        return false
    }

    var body: some View {
        let score = MotionLearningMonitor.score(phase: phase, baselineConfirm: baselineConfirm,
                                                history: history, validation: validation)
        let tint = verdict.map(MotionLearningHUD.tint) ?? MotionLearningHUD.cyan
        VStack(alignment: .leading, spacing: DFSpace.sm3) {
            topRow(tint: tint)
            HStack(alignment: .center, spacing: DFSpace.md) {
                MotionLearningScoreRing(score: score, tint: tint)
                    .frame(width: 112, height: 112)
                scoreColumn(score, tint: tint)
            }
            if phase == .learning || !history.isEmpty {
                generationBar
            }
            if phase != .idle {
                MotionLearningStageBar(stages: MotionLearningMonitor.stages(
                    phase: phase, hasMirror: hasMirror, hasValidation: verdict != nil, mirror: mirror))
            }
            Text(detail)
                .font(.system(size: DFFontSize.s12))
                .foregroundStyle(isError ? MotionLearningHUD.red : MotionLearningHUD.text.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(DFSpace.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(colors: [MotionLearningHUD.top, MotionLearningHUD.bottom],
                           startPoint: .top, endPoint: .bottom),
            in: RoundedRectangle(cornerRadius: DFRadius.md))
        .overlay(RoundedRectangle(cornerRadius: DFRadius.md).stroke(tint.opacity(0.45), lineWidth: 1))
        .overlay(MotionLearningHUDCorners().stroke(tint, lineWidth: 2).padding(5))
        .shadow(color: tint.opacity(0.22), radius: 10, y: 2)
        // 판이 늘 어두우므로 안의 시스템 요소도 어두운 모드로 그린다.
        .environment(\.colorScheme, .dark)
    }

    private func topRow(tint: Color) -> some View {
        HStack(alignment: .center, spacing: DFSpace.sm) {
            Circle()
                .fill(phase.isBusy ? tint : MotionLearningHUD.dim)
                .frame(width: 8, height: 8)
                .shadow(color: phase.isBusy ? tint : .clear, radius: 4)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: DFFontSize.s14, weight: .heavy, design: .rounded))
                .foregroundStyle(isError ? MotionLearningHUD.red : MotionLearningHUD.text)
                .lineLimit(1)
            Spacer(minLength: DFSpace.xs)
            if let verdict {
                chip(MotionLearningMonitor.verdictBadge(verdict).title,
                     symbol: MotionLearningMonitor.verdictBadge(verdict).symbol,
                     tint: MotionLearningHUD.tint(verdict), filled: true)
                    .accessibilityLabel("전후 비교 판정: \(MotionLearningMonitor.verdictBadge(verdict).title)")
            } else if phase == .learning {
                let health = MotionLearningMonitor.health(history: history)
                chip(health.title, symbol: health.symbol, tint: healthTint(health), filled: false)
                    .help(health.detail)
            }
        }
    }

    private func healthTint(_ health: MotionLearningMonitor.Health) -> Color {
        switch health {
        case .improving: return MotionLearningHUD.green
        case .stalled: return MotionLearningHUD.amber
        case .waiting, .searching: return MotionLearningHUD.dim
        }
    }

    private func chip(_ text: String, symbol: String, tint: Color, filled: Bool) -> some View {
        HStack(spacing: DFSpace.xs) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).foregroundStyle(MotionLearningHUD.text)
        }
        .font(.system(size: DFFontSize.s11, weight: .bold))
        .padding(.horizontal, DFSpace.sm)
        .padding(.vertical, DFSpace.xs)
        .background(tint.opacity(filled ? 0.22 : 0.10), in: Capsule())
        .overlay(Capsule().stroke(tint.opacity(0.7), lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    /// 게이지 옆: 원본 → 지금, 그리고 차이.
    private func scoreColumn(_ score: MotionLearningMonitor.Score, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.xs2) {
            Text(score.caption)
                .font(.system(size: DFFontSize.s10, weight: .semibold))
                .foregroundStyle(MotionLearningHUD.dim)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline, spacing: DFSpace.sm) {
                stat("원본", score.original.map(String.init) ?? "–", color: MotionLearningHUD.dim)
                Image(systemName: "arrow.right")
                    .font(.system(size: DFFontSize.s11, weight: .bold))
                    .foregroundStyle(MotionLearningHUD.dim)
                    .accessibilityHidden(true)
                stat(score.currentLabel, score.current.map(String.init) ?? "–", color: tint)
            }
            if let delta = score.delta {
                HStack(spacing: DFSpace.xs) {
                    Image(systemName: delta > 0 ? "arrowtriangle.up.fill"
                          : (delta < 0 ? "arrowtriangle.down.fill" : "minus"))
                        .font(.system(size: DFFontSize.s10))
                    Text(delta > 0 ? "+\(delta)벌" : "\(delta)벌")
                        .font(.system(size: DFFontSize.s16, weight: .heavy, design: .rounded))
                    if score.provisional {
                        Text("잠정")
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, DFSpace.xs)
                            .padding(.vertical, 1)
                            .overlay(Capsule().stroke(MotionLearningHUD.dim, lineWidth: 1))
                            .foregroundStyle(MotionLearningHUD.dim)
                            .help("학습 중의 확인 세트 기준이에요. 최종 판정은 끝의 전후 비교가 해요.")
                    }
                }
                .foregroundStyle(deltaColor(delta))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("원본과의 차이 \(delta)벌" + (score.provisional ? ", 잠정" : ""))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 차이의 색. 판정이 나왔으면 판정을 따른다(구분 안 되는 +2 를 초록으로 칠하지 않는다).
    private func deltaColor(_ delta: Int) -> Color {
        if let verdict { return MotionLearningHUD.tint(verdict) }
        return delta > 0 ? MotionLearningHUD.green : (delta < 0 ? MotionLearningHUD.red : MotionLearningHUD.dim)
    }

    private func stat(_ label: String, _ value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(MotionLearningHUD.dim)
            Text(value)
                .font(.system(size: DFFontSize.s22, weight: .heavy, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(color)
        }
        .accessibilityElement(children: .combine)
    }

    /// 세대 칸: 한 칸이 한 세대. 새 최고는 초록, 확인에서 기각은 빨강, 그 밖의 끝난 세대는 청록, 남은 세대는 빈칸.
    private var generationBar: some View {
        let done = history.count
        let total = max(generations, done, 1)
        let remaining = phase == .learning
            ? MotionLearningMonitor.remainingSeconds(stepSeconds: stepSeconds, remaining: generations - done) : nil
        return VStack(alignment: .leading, spacing: DFSpace.xs) {
            GeometryReader { geo in
                let gap: CGFloat = total <= 60 ? 2 : 0
                let width = max((geo.size.width - gap * CGFloat(total - 1)) / CGFloat(total), 1)
                HStack(spacing: gap) {
                    ForEach(0..<total, id: \.self) { index in
                        segmentCell(MotionLearningMonitor.segment(index: index, history: history))
                            .frame(width: width)
                    }
                }
            }
            .frame(height: 10)
            .accessibilityElement()
            .accessibilityLabel("학습 진행")
            .accessibilityValue("\(done) / \(generations) 세대")
            HStack(spacing: DFSpace.sm) {
                Text("세대 \(done) / \(generations)")
                    .font(.system(size: DFFontSize.s10, weight: .semibold, design: .monospaced))
                Spacer(minLength: 0)
                segmentLegend(.improved, "새 최고")
                segmentLegend(.rejected, "기각")
                if let remaining {
                    Text(MotionLearningMonitor.durationText(remaining) + " 남음")
                        .font(.system(size: DFFontSize.s10, weight: .semibold, design: .monospaced))
                }
            }
            .lineLimit(1)
            .foregroundStyle(MotionLearningHUD.dim)
        }
    }

    /// 칸 하나. 색만으로 가르지 않는다(흑백 테마·색각): 새 최고는 꽉 찬 칸, 기각은 속 빈 테두리 칸,
    /// 그 밖의 끝난 세대는 낮은 칸이다.
    @ViewBuilder
    private func segmentCell(_ segment: MotionLearningMonitor.Segment) -> some View {
        let shape = RoundedRectangle(cornerRadius: 1.5)
        switch segment {
        case .rejected:
            shape.strokeBorder(segment.color, lineWidth: 1.5)
        case .done:
            shape.fill(segment.color).padding(.vertical, 2.5)
        case .improved, .pending:
            shape.fill(segment.color)
        }
    }

    private func segmentLegend(_ segment: MotionLearningMonitor.Segment, _ label: String) -> some View {
        HStack(spacing: 3) {
            segmentCell(segment).frame(width: 7, height: 10)
            Text(label).font(.system(size: DFFontSize.s10, weight: .semibold))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }
}

private extension MotionLearningMonitor.Segment {
    var color: Color {
        switch self {
        case .pending: return MotionLearningHUD.track
        case .done: return MotionLearningHUD.cyan.opacity(0.45)
        case .improved: return MotionLearningHUD.green
        case .rejected: return MotionLearningHUD.red
        }
    }
}

/// 큰 원형 게이지: 바깥 = 지금 서 있는 비율, 안쪽 가는 호 = 원본. 가운데에 지금 벌 수.
struct MotionLearningScoreRing: View {
    let score: MotionLearningMonitor.Score
    let tint: Color

    var body: some View {
        let total = max(score.total, 1)
        let current = CGFloat(score.current ?? 0) / CGFloat(total)
        let original = CGFloat(score.original ?? 0) / CGFloat(total)
        ZStack {
            Circle().stroke(MotionLearningHUD.track, lineWidth: 10)
            Circle()
                .trim(from: 0, to: min(max(current, 0), 1))
                .stroke(AngularGradient(colors: [tint.opacity(0.55), tint], center: .center,
                                        startAngle: .degrees(0), endAngle: .degrees(360 * Double(max(current, 0.01)))),
                        style: StrokeStyle(lineWidth: 10, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: tint.opacity(0.7), radius: 6)
                .animation(DFAnimation.smooth, value: score.current)
            if score.original != nil {
                Circle()
                    .trim(from: 0, to: min(max(original, 0), 1))
                    .stroke(MotionLearningHUD.dim, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(11)
            }
            VStack(spacing: -2) {
                Text(score.current.map(String.init) ?? "–")
                    .font(.system(size: 34, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(MotionLearningHUD.text)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                Text(score.total > 0 ? "/ \(score.total)벌" : "대기")
                    .font(.system(size: DFFontSize.s10, weight: .semibold))
                    .foregroundStyle(MotionLearningHUD.dim)
            }
            .padding(.horizontal, 22)
        }
        .padding(5)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("서서 끝난 모델 수")
        .accessibilityValue(score.current.map { "\($0) / \(score.total)" } ?? "아직 없음")
    }
}

/// 판 네 귀퉁이의 꺾쇠.
struct MotionLearningHUDCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let arm: CGFloat = 10
        var p = Path()
        for (corner, dx, dy) in [(CGPoint(x: rect.minX, y: rect.minY), 1.0, 1.0),
                                 (CGPoint(x: rect.maxX, y: rect.minY), -1.0, 1.0),
                                 (CGPoint(x: rect.minX, y: rect.maxY), 1.0, -1.0),
                                 (CGPoint(x: rect.maxX, y: rect.maxY), -1.0, -1.0)] {
            p.move(to: CGPoint(x: corner.x + arm * dx, y: corner.y))
            p.addLine(to: corner)
            p.addLine(to: CGPoint(x: corner.x, y: corner.y + arm * dy))
        }
        return p
    }
}

/// 원본 재기 → 학습 → 전후 비교 → 짝 비교. HUD 판 위에 그린다.
struct MotionLearningStageBar: View {
    let stages: [MotionLearningMonitor.Stage]

    var body: some View {
        HStack(spacing: DFSpace.xs) {
            ForEach(Array(stages.enumerated()), id: \.offset) { index, stage in
                if index > 0 {
                    Rectangle()
                        .fill(stage.state == .pending || stage.state == .skipped
                              ? MotionLearningHUD.track : MotionLearningHUD.cyan.opacity(0.6))
                        .frame(height: 1)
                        .frame(maxWidth: .infinity)
                }
                HStack(spacing: DFSpace.micro2) {
                    Image(systemName: symbol(stage.state))
                        .font(.system(size: DFFontSize.s10, weight: .bold))
                        .foregroundStyle(color(stage.state))
                    Text(stage.state == .skipped ? "\(stage.title) 안 함" : stage.title)
                        .font(.system(size: DFFontSize.s10, weight: stage.state == .active ? .bold : .regular))
                        .foregroundStyle(stage.state == .pending || stage.state == .skipped
                                         ? MotionLearningHUD.dim : MotionLearningHUD.text)
                        .lineLimit(1)
                        .fixedSize()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(stage.title): \(label(stage.state))")
            }
        }
    }

    private func symbol(_ state: MotionLearningMonitor.Stage.State) -> String {
        switch state {
        case .done: return "checkmark.circle.fill"
        case .active: return "circle.dotted.circle"
        case .pending: return "circle"
        case .failed: return "exclamationmark.circle"
        case .skipped: return "minus.circle"
        }
    }

    private func color(_ state: MotionLearningMonitor.Stage.State) -> Color {
        switch state {
        case .done: return MotionLearningHUD.green
        case .active: return MotionLearningHUD.cyan
        case .pending: return MotionLearningHUD.dim.opacity(0.6)
        case .failed: return MotionLearningHUD.red
        case .skipped: return MotionLearningHUD.dim
        }
    }

    private func label(_ state: MotionLearningMonitor.Stage.State) -> String {
        switch state {
        case .done: return "끝남"
        case .active: return "진행 중"
        case .pending: return "대기"
        case .failed: return "실패"
        case .skipped: return "하지 않음"
        }
    }
}

// MARK: - 숫자 타일

struct MotionLearningKPIRow: View {
    let history: [MotionLearnStep]
    let confirmEnabled: Bool

    var body: some View {
        let last = history.last
        let improved = history.filter(\.improved).count
        let confirm = MotionLearningMonitor.confirmCounts(history)
        Grid(horizontalSpacing: DFSpace.sm, verticalSpacing: DFSpace.sm) {
            GridRow {
                tile("이번 세대 통과율", "figure.stand", last.map { String(format: "%.0f%%", $0.passRate * 100) } ?? "–",
                     help: "이번 세대의 후보 동작들이 흔든 모델에서 서서 끝난 비율이에요. 세대마다 모델이 달라 오르내려요.")
                tile("새 최고", "trophy.fill", "\(improved)번", tint: improved > 0 ? DFColor.success : nil,
                     help: "원본보다 나은 동작으로 최고가 바뀐 횟수예요.")
            }
            GridRow {
                tile("탐색 폭", "scope", last.map { String(format: "%.2f°", $0.sigma) } ?? "–",
                     help: "지금 후보들을 뽑는 폭이에요. 줄어들수록 한 곳으로 모이는 중이에요.")
                if confirmEnabled {
                    tile("확인 채택 · 기각", "checkmark.shield.fill", "\(confirm.accepted) · \(confirm.rejected)",
                         help: "선별을 이긴 동작을 모델 100벌에서 한 번 더 겨룬 결과예요. 기각은 운 좋게 뽑힌 동작을 걸러 낸 거예요.")
                } else {
                    tile("최고 비용", "arrow.down.to.line", last.map { String(format: "%.1f", $0.bestCost) } ?? "–",
                         help: "지금까지의 최고 비용이에요(작을수록 좋아요).")
                }
            }
        }
    }

    private func tile(_ label: String, _ symbol: String, _ value: String, tint: Color? = nil,
                      help: String) -> some View {
        let tint = tint ?? DFColor.accent
        return HStack(spacing: DFSpace.sm) {
            Image(systemName: symbol)
                .font(.system(size: DFFontSize.s12, weight: .bold))
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(tint.opacity(DFOpacity.o15), in: RoundedRectangle(cornerRadius: DFRadius.xs2))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(value)
                    .font(.system(size: DFFontSize.s18, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(DFColor.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(label)
                    .font(.system(size: DFFontSize.s10))
                    .foregroundStyle(DFColor.textSecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(DFSpace.sm)
        .background(DFColor.elev2, in: RoundedRectangle(cornerRadius: DFRadius.sm))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 1).fill(tint).frame(width: 2).padding(.vertical, DFSpace.sm)
        }
        .help(help)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - 세대별 그래프 (비용 + 통과율)

/// 위: 세대별 비용(로그 눈금, 아래가 좋다). 아래: 세대별 후보 통과율 막대. 가리키면 그 세대의 값을 읽어 준다.
/// 두 그림은 축을 나누지 않는다 — 가로(세대)만 같이 쓴다.
struct MotionLearningProgressChart: View {
    let history: [MotionLearnStep]
    @State private var hovered: Int?

    private static let costHeight: CGFloat = 110
    private static let passHeight: CGFloat = 34
    private static let axisWidth: CGFloat = 34

    var body: some View {
        let best = history.map(\.bestCost)
        let center = history.map(\.centerCost)
        let baseline = history.first?.baselineCost
        let all = best + center + (baseline.map { [$0] } ?? [])
        let low = (all.min() ?? 1) * 0.9
        let high = (all.max() ?? 1) * 1.1
        VStack(alignment: .leading, spacing: DFSpace.xs) {
            Text(hovered.flatMap { history.indices.contains($0) ? MotionLearningMonitor.readout(history[$0]) : nil }
                 ?? (history.last.map(MotionLearningMonitor.readout) ?? ""))
                .font(.system(size: DFFontSize.s10, design: .monospaced))
                .foregroundStyle(DFColor.textPrimary)
                // 확인 결과가 붙은 세대는 두 줄이 된다. 가리킬 때마다 그래프가 위아래로 튀지 않게 늘 두 줄을 잡아 둔다.
                .lineLimit(2, reservesSpace: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(alignment: .top, spacing: DFSpace.xs) {
                axis(top: String(format: "%.0f", high), bottom: String(format: "%.0f", low), caption: "비용")
                    .frame(width: Self.axisWidth, height: Self.costHeight)
                GeometryReader { geo in
                    costPlot(size: geo.size, best: best, center: center, baseline: baseline, low: low, high: high)
                }
                .frame(height: Self.costHeight)
            }
            HStack(alignment: .top, spacing: DFSpace.xs) {
                axis(top: "100%", bottom: "0%", caption: "통과")
                    .frame(width: Self.axisWidth, height: Self.passHeight)
                GeometryReader { geo in
                    passPlot(size: geo.size)
                }
                .frame(height: Self.passHeight)
            }
            HStack(spacing: DFSpace.xs) {
                Spacer().frame(width: Self.axisWidth)
                Text("1")
                Spacer()
                Text("세대 \(history.count)")
            }
            .font(.system(size: DFFontSize.s10, design: .monospaced))
            .foregroundStyle(DFColor.textSecondary)
            legend
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("세대별 비용과 통과율 그래프")
        .accessibilityValue(history.last.map(MotionLearningMonitor.readout) ?? "")
    }

    private func axis(top: String, bottom: String, caption: String) -> some View {
        VStack(alignment: .trailing, spacing: DFSpace.none) {
            Text(top)
            Spacer(minLength: 0)
            Text(caption).foregroundStyle(DFColor.textSecondary.opacity(DFOpacity.o70))
            Spacer(minLength: 0)
            Text(bottom)
        }
        .font(.system(size: 9, design: .monospaced))
        .foregroundStyle(DFColor.textSecondary)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func x(_ index: Int, width: CGFloat) -> CGFloat {
        let count = history.count
        return count <= 1 ? width / 2 : width * CGFloat(index) / CGFloat(count - 1)
    }

    private func index(at location: CGFloat, width: CGFloat) -> Int? {
        let count = history.count
        guard count > 0, width > 0 else { return nil }
        guard count > 1 else { return 0 }
        return min(max(Int((location / width * CGFloat(count - 1)).rounded()), 0), count - 1)
    }

    private func costPlot(size: CGSize, best: [Double], center: [Double], baseline: Double?,
                          low: Double, high: Double) -> some View {
        let ys = MotionLearningCostChart.normalized(best, low: low, high: high)
        let cs = MotionLearningCostChart.normalized(center, low: low, high: high)
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: DFRadius.xs)
                .fill(DFColor.elev2)
            if let baseline {
                let y = size.height * CGFloat(MotionLearningCostChart.normalized([baseline], low: low, high: high)[0])
                Path { p in
                    p.move(to: CGPoint(x: 0, y: y))
                    p.addLine(to: CGPoint(x: size.width, y: y))
                }
                .stroke(DFColor.textSecondary.opacity(DFOpacity.o60), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                Text("원본")
                    .font(.system(size: 9))
                    .foregroundStyle(DFColor.textSecondary)
                    .position(x: size.width - 14, y: max(y - 7, 6))
            }
            if let hovered, history.indices.contains(hovered) {
                Path { p in
                    let hx = x(hovered, width: size.width)
                    p.move(to: CGPoint(x: hx, y: 0))
                    p.addLine(to: CGPoint(x: hx, y: size.height))
                }
                .stroke(DFColor.textSecondary.opacity(DFOpacity.o50), lineWidth: 1)
            }
            ForEach(Array(cs.enumerated()), id: \.offset) { i, y in
                Circle()
                    .fill(DFColor.textSecondary.opacity(DFOpacity.o60))
                    .frame(width: 4, height: 4)
                    .position(x: x(i, width: size.width), y: size.height * CGFloat(y))
            }
            if ys.count > 1 {
                Path { p in
                    p.move(to: CGPoint(x: x(0, width: size.width), y: size.height))
                    for (i, y) in ys.enumerated() {
                        p.addLine(to: CGPoint(x: x(i, width: size.width), y: size.height * CGFloat(y)))
                    }
                    p.addLine(to: CGPoint(x: x(ys.count - 1, width: size.width), y: size.height))
                    p.closeSubpath()
                }
                .fill(LinearGradient(colors: [DFColor.accent.opacity(DFOpacity.o25), DFColor.accent.opacity(0)],
                                     startPoint: .top, endPoint: .bottom))
            }
            Path { p in
                for (i, y) in ys.enumerated() {
                    let point = CGPoint(x: x(i, width: size.width), y: size.height * CGFloat(y))
                    if i == 0 { p.move(to: point) } else { p.addLine(to: point) }
                }
            }
            .stroke(DFColor.accent, style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
            // 새 최고(채움 원)와 확인 세트 기각(빈 마름모)을 모양으로 가른다.
            ForEach(Array(history.enumerated()), id: \.offset) { i, step in
                if step.improved {
                    Circle()
                        .fill(DFColor.accent)
                        .frame(width: 8, height: 8)
                        .overlay(Circle().stroke(DFColor.elev2, lineWidth: 2))
                        .position(x: x(i, width: size.width), y: size.height * CGFloat(ys[i]))
                } else if let confirm = step.confirm, confirm.accepted != true {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .heavy))
                        .foregroundStyle(DFColor.danger)
                        .position(x: x(i, width: size.width), y: size.height * CGFloat(cs[i]))
                }
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): hovered = index(at: point.x, width: size.width)
            case .ended: hovered = nil
            }
        }
    }

    private func passPlot(size: CGSize) -> some View {
        let count = max(history.count, 1)
        let slot = size.width / CGFloat(count)
        let barWidth = max(min(slot - 2, 10), 1)
        return ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: DFRadius.xs)
                .fill(DFColor.elev2)
            ForEach(Array(history.enumerated()), id: \.offset) { i, step in
                let height = max(size.height * CGFloat(min(max(step.passRate, 0), 1)), 1)
                RoundedRectangle(cornerRadius: 1)
                    .fill(DFColor.accent.opacity(hovered == i ? 1 : DFOpacity.o60))
                    .frame(width: barWidth, height: height)
                    .position(x: history.count <= 1 ? size.width / 2
                              : barWidth / 2 + (size.width - barWidth) * CGFloat(i) / CGFloat(history.count - 1),
                              y: size.height - height / 2)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): hovered = index(at: point.x, width: size.width)
            case .ended: hovered = nil
            }
        }
    }

    private var legend: some View {
        let hasReject = history.contains { $0.confirm != nil && $0.confirm?.accepted != true }
        return FlowRow(spacing: DFSpace.sm) {
            legendItem { Capsule().fill(DFColor.accent).frame(width: 12, height: 2) } label: { "지금까지의 최고" }
            legendItem {
                Circle().fill(DFColor.accent).frame(width: 7, height: 7)
            } label: { "새 최고" }
            legendItem {
                Circle().fill(DFColor.textSecondary.opacity(DFOpacity.o60)).frame(width: 4, height: 4)
            } label: { "그 세대의 중심" }
            if hasReject {
                legendItem {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .heavy)).foregroundStyle(DFColor.danger)
                } label: { "확인에서 기각" }
            }
        }
    }

    private func legendItem<Mark: View>(@ViewBuilder mark: () -> Mark, label: () -> String) -> some View {
        HStack(spacing: DFSpace.micro2) {
            mark().frame(width: 12, height: 10)
            Text(label())
                .font(.system(size: DFFontSize.s10))
                .foregroundStyle(DFColor.textSecondary)
                .fixedSize()
        }
    }
}

/// 좁은 폭에서 다음 줄로 넘기는 가로 배치(범례용).
struct FlowRow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var (x, y, rowHeight, maxX): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing / 2
                rowHeight = 0
            }
            x += size.width + spacing
            maxX = max(maxX, x - spacing)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(maxX, width), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var (x, y, rowHeight): (CGFloat, CGFloat, CGFloat) = (bounds.minX, bounds.minY, 0)
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing / 2
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

// MARK: - 전후 비교 그림

/// 전후 비교의 머리: 큰 숫자 "73% → 97%" 와 차이. 색과 화살표는 통과 수의 대소가 아니라 짝 판정을 따른다.
struct MotionLearningCompareHeadline: View {
    let before: MotionLearnEvaluation
    let after: MotionLearnEvaluation
    let afterTitle: String
    let verdict: MotionLearnPaired.Verdict

    static func percent(_ evaluation: MotionLearnEvaluation) -> Int {
        evaluation.total > 0 ? Int((Double(evaluation.passed) / Double(evaluation.total) * 100).rounded()) : 0
    }

    var body: some View {
        let (b, a) = (Self.percent(before), Self.percent(after))
        let badge = MotionLearningMonitor.verdictBadge(verdict)
        HStack(alignment: .lastTextBaseline, spacing: DFSpace.sm) {
            number("원본", b, color: DFColor.textSecondary)
            Image(systemName: "arrow.right")
                .font(.system(size: DFFontSize.s14, weight: .bold))
                .foregroundStyle(DFColor.textSecondary)
                .accessibilityHidden(true)
            number(afterTitle, a, color: DFColor.textPrimary)
            Spacer(minLength: DFSpace.xs)
            VStack(alignment: .trailing, spacing: DFSpace.micro2) {
                Text(a - b > 0 ? "+\(a - b)%p" : "\(a - b)%p")
                    .font(.system(size: DFFontSize.s16, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(DFColor.textPrimary)
                HStack(spacing: DFSpace.micro2) {
                    Image(systemName: badge.symbol).foregroundStyle(verdict.tint)
                    Text(badge.title).foregroundStyle(DFColor.textPrimary)
                }
                .font(.system(size: DFFontSize.s10, weight: .bold))
            }
            // 좁은 패널에서 "+14%p" 가 "+14%" / "p" 로 쪼개지지 않게 — 줄어드는 쪽은 큰 숫자다.
            .lineLimit(1)
            .fixedSize()
        }
        .padding(DFSpace.sm)
        .background(verdict.tint.opacity(DFOpacity.o10), in: RoundedRectangle(cornerRadius: DFRadius.sm))
        .overlay(RoundedRectangle(cornerRadius: DFRadius.sm).stroke(verdict.tint.opacity(DFOpacity.o45), lineWidth: 1))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("서서 끝난 비율")
        .accessibilityValue("원본 \(b)%, \(afterTitle) \(a)%, 판정 \(badge.title)")
    }

    private func number(_ label: String, _ value: Int, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label)
                .font(.system(size: DFFontSize.s10, weight: .semibold))
                .foregroundStyle(DFColor.textSecondary)
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text("\(value)")
                    .font(.system(size: DFFontSize.s28, weight: .heavy, design: .rounded))
                    .monospacedDigit()
                Text("%").font(.system(size: DFFontSize.s12, weight: .bold))
            }
            .foregroundStyle(color)
            .lineLimit(1)
            .minimumScaleFactor(0.6)
        }
    }
}

/// 원본과 결과의 통과율을 95% 구간과 함께 한 축에 그린다. 두 구간이 크게 겹치면 차이를 믿기 어렵다는 것이
/// 숫자를 읽지 않아도 보인다.
struct MotionLearningPassCompare: View {
    let before: MotionLearnEvaluation
    let after: MotionLearnEvaluation
    let afterTitle: String
    let verdict: MotionLearnPaired.Verdict

    private static let labelWidth: CGFloat = 52
    private static let valueWidth: CGFloat = 38

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.xs2) {
            line("원본", before, tint: DFColor.textSecondary)
            line(afterTitle, after, tint: verdict.tint)
            HStack(spacing: DFSpace.xs) {
                Spacer().frame(width: Self.labelWidth)
                HStack {
                    Text("0%")
                    Spacer()
                    Text("50%")
                    Spacer()
                    Text("100%")
                }
                Spacer().frame(width: Self.valueWidth)
            }
            .font(.system(size: 9, design: .monospaced))
            .foregroundStyle(DFColor.textSecondary)
            Text("점 = 서서 끝난 비율, 띠 = 95% 구간. 띠가 많이 겹치면 차이를 믿기 어려워요.")
                .font(.system(size: DFFontSize.s10))
                .foregroundStyle(DFColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func line(_ label: String, _ evaluation: MotionLearnEvaluation, tint: Color) -> some View {
        let rate = evaluation.total > 0 ? Double(evaluation.passed) / Double(evaluation.total) : 0
        return HStack(spacing: DFSpace.xs) {
            Text(label)
                .font(.system(size: DFFontSize.s11))
                .foregroundStyle(DFColor.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: Self.labelWidth, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(DFColor.elev2).frame(height: 6)
                    if let range = evaluation.passInterval {
                        Capsule()
                            .fill(tint.opacity(DFOpacity.o45))
                            .frame(width: max(geo.size.width * CGFloat(range.upperBound - range.lowerBound), 2),
                                   height: 8)
                            .offset(x: geo.size.width * CGFloat(range.lowerBound))
                    }
                    Circle()
                        .fill(tint)
                        .frame(width: 10, height: 10)
                        .overlay(Circle().stroke(DFColor.card, lineWidth: 2))
                        .offset(x: geo.size.width * CGFloat(rate) - 5)
                }
                .frame(maxHeight: .infinity)
            }
            .frame(height: 14)
            Text(String(format: "%.0f%%", rate * 100))
                .font(.system(size: DFFontSize.s11, weight: .semibold, design: .monospaced))
                .foregroundStyle(DFColor.textPrimary)
                .frame(width: Self.valueWidth, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) 통과율")
        .accessibilityValue(String(format: "%.0f%%", rate * 100)
            + (evaluation.passInterval.map { String(format: ", 95%% 구간 %.0f~%.0f%%", $0.lowerBound * 100, $0.upperBound * 100) } ?? ""))
    }
}

/// 같은 모델끼리 짝지은 결과를 한 줄 막대로: 나아짐 · 그대로 · 나빠짐.
struct MotionLearningPairedBar: View {
    let paired: MotionLearnPaired

    var body: some View {
        let same = paired.bothPassed + paired.bothFailed
        let total = max(paired.improved + same + paired.worsened, 1)
        VStack(alignment: .leading, spacing: DFSpace.xs) {
            GeometryReader { geo in
                let usable = geo.size.width - 4
                HStack(spacing: 2) {
                    segment(paired.improved, total: total, width: usable, color: DFColor.success)
                    segment(same, total: total, width: usable, color: DFColor.textSecondary.opacity(DFOpacity.o35))
                    segment(paired.worsened, total: total, width: usable, color: DFColor.danger)
                }
            }
            .frame(height: 8)
            HStack(spacing: DFSpace.sm) {
                item("arrow.up.right", "나아짐 \(paired.improved)", DFColor.success)
                item("equal", "그대로 \(same)", DFColor.textSecondary)
                item("arrow.down.right", "나빠짐 \(paired.worsened)", DFColor.danger)
                Spacer(minLength: 0)
                Text(paired.pText)
                    .font(.system(size: DFFontSize.s10, design: .monospaced))
                    .foregroundStyle(DFColor.textSecondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("같은 모델끼리 비교")
        .accessibilityValue("나아짐 \(paired.improved), 그대로 \(same), 나빠짐 \(paired.worsened), \(paired.pText)")
    }

    @ViewBuilder
    private func segment(_ count: Int, total: Int, width: CGFloat, color: Color) -> some View {
        if count > 0 {
            RoundedRectangle(cornerRadius: 2)
                .fill(color)
                .frame(width: max(width * CGFloat(count) / CGFloat(total), 2))
        }
    }

    private func item(_ symbol: String, _ text: String, _ color: Color) -> some View {
        HStack(spacing: DFSpace.micro2) {
            Image(systemName: symbol)
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: DFFontSize.s10))
                .foregroundStyle(DFColor.textPrimary)
                .fixedSize()
        }
    }
}
