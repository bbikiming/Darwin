import AppKit
import ForgeCore
import SwiftUI
import UniformTypeIdentifiers

/// 초당 여러 번 바뀌는 값 하나. 이것을 구독한 뷰만 다시 그려진다.
@MainActor
final class MotionClock: ObservableObject {
    @Published var time: Double = 0
}

/// 재생 상태와 시계.
///
/// 로봇의 자세는 SwiftUI 를 거치지 않는다: 자체 타이머가 초당 30번 `show` 로 3D 장면에 바로 넣는다.
/// SwiftUI 가 보는 것은 재생 여부와, 0.1초마다만 바뀌는 `coarse` 시계(막대·설명 글)뿐이다.
/// (2026-12-25 측정: 자세를 SwiftUI 로 넘기면 매 장 창 전체의 배치가 다시 계산됐다.)
@MainActor
final class MotionPlayback: ObservableObject {
    @Published var isPlaying = false { didSet { syncTimer() } }
    /// 이 창을 쓰고 있는가. 다른 앱으로 가면 재생이 쉰다.
    var isActive = true { didSet { syncTimer() } }
    /// 0.1초 넘게 움직였을 때만 바뀐다. 재생 막대와 뷰포트의 설명 글이 구독한다.
    let coarse = MotionClock()
    /// 지금 보여 줄 궤적(화면이 준다).
    var trajectory: (() -> MotionSimTrajectory?)?
    /// 한 장을 3D 장면에 그린다(화면이 준다).
    var show: ((MotionSimFrame) -> Void)?

    private var lastTick: Date?
    private var timer: Timer?
    private var position: Double = 0

    static let coarseStep = 0.1
    static let framesPerSecond = 30.0

    /// 재생 위치. 직접 넣으면(막대를 끌거나 처음으로 돌리면) 막대 시계도 맞추고 그 장을 바로 그린다.
    var time: Double {
        get { position }
        set {
            position = newValue
            coarse.time = newValue
            render()
        }
    }

    /// 시계를 한 장만큼 보낸다. 끝에 닿으면 처음으로 돌아가 이어 재생한다.
    func tick(now: Date, duration: Double) {
        defer { lastTick = now }
        guard isPlaying, duration > 0, let last = lastTick else { return }
        // 창이 가려졌다 돌아오면 간격이 크게 벌어진다 — 한 번에 0.1초 넘게 건너뛰지 않는다.
        let next = position + min(max(now.timeIntervalSince(last), 0), 0.1)
        if next >= duration {
            time = 0
        } else {
            position = next
            if abs(next - coarse.time) >= Self.coarseStep { coarse.time = next }
            render()
        }
    }

    func toggle() {
        lastTick = nil
        isPlaying.toggle()
    }

    func restart(playing: Bool) {
        lastTick = nil
        isPlaying = playing
        time = 0
    }

    /// 지금 위치의 장을 그린다(궤적이 바뀌었을 때도 부른다).
    func render() {
        guard let frame = trajectory?()?.frame(at: position) else { return }
        show?(frame)
    }

    var timerIsRunning: Bool { timer != nil }

    private func syncTimer() {
        let wanted = isPlaying && isActive
        if wanted, timer == nil {
            lastTick = nil
            let timer = Timer(timeInterval: 1 / Self.framesPerSecond, repeats: true) { [weak self] timer in
                MainActor.assumeIsolated {
                    guard let self else { timer.invalidate(); return }
                    self.tick(now: Date(), duration: self.trajectory?()?.duration ?? 0)
                }
            }
            timer.tolerance = 0.004
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else if !wanted, let timer {
            timer.invalidate()
            self.timer = nil
        }
    }
}

/// 모션 학습 — 공식 동작 하나를 물리 시뮬에서 다듬고, 그 움직임을 뷰포트로 본다.
///
/// 설계서 `docs/design/2026-12-24-motion-learning-pipeline.md` §6.1 "트랙 A" 의 시뮬 안쪽 절반이다.
/// 로봇에는 아무것도 보내지 않는다.
public struct MotionLearningView: View {
    @StateObject private var controller: MotionLearningController
    /// `@StateObject` 로 두면 이 화면 전체가 재생 시계를 구독해 초당 30번 통째로 다시 배치된다
    /// (2026-12-24 멈춤 보고서의 원인). 시계는 뷰포트와 재생 막대만 본다.
    @State private var playback = MotionPlayback()
    @StateObject private var camera = CameraController()

    public init() {
        _controller = StateObject(wrappedValue: MotionLearningController())
    }

    init(controller: MotionLearningController) {
        _controller = StateObject(wrappedValue: controller)
    }

    public var body: some View {
        Group {
            if controller.isAvailable {
                content
            } else {
                unavailable
            }
        }
        .background(DFColor.canvas)
        .onAppear { if controller.referenceTrajectory == nil { controller.loadReference() } }
        // 화면을 떠나면 계산을 멈추고(진행 중인 한 덩어리만 끝난다) 재생을 멈춘다 — 안 보이는 화면에서
        // 돌지 않게. 결과는 이 화면이 사라질 때 컨트롤러와 함께 풀린다.
        .onDisappear {
            controller.cancel()
            playback.restart(playing: false)
        }
        .onChange(of: controller.visibleTrajectory?.frames.count) { _, _ in
            playback.restart(playing: controller.visibleTrajectory != nil)
        }
        .onChange(of: controller.track) { _, _ in
            playback.restart(playing: controller.visibleTrajectory != nil)
        }
    }

    private var unavailable: some View {
        VStack(spacing: DFSpace.sm3) {
            Image(systemName: "cpu")
                .font(.system(size: DFFontSize.s32))
                .foregroundStyle(DFColor.textSecondary)
            Text("이 Mac 에서는 모션 학습을 쓸 수 없어요")
                .font(.system(size: DFFontSize.s16, weight: .semibold))
            Text("물리 시뮬레이션이 Apple Silicon 전용이에요.")
                .font(.system(size: DFFontSize.s12))
                .foregroundStyle(DFColor.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var content: some View {
        VStack(spacing: DFSpace.none) {
            header
            Divider()
            HStack(spacing: DFSpace.none) {
                MotionLearningSetupPanel(controller: controller)
                    .frame(width: Self.sideWidth)
                Divider()
                VStack(spacing: DFSpace.none) {
                    MotionLearningViewport(controller: controller, playback: playback, camera: camera)
                    Divider()
                    MotionLearningTransport(controller: controller, playback: playback)
                }
                .frame(minWidth: Self.viewportMinWidth)
                Divider()
                MotionLearningResultPanel(controller: controller)
                    .frame(width: Self.resultWidth)
            }
        }
    }

    static let sideWidth: CGFloat = 264
    static let resultWidth: CGFloat = 320
    static let viewportMinWidth: CGFloat = 360

    private var header: some View {
        HStack(spacing: DFSpace.sm) {
            Image(systemName: "brain.head.profile")
                .foregroundStyle(DFColor.accent)
            Text("모션 학습")
                .font(.system(size: DFFontSize.s14, weight: .semibold))
            Text("공식 동작을 시뮬레이션에서 더 잘 버티게 다듬어요")
                .font(.system(size: DFFontSize.s11))
                .foregroundStyle(DFColor.textSecondary)
                .lineLimit(1)
            Spacer(minLength: DFSpace.sm)
            Text("시뮬레이션 · 로봇 미전송")
                .font(.system(size: DFFontSize.s11, weight: .medium))
                .foregroundStyle(DFColor.textSecondary)
                .padding(.horizontal, DFSpace.sm2)
                .padding(.vertical, DFSpace.xs)
                .background(DFColor.textSecondary.opacity(DFOpacity.subtle), in: Capsule())
                .help("이 화면은 로봇으로 아무것도 보내지 않아요")
        }
        .padding(.horizontal, DFSpace.md)
        .padding(.vertical, DFSpace.sm2)
    }
}

// MARK: - 왼쪽: 동작·설정·시작

struct MotionLearningSetupPanel: View {
    @ObservedObject var controller: MotionLearningController

    private var locked: Bool { controller.phase.isBusy }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.md) {
                section("동작") {
                    VStack(spacing: DFSpace.xs) {
                        ForEach(MotionLearningTarget.all) { target in
                            targetRow(target)
                        }
                    }
                }
                section("새 동작 (마크다운 대본)") {
                    MotionScriptLoader(controller: controller)
                }
                section("학습 설정") {
                    VStack(spacing: DFSpace.sm) {
                        stepper("세대 수", value: $controller.generations, range: 5...100, step: 5,
                                help: "많을수록 오래 걸리고 더 다듬어져요")
                        stepper("세대당 후보", value: $controller.population, range: 8...32, step: 4,
                                help: "한 세대에 시험해 보는 동작 수")
                        stepper("흔든 모델", value: $controller.trainSeeds, range: 2...12, step: 1,
                                help: "바닥 마찰·관절 마찰·서보 게인·질량·영점을 바꾼 모델 수. 세대마다 새로 뽑아요")
                        stepper("보정 한계", value: maxOffsetBinding, range: 2...15, step: 1, unit: "°",
                                help: "키프레임 각도를 원본에서 이만큼까지만 바꿔요")
                    }
                    .disabled(locked || controller.script != nil)
                }
                action
                Text(controller.script == nil ? estimate : "새 동작의 학습(균형 보정)은 다음 단계에서 들어가요. 지금은 변환과 재생까지예요.")
                    .font(.system(size: DFFontSize.s11))
                    .foregroundStyle(DFColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(DFSpace.md)
        }
    }

    private var maxOffsetBinding: Binding<Int> {
        Binding(get: { Int(controller.maxOffsetDeg.rounded()) },
                set: { controller.maxOffsetDeg = Double($0) })
    }

    /// 세대 하나에 돌리는 시뮬 횟수: 후보 × (기준 모델 + 흔든 모델) + 선별 세트 13.
    private var estimate: String {
        let perGeneration = controller.population * (controller.trainSeeds + 1) + 13
        return "시뮬 약 \(perGeneration * controller.generations)회 · 로봇은 움직이지 않아요"
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.sm) {
            Text(title)
                .font(.system(size: DFFontSize.s11, weight: .semibold))
                .foregroundStyle(DFColor.textSecondary)
            content()
        }
    }

    private func targetRow(_ target: MotionLearningTarget) -> some View {
        let selected = target == controller.target && controller.script == nil
        return Button {
            controller.select(target)
        } label: {
            HStack(spacing: DFSpace.sm) {
                VStack(alignment: .leading, spacing: DFSpace.micro2) {
                    Text(target.title)
                        .font(.system(size: DFFontSize.s12, weight: selected ? .semibold : .regular))
                        .foregroundStyle(DFColor.textPrimary)
                    Text("공식 \(target.page)번 · \(target.detail)")
                        .font(.system(size: DFFontSize.s10))
                        .foregroundStyle(DFColor.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: DFSpace.none)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: DFFontSize.s11, weight: .semibold))
                        .foregroundStyle(DFColor.accent)
                }
            }
            .padding(.horizontal, DFSpace.sm)
            .padding(.vertical, DFSpace.xs2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? DFColor.accent.opacity(DFOpacity.subtle) : Color.clear,
                        in: RoundedRectangle(cornerRadius: DFRadius.sm))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(locked)
        .accessibilityLabel("\(target.title), 공식 \(target.page)번")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func stepper(_ label: String, value: Binding<Int>, range: ClosedRange<Int>, step: Int,
                         unit: String = "", help: String) -> some View {
        Stepper(value: value, in: range, step: step) {
            HStack {
                Text(label).font(.system(size: DFFontSize.s12))
                Spacer()
                Text("\(value.wrappedValue)\(unit)")
                    .font(.system(size: DFFontSize.s12, design: .monospaced))
                    .foregroundStyle(DFColor.textSecondary)
            }
        }
        .help(help)
    }

    @ViewBuilder
    private var action: some View {
        switch controller.phase {
        case .preparing, .learning, .validating, .mirrorValidating:
            VStack(alignment: .leading, spacing: DFSpace.sm) {
                ProgressView(value: controller.progress)
                Text(statusLine)
                    .font(.system(size: DFFontSize.s11))
                    .foregroundStyle(DFColor.textSecondary)
                DFButton(.secondary, action: { controller.stop() }, label: {
                    Label("여기서 멈추기", systemImage: "stop.fill").frame(maxWidth: .infinity)
                })
                .help("지금 세대까지만 하고, 그때까지의 최고 결과로 마무리해요")
            }
        case .idle, .finished, .failed:
            DFButton(.primary, action: { controller.start() }, label: {
                Label(controller.history.isEmpty ? "학습 시작" : "다시 학습", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            })
            .disabled(controller.script != nil)
        }
    }

    private var statusLine: String {
        switch controller.phase {
        case .preparing: return "원본 동작을 재는 중…"
        case .learning: return "세대 \(controller.completedGenerations) / \(controller.generations)"
        case .validating: return "새 모델 \(MotionLearningController.validationSeeds)벌로 전후 비교 중…"
        case .mirrorValidating: return "좌우 짝 동작에 옮겨 비교 중…"
        default: return ""
        }
    }
}

// MARK: - 가운데: 뷰포트

struct MotionLearningViewport: View {
    @ObservedObject var controller: MotionLearningController
    let playback: MotionPlayback
    @ObservedObject var camera: CameraController
    @Environment(\.controlActiveState) private var activeState
    @State private var live = RobotSceneLiveSource()

    var body: some View {
        let trajectory = controller.visibleTrajectory
        // 이 본문은 궤적·보기가 바뀔 때만 다시 계산된다. 재생 중의 자세는 `playback` 이 `live` 로 장면에
        // 바로 넣는다 — 여기 넘기는 자세는 지금 위치의 한 장일 뿐이다.
        let frame = trajectory?.frame(at: playback.time)
        RobotScene3D(
            pose: frame.map(RobotPose.init(simFrame:)) ?? .walkReady,
            showAxes: false,
            cameraController: camera,
            preset: .motion,
            overlays: [],
            basePose: frame.flatMap(RobotBasePose.init(frame:)),
            live: live
        )
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .background(LinearGradient(colors: [DFColor.scene3DTop, DFColor.scene3DBottom],
                                   startPoint: .top, endPoint: .bottom))
        .dfChartAccent()
        .overlay(alignment: .topLeading) {
            MotionLearningCaptionHost(
                clock: playback.coarse, trajectory: trajectory,
                label: Self.trackLabel(script: controller.script != nil,
                                       learned: controller.track == .learned && controller.learnedTrajectory != nil)
            )
            .padding(DFSpace.md)
        }
        .overlay(alignment: .topTrailing) { ViewportControls(camera: camera) }
        .onAppear {
            playback.trajectory = { [weak controller] in controller?.visibleTrajectory }
            playback.show = { [live] frame in
                live.show(pose: RobotPose(simFrame: frame), basePose: RobotBasePose(frame: frame))
            }
            playback.isActive = activeState != .inactive
        }
        // 다른 앱으로 가면 재생을 쉰다.
        .onChange(of: activeState) { _, state in playback.isActive = state != .inactive }
    }

    static func trackLabel(script: Bool, learned: Bool) -> String {
        if script { return "새 동작" }
        return learned ? "학습 결과" : "공식 원본"
    }

    /// 대본의 쪽은 100번부터 놓인다(공식 동작이 쓰지 않는 자리).
    static let scriptFirstPage = 100

    static func phaseLabel(frame: MotionSimFrame) -> String {
        if frame.page == 0 { return "자세 잡는 중" }
        if frame.page >= scriptFirstPage && frame.page < scriptFirstPage + 26 { return "대본 재생" }
        return "\(frame.page)번 재생"
    }
}

/// 뷰포트 왼쪽 위의 설명 글. 0.1초마다 시계를 보되, 글이 바뀔 때만 다시 그린다
/// (기울기는 1° 단위라 대부분 그대로다).
struct MotionLearningCaptionHost: View {
    @ObservedObject var clock: MotionClock
    let trajectory: MotionSimTrajectory?
    let label: String

    var body: some View {
        let frame = trajectory?.frame(at: clock.time)
        MotionLearningCaption(
            label: label,
            passed: trajectory?.passed,
            detail: frame.map {
                MotionLearningViewport.phaseLabel(frame: $0) + String(format: " · 기울기 %.0f°", $0.tiltDeg)
            }
        )
        .equatable()
    }
}

struct MotionLearningCaption: View, Equatable {
    let label: String
    /// nil 이면 아직 불러오는 중.
    let passed: Bool?
    let detail: String?

    var body: some View {
        if let passed, let detail {
            VStack(alignment: .leading, spacing: DFSpace.xs) {
                HStack(spacing: DFSpace.xs2) {
                    Image(systemName: passed ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(passed ? DFColor.success : DFColor.danger)
                    Text(label)
                        .font(.system(size: DFFontSize.s12, weight: .semibold))
                    Text(passed ? "서서 끝나요" : "넘어져요")
                        .font(.system(size: DFFontSize.s12))
                }
                Text(detail)
                    .font(.system(size: DFFontSize.s11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, DFSpace.sm2)
            .padding(.vertical, DFSpace.xs2)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: DFRadius.sm))
        } else {
            Text("원본 동작을 불러오는 중…")
                .font(.system(size: DFFontSize.s12))
                .foregroundStyle(.white.opacity(0.75))
        }
    }
}

// MARK: - 가운데 아래: 재생 막대

struct MotionLearningTransport: View {
    @ObservedObject var controller: MotionLearningController
    @ObservedObject var playback: MotionPlayback

    var body: some View {
        let duration = controller.visibleTrajectory?.duration ?? 0
        HStack(spacing: DFSpace.sm3) {
            Button {
                playback.toggle()
            } label: {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: DFSize.toolbarIcon, height: DFSize.toolbarIcon)
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.space, modifiers: [])
            .help(playback.isPlaying ? "멈춤 (Space)" : "재생 (Space)")
            .accessibilityLabel(playback.isPlaying ? "멈춤" : "재생")

            MotionLearningScrubber(clock: playback.coarse, playback: playback, duration: duration)

            Picker("보기", selection: $controller.track) {
                Text("원본").tag(MotionLearningController.Track.reference)
                Text("학습 결과").tag(MotionLearningController.Track.learned)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .disabled(controller.learnedTrajectory == nil)
            .help(controller.learnedTrajectory == nil
                  ? "학습이 원본보다 나은 동작을 찾으면 비교할 수 있어요"
                  : "원본과 학습 결과를 번갈아 봐요")
        }
        .disabled(controller.visibleTrajectory == nil)
        .padding(.horizontal, DFSpace.md)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: Self.barHeight, maxHeight: Self.barHeight)
    }

    static let barHeight: CGFloat = 40
}

/// 재생 위치 막대와 시각 글. 0.1초마다만 갱신된다 — 매 장 갱신하면 AppKit 슬라이더가 비싸다.
struct MotionLearningScrubber: View {
    @ObservedObject var clock: MotionClock
    let playback: MotionPlayback
    let duration: Double

    var body: some View {
        Slider(value: Binding(get: { min(clock.time, duration) },
                              set: { playback.time = $0 }),
               in: 0...max(duration, 0.001))
            .accessibilityLabel("재생 위치")

        Text(String(format: "%.1f / %.1f초", min(clock.time, duration), duration))
            .font(.system(size: DFFontSize.s11, design: .monospaced))
            .foregroundStyle(DFColor.textSecondary)
            // 폭을 고정한다 — 숫자가 바뀔 때마다 막대 전체의 배치가 다시 계산되지 않게.
            .frame(width: Self.clockWidth, alignment: .trailing)
    }

    static let clockWidth: CGFloat = 96
}

// MARK: - 오른쪽: 진행·결과

struct MotionLearningResultPanel: View {
    @ObservedObject var controller: MotionLearningController

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DFSpace.md) {
                if let error = controller.scriptError {
                    card("대본을 읽지 못했어요") {
                        Text(error)
                            .font(.system(size: DFFontSize.s12))
                            .foregroundStyle(DFColor.danger)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                if let script = controller.script {
                    scriptCards(script)
                } else {
                    statusCard
                }
                if !controller.history.isEmpty {
                    card("진행") {
                        MotionLearningKPIRow(history: controller.history,
                                             confirmEnabled: controller.baselineConfirm != nil)
                        MotionLearningProgressChart(history: controller.history)
                        Text("비용은 아래로 갈수록 좋아요(로그 눈금). 그래프에 마우스를 올리면 그 세대의 값이 보여요.")
                            .font(.system(size: DFFontSize.s10))
                            .foregroundStyle(DFColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let line = Self.confirmLine(baseline: controller.baselineConfirm,
                                                       history: controller.history) {
                            Text(line)
                                .font(.system(size: DFFontSize.s10))
                                .foregroundStyle(DFColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                if let validation = controller.validation {
                    card("전후 비교 — 학습에 쓰지 않은 모델 \(validation.before.total)벌(같은 모델끼리)") {
                        comparison(validation)
                    }
                }
                if controller.mirrorValidation != nil || controller.mirrorError != nil
                    || controller.mirrorSkippedAsWorse {
                    card(Self.mirrorTitle(page: controller.mirrorValidation?.page
                                          ?? controller.target.mirrorPage)) {
                        mirrorCard
                    }
                }
                if let task = controller.task {
                    card("과제") {
                        row("재생 순서", Self.contextLabel(task))
                        row("바꾸는 값", "스텝 \(task.steps) × 관절 \(task.joints.count) = \(task.dims)개")
                        if let largest = controller.bestOffsets.map(abs).max() {
                            row("가장 큰 보정", String(format: "%.1f°", largest))
                        }
                        if let time = controller.learnedTime {
                            row("재생 시간", Self.timeLabel(time))
                            Text(Self.timeDetail(time))
                                .font(.system(size: DFFontSize.s10))
                                .foregroundStyle(DFColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                Text(Self.caveat)
                    .font(.system(size: DFFontSize.s11))
                    .foregroundStyle(DFColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(DFSpace.md)
        }
    }

    static let caveat = """
        결과는 이 시뮬레이션 모델 안에서만 맞아요. 모델을 아직 실제 로봇으로 보정하지 않아서, \
        여기서 좋아진 동작이 실제 로봇에서도 좋아진다는 보장은 없어요. 그래서 로봇으로 보내는 기능은 넣지 않았어요.
        """

    static func contextLabel(_ task: MotionLearnTask) -> String {
        let start: String
        switch task.start {
        case "prone": start = "엎드린 자세"
        case "supine": start = "누운 자세"
        default: start = "선 자세"
        }
        return start + " → " + task.pages.map(String.init).joined(separator: " → ") + "번"
    }

    /// 지금 상태를 한두 문장으로.
    static func status(phase: MotionLearningController.Phase, history: [MotionLearnStep],
                       validation: MotionLearningController.Validation?) -> (title: String, detail: String) {
        switch phase {
        case .idle:
            return ("준비됨", "왼쪽에서 동작을 고르고 학습을 시작하세요. 지금 보이는 것은 공식 원본의 시뮬 재생이에요.")
        case .preparing:
            return ("원본을 재는 중", "여러 모델에서 원본 동작이 얼마나 버티는지 먼저 재요.")
        case .learning:
            let improved = history.filter(\.improved).count
            return ("학습 중", improved == 0
                    ? "아직 원본보다 나은 동작을 찾지 못했어요."
                    : "원본보다 나은 동작을 \(improved)번 찾았어요. 뷰포트에 최신 결과가 보여요.")
        case .validating:
            return ("전후 비교 중", "학습에 쓰지 않은 새 모델에서 원본과 결과를 나란히 재요.")
        case .mirrorValidating:
            // 자기 쪽 판정은 이미 나왔다 — 짝 동작을 재는 동안에도 보여 준다.
            return ("좌우 짝 동작 비교 중", validation.map(verdictSentence)
                    ?? "학습한 보정을 좌우 짝 동작에 옮겨 같은 방식으로 재요.")
        case .finished(let stoppedEarly):
            guard let validation else {
                return (stoppedEarly ? "멈춤" : "끝남", "원본보다 나은 동작을 찾지 못했어요. 세대 수나 보정 한계를 늘려 보세요.")
            }
            return (stoppedEarly ? "멈춤" : "끝남", verdictSentence(validation))
        case .failed(let message):
            return ("돌지 못했어요", message)
        }
    }

    /// 전후 비교를 한 문장으로. 통과 수의 대소가 아니라 같은 모델끼리 짝지은 판정으로 가른다 —
    /// 통과 수 몇 개 차이는 우연으로도 나온다. 입증 책임은 학습 결과 쪽에 둔다: 구분되지 않으면 권하지 않는다.
    static func verdictSentence(_ validation: MotionLearningController.Validation) -> String {
        let (before, after) = (validation.before.passed, validation.after.passed)
        let total = validation.after.total
        let paired = validation.paired
        let pairs = "나아진 것 \(paired.improved)벌, 나빠진 것 \(paired.worsened)벌"
        switch paired.verdict {
        case .better:
            return "새 모델 \(total)벌 중 서서 끝난 수가 \(before) → \(after) 로 늘었어요. 같은 모델끼리 보면 \(pairs)이에요."
        case .worse:
            return "새 모델에서는 오히려 \(before) → \(after) 로 줄었어요(\(pairs)). 이 결과는 쓰지 않는 편이 좋아요."
        case .unclear:
            if after > before {
                return "서서 끝난 수는 \(before) → \(after) 이지만, \(total)벌로는 우연과 구분되지 않아요(\(pairs)). 나아졌다고 보기는 일러요."
            } else if after < before {
                return "서서 끝난 수는 \(before) → \(after) 로 줄었어요. \(total)벌로는 우연과 구분되지 않지만, 나아졌다는 근거가 없으니 쓰지 않는 편이 좋아요."
            }
            return "서서 끝난 수는 \(before)/\(total) 로 같아요. 아래 지표에서 차이를 확인하세요."
        }
    }

    /// 거울 짝 카드의 제목: "좌우 짝 동작에 옮기면 — 왼발 패스(71번)".
    static func mirrorTitle(page: Int?) -> String {
        guard let page else { return "좌우 짝 동작에 옮기면" }
        let name = MotionLearningTarget.all.first { $0.page == page }?.title ?? "짝 동작"
        return "좌우 짝 동작에 옮기면 — \(name)(\(page)번)"
    }

    /// 자기 쪽 전후 비교에서 나빠진 보정이라 짝 동작에 옮기지 않았을 때의 한 줄.
    static let mirrorSkippedSentence = "이 동작에서 나빠진 보정이라 좌우 짝 동작에 옮기지 않았어요."

    /// 보정을 좌우 짝 동작에 옮긴 결과를 한 문장으로. 판정 규칙은 `verdictSentence` 와 같다.
    /// `timePct` 는 학습이 고른 재생 시간 배율(%)이다. 100 이 아니면 짝 동작의 "후"에는 배율과 옮긴 보정이
    /// 함께 들어 있다 — 차이를 옮긴 보정만의 몫으로 읽지 않게 문장이 둘을 같이 적는다.
    static func mirrorSentence(_ mirror: MotionLearnMirror, timePct: Int = 100) -> String {
        guard mirror.residual.exact else {
            return String(format: "두 동작이 거울상이 아니에요(다리 차이 최대 %.1f°). 보정을 옮기지 않았어요.",
                          mirror.residual.maxDeg)
        }
        guard let compared = mirror.comparison else {
            return "두 동작은 거울상이에요. 옮긴 보정은 아직 재지 않았어요."
        }
        let (before, after) = (compared.before.passed, compared.after.passed)
        let total = compared.after.total
        let paired = compared.paired
        let pairs = "나아진 것 \(paired.improved)벌, 나빠진 것 \(paired.worsened)벌"
        let head = timePct == 100 ? "좌우를 뒤집어 옮긴 보정으로 " : "재생 시간 배율과 옮긴 보정으로 "
        switch paired.verdict {
        case .better:
            return head + "새 모델 \(total)벌 중 서서 끝난 수가 \(before) → \(after) 로 늘었어요(\(pairs))."
        case .worse:
            return head + "서서 끝난 수가 \(before) → \(after) 로 줄었어요(\(pairs)). 이 동작에는 쓰지 않는 편이 좋아요."
        case .unclear:
            if after > before {
                return head + "서서 끝난 수는 \(before) → \(after) 이지만, \(total)벌로는 우연과 구분되지 않아요(\(pairs))."
            } else if after < before {
                return head + "서서 끝난 수는 \(before) → \(after) 로 줄었어요. 우연과 구분되지 않지만, "
                    + "나아졌다는 근거가 없으니 이 동작에는 쓰지 않는 편이 좋아요."
            }
            return head + "서서 끝난 수는 \(before)/\(total) 로 같아요."
        }
    }

    /// 확인 세트의 진행 한 줄: "확인 세트 100벌: 원본 86벌 통과 · 다시 겨룬 3번 중 1번 채택(마지막 81/100 기각)".
    /// 확인을 켜지 않은 학습(기준 점수가 없다)에서는 nil.
    static func confirmLine(baseline: MotionLearnConfirm?, history: [MotionLearnStep]) -> String? {
        guard let baseline else { return nil }
        let head = "확인 세트 \(baseline.total)벌: 원본 \(baseline.passed)벌 통과"
        let checks = history.compactMap(\.confirm)
        guard let last = checks.last else {
            return head + " · 아직 다시 겨룬 결과가 없어요"
        }
        let accepted = checks.filter { $0.accepted == true }.count
        let verdict = last.accepted == true ? "채택" : "기각"
        return head + " · 다시 겨룬 \(checks.count)번 중 \(accepted)번 채택"
            + "(마지막 \(last.passed)/\(last.total) \(verdict))"
    }

    /// 고른 재생 시간 배율: "×0.70 (원본보다 빠르게)" · "×1.50 (원본보다 느리게)" · "그대로".
    static func timeLabel(_ time: MotionLearnTime) -> String {
        guard time.pct != 100 else { return "그대로" }
        let scale = String(format: "×%d.%02d", time.pct / 100, time.pct % 100)
        return scale + (time.pct < 100 ? " (원본보다 빠르게)" : " (원본보다 느리게)")
    }

    /// 재생 시간 배율의 근거와 한계 한두 문장.
    static func timeDetail(_ time: MotionLearnTime) -> String {
        let tried = time.scan.filter { !$0.clamped && $0.pct != 100 }.count
        guard time.pct != 100 else {
            return "배율 \(tried)개를 재 봤지만 원본보다 뚜렷이 많이 서는 것이 없어 시간은 바꾸지 않았어요."
        }
        let bytes = { (values: [Int]) in values.map(String.init).joined(separator: ",") }
        var text = "스텝 시간 \(bytes(time.timesBefore)) → \(bytes(time.timesAfter))."
        if let chosen = time.scan.first(where: { $0.pct == time.pct }),
           let original = time.scan.first(where: { $0.pct == 100 }) {
            text += " 흔든 모델 \(chosen.total)벌에서 서서 끝난 수가 \(original.passed) → \(chosen.passed)."
        }
        return text + " 시뮬 안의 값이에요 — 서보가 못 따라가는 구간의 거동은 모델에 없어요."
    }

    /// 구간을 백분율로: "81~94%".
    static func percentRange(_ range: ClosedRange<Double>) -> String {
        String(format: "%.0f~%.0f%%", range.lowerBound * 100, range.upperBound * 100)
    }

    /// 짝 비교 한 줄: "같은 모델끼리: 나아짐 6 · 나빠짐 14 · 그대로 80 (p=0.12)".
    static func pairedLine(_ paired: MotionLearnPaired) -> String {
        "같은 모델끼리: 나아짐 \(paired.improved) · 나빠짐 \(paired.worsened) · "
            + "그대로 \(paired.bothPassed + paired.bothFailed) (\(paired.pText))"
    }

    private var statusCard: some View {
        let status = Self.status(phase: controller.phase, history: controller.history,
                                 validation: controller.validation)
        return MotionLearningMonitorHeader(
            title: status.title, detail: status.detail, phase: controller.phase,
            history: controller.history, generations: controller.generations,
            stepSeconds: controller.stepSeconds, hasMirror: controller.target.mirrorPage != nil,
            mirror: MotionLearningMonitor.mirrorOutcome(
                mirror: controller.mirrorValidation, skippedAsWorse: controller.mirrorSkippedAsWorse,
                error: controller.mirrorError),
            baselineConfirm: controller.baselineConfirm, validation: controller.validation)
    }

    /// 대본 재생 결과를 한두 문장으로.
    static func scriptStatus(report: MotionScriptReport, passed: Bool?) -> (title: String, detail: String) {
        let title = "새 동작: \(report.name)"
        guard let passed else { return (title, "시뮬에서 재생하는 중이에요.") }
        if !passed {
            return (title, "시뮬에서 넘어졌어요. 뷰포트에서 어디서 균형을 잃는지 보고, 그 구간을 더 천천히 하거나 각도를 줄여 보세요.")
        }
        return (title, report.warnings.isEmpty
                ? "다윈 모션으로 바꿨고, 시뮬에서 서서 끝나요."
                : "다윈 모션으로 바꿨고 시뮬에서 서서 끝나요. 다만 아래 \(report.warnings.count)건은 대본과 다르게 바뀌었거나 주의가 필요해요.")
    }

    /// 관절 ID 를 몸 부위 이름으로 묶는다(예: "오른팔, 고개").
    static func bodyParts(joints: [Int]) -> String {
        let groups: [(String, Set<Int>)] = [
            ("오른팔", [1, 3, 5]), ("왼팔", [2, 4, 6]),
            ("오른 다리", [7, 9, 11, 13, 15, 17]), ("왼 다리", [8, 10, 12, 14, 16, 18]), ("고개", [19, 20]),
        ]
        let names = groups.filter { !$0.1.isDisjoint(with: joints) }.map(\.0)
        return names.isEmpty ? "없음" : names.joined(separator: ", ")
    }

    @ViewBuilder
    private func scriptCards(_ script: MotionScriptReport) -> some View {
        let passed = controller.referenceTrajectory?.passed
        let status = Self.scriptStatus(report: script, passed: passed)
        card(status.title) {
            Text(status.detail)
                .font(.system(size: DFFontSize.s12))
                .foregroundStyle(passed == false ? DFColor.danger : DFColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        card("변환 결과") {
            row("길이", String(format: "%.1f초", script.seconds))
            row("키프레임", "\(script.keyframes)개 → 스텝 \(script.steps)개")
            row("움직이는 부위", Self.bodyParts(joints: script.joints))
            row("가장 빠른 관절", String(format: "%.0f°/초", script.peakSpeedDps))
            if let pages = controller.referenceTrajectory?.pages, let last = pages.last {
                row("최대 기울기", String(format: "%.1f°", last.maxTiltDeg))
                row("토크 한계 시간", String(format: "%.2f초", last.saturatedSeconds))
            }
        }
        if !script.warnings.isEmpty {
            card("주의 \(script.warnings.count)건") {
                ForEach(Array(script.warnings.enumerated()), id: \.offset) { _, warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.system(size: DFFontSize.s11))
                        .foregroundStyle(DFColor.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// 거울 짝 카드의 내용: 한 문장, 옮겼으면 전후 표. 짝 동작에서 재지 못했으면 그 이유.
    /// 자기 쪽에서 나빠져 옮기지 않았으면 그 한 줄.
    @ViewBuilder
    private var mirrorCard: some View {
        if let mirror = controller.mirrorValidation {
            Text(Self.mirrorSentence(mirror, timePct: controller.learnedTime?.pct ?? 100))
                .font(.system(size: DFFontSize.s12))
                .fixedSize(horizontal: false, vertical: true)
            if let compared = mirror.comparison {
                MotionLearningCompareHeadline(before: compared.before, after: compared.after,
                                              afterTitle: "옮긴 결과", verdict: compared.paired.verdict)
                MotionLearningPassCompare(before: compared.before, after: compared.after,
                                          afterTitle: "옮긴 결과", verdict: compared.paired.verdict)
                MotionLearningPairedBar(paired: compared.paired)
                Divider()
                comparisonGrid(before: compared.before, after: compared.after,
                               verdict: compared.paired.verdict, afterTitle: "옮긴 결과")
            }
        } else if let error = controller.mirrorError {
            Text("짝 동작에서는 재지 못했어요. 위의 전후 비교는 그대로예요.\n" + error)
                .font(.system(size: DFFontSize.s11))
                .foregroundStyle(DFColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        } else if controller.mirrorSkippedAsWorse {
            Text(Self.mirrorSkippedSentence)
                .font(.system(size: DFFontSize.s12))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func comparison(_ validation: MotionLearningController.Validation) -> some View {
        let (b, a) = (validation.before, validation.after)
        return VStack(alignment: .leading, spacing: DFSpace.sm) {
            MotionLearningPassCompare(before: b, after: a, afterTitle: "학습 결과",
                                      verdict: validation.paired.verdict)
            MotionLearningPairedBar(paired: validation.paired)
            Divider()
            comparisonGrid(before: b, after: a, verdict: validation.paired.verdict)
        }
    }

    private func comparisonGrid(before b: MotionLearnEvaluation, after a: MotionLearnEvaluation,
                                verdict: MotionLearnPaired.Verdict,
                                afterTitle: String = "학습 결과") -> some View {
        Grid(alignment: .leading, horizontalSpacing: DFSpace.sm3, verticalSpacing: DFSpace.xs2) {
            GridRow {
                Text("")
                Text("원본").gridColumnAlignment(.trailing)
                Text(afterTitle).gridColumnAlignment(.trailing)
            }
            .font(.system(size: DFFontSize.s10, weight: .semibold))
            .foregroundStyle(DFColor.textSecondary)
            // 화살표는 통과 수의 대소가 아니라 짝 판정을 따른다.
            compareRow("서서 끝남", "\(b.passed)/\(b.total)", "\(a.passed)/\(a.total)",
                       better: verdict == .better, worse: verdict == .worse)
            if let beforeRange = b.passInterval, let afterRange = a.passInterval {
                compareRow("95% 구간", Self.percentRange(beforeRange), Self.percentRange(afterRange),
                           better: false, worse: false)
            }
            compareRow("최대 기울기", String(format: "%.1f°", b.meanMaxTiltDeg),
                       String(format: "%.1f°", a.meanMaxTiltDeg),
                       better: a.meanMaxTiltDeg < b.meanMaxTiltDeg - 0.5,
                       worse: a.meanMaxTiltDeg > b.meanMaxTiltDeg + 0.5)
            compareRow("토크 한계 시간", String(format: "%.2f초", b.meanSaturatedSeconds),
                       String(format: "%.2f초", a.meanSaturatedSeconds),
                       better: a.meanSaturatedSeconds < b.meanSaturatedSeconds - 0.02,
                       worse: a.meanSaturatedSeconds > b.meanSaturatedSeconds + 0.02)
            compareRow("최대 토크", String(format: "%.2f N·m", b.meanMaxTorque),
                       String(format: "%.2f N·m", a.meanMaxTorque),
                       better: a.meanMaxTorque < b.meanMaxTorque - 0.05,
                       worse: a.meanMaxTorque > b.meanMaxTorque + 0.05)
        }
    }

    private func compareRow(_ label: String, _ before: String, _ after: String,
                            better: Bool, worse: Bool) -> some View {
        GridRow {
            Text(label).font(.system(size: DFFontSize.s12))
            Text(before)
                .font(.system(size: DFFontSize.s12, design: .monospaced))
                .foregroundStyle(DFColor.textSecondary)
            HStack(spacing: DFSpace.micro2) {
                Text(after).font(.system(size: DFFontSize.s12, weight: .semibold, design: .monospaced))
                // 색만으로 전하지 않는다 — 화살표를 같이 둔다.
                if better { Image(systemName: "arrow.up.right").accessibilityLabel("나아짐") }
                if worse { Image(systemName: "arrow.down.right").accessibilityLabel("나빠짐") }
            }
            .font(.system(size: DFFontSize.s10, weight: .bold))
            .foregroundStyle(better ? DFColor.success : (worse ? DFColor.danger : DFColor.textPrimary))
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.system(size: DFFontSize.s11))
                .foregroundStyle(DFColor.textSecondary)
            Spacer(minLength: DFSpace.sm)
            Text(value)
                .font(.system(size: DFFontSize.s11, design: .monospaced))
                .multilineTextAlignment(.trailing)
        }
    }

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: DFSpace.sm) {
            Text(title)
                .font(.system(size: DFFontSize.s11, weight: .semibold))
                .foregroundStyle(DFColor.textSecondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dfCard()
    }
}

/// 세대별 비용 그래프(로그 눈금). 넘어짐이 1000 대, 서서 끝나면 수십 대라 선형으로는 안 보인다.
struct MotionLearningCostChart: View {
    let baseline: Double?
    let best: [Double]
    let center: [Double]

    /// 값들을 0(위)~1(아래) 로 옮긴다. 값이 클수록(나쁠수록) 위.
    static func normalized(_ values: [Double], low: Double, high: Double) -> [Double] {
        let (lo, hi) = (log10(max(low, 1e-6)), log10(max(high, 1e-6)))
        let span = hi - lo
        return values.map { value in
            guard span > 1e-9 else { return 0.5 }
            return 1 - min(max((log10(max(value, 1e-6)) - lo) / span, 0), 1)
        }
    }

    var body: some View {
        GeometryReader { geo in
            let all = best + center + (baseline.map { [$0] } ?? [])
            let low = (all.min() ?? 1) * 0.9
            let high = (all.max() ?? 1) * 1.1
            let count = max(best.count, 1)
            let x: (Int) -> CGFloat = { i in
                count == 1 ? geo.size.width / 2 : geo.size.width * CGFloat(i) / CGFloat(count - 1)
            }
            let ys = Self.normalized(best, low: low, high: high)
            let cs = Self.normalized(center, low: low, high: high)
            ZStack {
                if let baseline {
                    let y = geo.size.height * CGFloat(Self.normalized([baseline], low: low, high: high)[0])
                    Path { p in
                        p.move(to: CGPoint(x: 0, y: y))
                        p.addLine(to: CGPoint(x: geo.size.width, y: y))
                    }
                    .stroke(DFColor.textSecondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
                ForEach(Array(cs.enumerated()), id: \.offset) { i, y in
                    Circle()
                        .fill(DFColor.textSecondary.opacity(0.6))
                        .frame(width: 4, height: 4)
                        .position(x: x(i), y: geo.size.height * CGFloat(y))
                }
                Path { p in
                    for (i, y) in ys.enumerated() {
                        let point = CGPoint(x: x(i), y: geo.size.height * CGFloat(y))
                        if i == 0 { p.move(to: point) } else { p.addLine(to: point) }
                    }
                }
                .stroke(DFColor.accent, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
            }
        }
        .accessibilityElement()
        .accessibilityLabel("세대별 비용 그래프")
        .accessibilityValue(best.last.map { String(format: "지금까지의 최고 %.1f", $0) } ?? "")
    }
}

// MARK: - 대본 불러오기

/// 마크다운 대본을 파일·클립보드에서 불러오고, 언어 모델에게 줄 양식을 복사한다.
struct MotionScriptLoader: View {
    @ObservedObject var controller: MotionLearningController
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: DFSpace.sm) {
            if let script = controller.script {
                HStack(spacing: DFSpace.sm) {
                    Image(systemName: "doc.text")
                        .foregroundStyle(DFColor.accent)
                    Text(script.name)
                        .font(.system(size: DFFontSize.s12, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: DFSpace.none)
                    Button("닫기") { controller.closeScript() }
                        .buttonStyle(.borderless)
                        .font(.system(size: DFFontSize.s11))
                        .help("대본을 닫고 고른 공식 동작으로 돌아가요")
                }
                .padding(.horizontal, DFSpace.sm)
                .padding(.vertical, DFSpace.xs2)
                .background(DFColor.accent.opacity(DFOpacity.subtle), in: RoundedRectangle(cornerRadius: DFRadius.sm))
            }
            HStack(spacing: DFSpace.sm) {
                DFButton(.secondary, size: .small, action: openFile, label: {
                    Label("파일 열기", systemImage: "folder")
                })
                .help("마크다운(.md) 또는 텍스트 파일의 대본을 불러와요")
                DFButton(.secondary, size: .small, action: paste, label: {
                    Label("붙여넣기", systemImage: "doc.on.clipboard")
                })
                .help("Claude·GPT 가 써 준 대본을 복사한 뒤 누르세요")
            }
            .disabled(controller.phase.isBusy || controller.isLoadingScript)
            Button(action: copyTemplate) {
                Label(copied ? "양식을 복사했어요" : "AI 에게 줄 양식 복사", systemImage: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: DFFontSize.s11))
            }
            .buttonStyle(.borderless)
            .help("이 양식을 영상·자세 설명과 함께 Claude 나 GPT 에 붙여 넣으면, 그대로 불러올 수 있는 대본을 써 줘요")
            if controller.isLoadingScript {
                HStack(spacing: DFSpace.xs2) {
                    ProgressView().controlSize(.small)
                    Text("대본을 모션으로 바꾸는 중…")
                        .font(.system(size: DFFontSize.s11))
                        .foregroundStyle(DFColor.textSecondary)
                }
            }
        }
    }

    private func openFile() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType(filenameExtension: "md"), .plainText].compactMap { $0 }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let text = Self.readText(at: url) else {
            controller.rejectScript("파일을 읽지 못했어요. \(MotionSim.scriptMaxBytes / 1024) KB 이하의 UTF-8 글 파일이어야 해요.")
            return
        }
        controller.loadScript(text)
    }

    /// 파일을 글로 읽는다. 상한보다 크거나 UTF-8 이 아니면 nil.
    static func readText(at url: URL) -> String? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
              size <= MotionSim.scriptMaxBytes,
              let data = try? Data(contentsOf: url) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func paste() {
        controller.loadScript(NSPasteboard.general.string(forType: .string) ?? "")
    }

    private func copyTemplate() {
        guard let template = try? MotionSim.scriptTemplate() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(template, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            copied = false
        }
    }
}
