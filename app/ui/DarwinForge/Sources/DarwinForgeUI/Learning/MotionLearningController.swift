import ForgeCore
import SwiftUI

/// 학습할 수 있는 공식 동작 하나.
public struct MotionLearningTarget: Identifiable, Equatable, Sendable {
    /// 공식 쪽 번호.
    public let page: Int
    /// 화면에 보일 이름.
    public let title: String
    /// 한 줄 설명.
    public let detail: String
    /// 이 동작에서 기본으로 바꿀 관절 묶음.
    public let group: MotionLearnGroup

    public var id: Int { page }

    /// 검증된 기준 시나리오에 든 동작 가운데 다리를 쓰는 것들. 넘어질 여지가 있어야 다듬을 것이 있다.
    public static let all: [MotionLearningTarget] = [
        .init(page: 12, title: "오른발 킥", detail: "선 자세에서 오른발로 찬다", group: .legs),
        .init(page: 13, title: "왼발 킥", detail: "선 자세에서 왼발로 찬다", group: .legs),
        .init(page: 70, title: "오른발 패스", detail: "선 자세에서 오른발로 민다", group: .legs),
        .init(page: 71, title: "왼발 패스", detail: "선 자세에서 왼발로 민다", group: .legs),
        .init(page: 15, title: "앉기", detail: "선 자세에서 앉는다", group: .legs),
        .init(page: 16, title: "앉았다 일어서기", detail: "앉은 자세에서 일어선다", group: .legs),
        .init(page: 10, title: "엎드려 있다 일어나기", detail: "엎드린 자세에서 일어선다", group: .all),
        .init(page: 11, title: "누워 있다 일어나기", detail: "누운 자세에서 일어선다", group: .all),
    ]
}

/// 학습 엔진과의 창구. 시험에서는 가짜를 넣는다. 모든 함수는 주 스레드 밖에서 불린다.
public struct MotionLearningBackend: Sendable {
    public var start: @Sendable (_ config: MotionLearnConfig, _ assets: MotionSimAssets) throws -> MotionLearnStart
    public var step: @Sendable (_ state: String, _ assets: MotionSimAssets) throws -> MotionLearnStep
    public var evaluate: @Sendable (_ config: MotionLearnConfig, _ offsets: [Double], _ seeds: Int,
                                    _ assets: MotionSimAssets) throws -> MotionLearnEvaluation
    public var trajectory: @Sendable (_ config: MotionLearnConfig, _ offsets: [Double]?,
                                      _ assets: MotionSimAssets) throws -> MotionSimTrajectory
    /// 마크다운 대본을 모션으로 바꿔 재생한다.
    public var script: @Sendable (_ markdown: String, _ assets: MotionSimAssets) throws -> MotionScriptResult

    public init(
        start: @escaping @Sendable (MotionLearnConfig, MotionSimAssets) throws -> MotionLearnStart,
        step: @escaping @Sendable (String, MotionSimAssets) throws -> MotionLearnStep,
        evaluate: @escaping @Sendable (MotionLearnConfig, [Double], Int, MotionSimAssets) throws -> MotionLearnEvaluation,
        trajectory: @escaping @Sendable (MotionLearnConfig, [Double]?, MotionSimAssets) throws -> MotionSimTrajectory,
        script: @escaping @Sendable (String, MotionSimAssets) throws -> MotionScriptResult = { _, _ in
            throw MotionSimError.failed("대본 재생이 연결되지 않았다")
        }
    ) {
        self.start = start
        self.step = step
        self.evaluate = evaluate
        self.trajectory = trajectory
        self.script = script
    }

    /// 실제 물리 엔진.
    public static let live = MotionLearningBackend(
        start: { config, assets in
            try MotionSim.learnStart(config, model: assets.model, motions: assets.motions)
        },
        step: { state, assets in
            try MotionSim.learnStep(state: state, model: assets.model, motions: assets.motions)
        },
        evaluate: { config, offsets, seeds, assets in
            try MotionSim.learnEvaluate(page: config.page, group: config.group, offsetsDeg: offsets,
                                        seeds: seeds, jointFriction: config.jointFriction,
                                        model: assets.model, motions: assets.motions)
        },
        trajectory: { config, offsets, assets in
            try MotionSim.trajectory(page: config.page, group: config.group, offsetsDeg: offsets,
                                     jointFriction: config.jointFriction,
                                     model: assets.model, motions: assets.motions)
        },
        script: { markdown, assets in
            try MotionSim.playScript(markdown, model: assets.model, motions: assets.motions)
        })
}

/// 학습 화면의 상태와 실행. 계산은 주 스레드 밖에서 돌고, 로봇에는 아무것도 보내지 않는다.
@MainActor
public final class MotionLearningController: ObservableObject {
    /// 진행 단계.
    public enum Phase: Equatable {
        /// 아직 시작하지 않았다.
        case idle
        /// 기준 동작을 재고 있다.
        case preparing
        /// 세대를 돌리고 있다.
        case learning
        /// 학습에 쓰지 않은 모델로 전후를 비교하고 있다.
        case validating
        /// 끝났다(중간에 멈춘 경우 포함).
        case finished(stoppedEarly: Bool)
        /// 돌지 못했다. 사용자에게 보여 줄 문장.
        case failed(String)

        /// 계산이 돌고 있는가.
        public var isBusy: Bool {
            switch self {
            case .preparing, .learning, .validating: return true
            case .idle, .finished, .failed: return false
            }
        }
    }

    /// 화면에 보일 재생 기록의 종류.
    public enum Track: String, CaseIterable, Identifiable, Sendable {
        /// 공식 원본 그대로.
        case reference
        /// 학습으로 다듬은 것.
        case learned
        public var id: String { rawValue }
    }

    /// 전후 비교(학습에 쓰지 않은 흔든 모델).
    public struct Validation: Equatable, Sendable {
        public let before: MotionLearnEvaluation
        public let after: MotionLearnEvaluation
    }

    // MARK: 설정 (학습 중에는 화면이 잠근다)

    /// 고른 동작.
    @Published public var target: MotionLearningTarget = MotionLearningTarget.all[0]
    /// 돌릴 세대 수.
    @Published public var generations: Int = 30
    /// 세대당 후보 수.
    @Published public var population: Int = 16
    /// 세대마다 새로 뽑는 흔든 모델 수.
    @Published public var trainSeeds: Int = 6
    /// 보정 한계(도).
    @Published public var maxOffsetDeg: Double = 8

    // MARK: 결과

    @Published public private(set) var phase: Phase = .idle
    /// 과제(맥락·변수 수). 시작하면 채워진다.
    @Published public private(set) var task: MotionLearnTask?
    /// 기준 동작의 평가(선별 세트).
    @Published public private(set) var baseline: MotionLearnEvaluation?
    /// 세대별 결과.
    @Published public private(set) var history: [MotionLearnStep] = []
    /// 전후 비교.
    @Published public private(set) var validation: Validation?
    /// 공식 원본의 재생 기록.
    @Published public private(set) var referenceTrajectory: MotionSimTrajectory?
    /// 지금까지 최고 보정의 재생 기록.
    @Published public private(set) var learnedTrajectory: MotionSimTrajectory?
    /// 지금까지의 최고 보정(도).
    @Published public private(set) var bestOffsets: [Double] = []
    /// 화면에 보일 재생 기록.
    @Published public var track: Track = .reference
    /// 불러온 마크다운 대본의 변환 요약. 있으면 뷰포트는 공식 동작 대신 이 동작을 보여 준다.
    @Published public private(set) var script: MotionScriptReport?
    /// 대본을 읽지 못한 이유(줄 번호 포함). 사용자에게 그대로 보여 준다.
    @Published public private(set) var scriptError: String?
    /// 대본을 바꾸는 중인가.
    @Published public private(set) var isLoadingScript = false

    /// 검증에 쓰는 흔든 모델 수.
    public nonisolated static let validationSeeds = 60

    private let available: Bool
    private let assets: () -> MotionSimAssets?
    private let backend: MotionLearningBackend
    private var job: Task<Void, Never>?
    /// 실행마다 바뀌는 번호 — 멈춘 뒤 늦게 도착한 결과를 버리는 데 쓴다.
    /// 새 작업이 시작되면 앞 작업의 결과는 버려진다. 그 앞 작업이 대본 변환이었다면 "변환 중" 표시도
    /// 여기서 끈다 — 안 그러면 버려진 작업이 끄지 못해 표시가 영영 남는다.
    private var runID = 0 {
        didSet { if isLoadingScript { isLoadingScript = false } }
    }
    private var stopRequested = false

    public init(available: Bool = MotionSim.isAvailable,
                assets: @escaping () -> MotionSimAssets? = MotionSimAssets.bundled,
                backend: MotionLearningBackend = .live) {
        self.available = available
        self.assets = assets
        self.backend = backend
    }

    deinit { job?.cancel() }

    /// 이 빌드에서 학습을 쓸 수 있는가(Apple Silicon 전용).
    public var isAvailable: Bool { available }

    /// 지금 보이는 재생 기록.
    public var visibleTrajectory: MotionSimTrajectory? {
        switch track {
        case .reference: return referenceTrajectory
        case .learned: return learnedTrajectory ?? referenceTrajectory
        }
    }

    /// 끝낸 세대 수.
    public var completedGenerations: Int { history.count }

    /// 진행률(0~1).
    public var progress: Double {
        guard generations > 0 else { return 0 }
        return min(1, Double(history.count) / Double(generations))
    }

    /// 지금 설정으로 만든 학습 요청.
    public var config: MotionLearnConfig {
        MotionLearnConfig(page: target.page, group: target.group, maxOffsetDeg: maxOffsetDeg,
                          sigmaDeg: min(2, maxOffsetDeg), population: population, trainSeeds: trainSeeds)
    }

    /// 고른 동작의 공식 원본을 한 번 재생해 화면에 올린다(학습 전 미리보기).
    public func loadReference() {
        guard !phase.isBusy, available, let assets = assets() else { return }
        let config = self.config
        let backend = self.backend
        runID += 1
        let id = runID
        job = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try backend.trajectory(config, nil, assets) }
            }.value
            guard let self, self.runID == id else { return }
            if case .success(let trajectory) = result {
                self.referenceTrajectory = trajectory
                self.task = trajectory.task
            }
        }
    }

    /// 동작을 바꾼다. 지난 결과를 지우고 새 동작의 원본을 올린다. 불러온 대본도 닫는다.
    public func select(_ target: MotionLearningTarget) {
        guard !phase.isBusy, target != self.target || script != nil || scriptError != nil else { return }
        self.target = target
        resetResults()
        loadReference()
    }

    /// 마크다운 대본을 모션으로 바꿔 뷰포트에 올린다. 대본이 잘못됐으면 `scriptError` 에 이유를 남기고
    /// 화면은 그대로 둔다.
    public func loadScript(_ markdown: String) {
        guard !phase.isBusy, !isLoadingScript else { return }
        guard available, let assets = assets() else {
            scriptError = MotionSimController.describe(MotionSimError.unavailable)
            return
        }
        guard markdown.utf8.count <= MotionSim.scriptMaxBytes else {
            scriptError = "대본이 너무 길어요 (상한 \(MotionSim.scriptMaxBytes / 1024) KB)."
            return
        }
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            scriptError = "대본이 비어 있어요."
            return
        }
        scriptError = nil
        runID += 1
        isLoadingScript = true
        let id = runID
        let backend = self.backend
        job = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try backend.script(markdown, assets) }
            }.value
            guard let self, self.runID == id else { return }
            self.isLoadingScript = false
            switch result {
            case .success(let played):
                self.resetResults()
                self.script = played.report
                self.referenceTrajectory = played.trajectory
            case .failure(let error):
                self.scriptError = Self.describeScript(error)
                // 원본 재생을 기다리던 중에 대본을 불렀다면 그 결과는 버려졌다 — 다시 불러 화면을 채운다.
                if self.referenceTrajectory == nil { self.loadReference() }
            }
        }
    }

    /// 대본을 엔진에 넘기기 전에 걸러졌을 때(파일을 못 읽음 등) 이유를 화면에 남긴다.
    public func rejectScript(_ reason: String) {
        guard !phase.isBusy, !isLoadingScript else { return }
        scriptError = reason
    }

    /// 불러온 대본을 닫고 고른 공식 동작으로 돌아간다.
    public func closeScript() {
        guard !phase.isBusy, script != nil || scriptError != nil else { return }
        resetResults()
        loadReference()
    }

    /// 대본의 잘못은 엔진 탓이 아니므로 "시뮬레이션을 돌리지 못했어요" 를 붙이지 않는다.
    nonisolated static func describeScript(_ error: Error) -> String {
        if case .failed(let why)? = error as? MotionSimError {
            // 엔진이 붙이는 갈래 표시("모션: ")는 사용자에게 뜻이 없다.
            return why.hasPrefix("모션: ") ? String(why.dropFirst("모션: ".count)) : why
        }
        return MotionSimController.describe(error)
    }

    /// 학습을 시작한다. 이미 돌고 있으면 무시한다.
    public func start() {
        // 불러온 대본의 학습은 아직 없다(다음 단계) — 화면도 버튼을 잠근다.
        guard !phase.isBusy, script == nil else { return }
        guard available else {
            phase = .failed(MotionSimController.describe(MotionSimError.unavailable))
            return
        }
        guard let assets = assets() else {
            phase = .failed("앱에 시뮬레이션 자료(모델·공식 동작 파일)가 들어 있지 않아요. scripts/build-mac.sh 로 다시 빌드해 주세요.")
            return
        }
        resetResults()
        phase = .preparing
        stopRequested = false
        runID += 1
        let id = runID
        let config = self.config
        let generations = self.generations
        let backend = self.backend
        job = Task { [weak self] in
            await self?.run(id: id, config: config, generations: generations, assets: assets, backend: backend)
        }
    }

    /// 다음 세대부터 멈춘다. 지금까지의 최고 결과로 전후 비교까지 하고 끝낸다.
    public func stop() {
        guard phase.isBusy else { return }
        stopRequested = true
    }

    /// 화면을 떠날 때 부른다. 돌던 계산의 결과는 버린다.
    public func cancel() {
        runID += 1
        job?.cancel()
        job = nil
        stopRequested = false
        isLoadingScript = false
        if phase.isBusy { phase = .finished(stoppedEarly: true) }
    }

    private func resetResults() {
        phase = .idle
        task = nil
        baseline = nil
        history = []
        validation = nil
        referenceTrajectory = nil
        learnedTrajectory = nil
        bestOffsets = []
        track = .reference
        script = nil
        scriptError = nil
    }

    private func isCurrent(_ id: Int) -> Bool { runID == id && !Task.isCancelled }

    private func run(id: Int, config: MotionLearnConfig, generations: Int, assets: MotionSimAssets,
                     backend: MotionLearningBackend) async {
        do {
            // 계산은 한 덩어리씩 넘긴다 — 화면을 떠나면 지금 덩어리만 끝내고 다음은 시작하지 않는다.
            let started = try await Task.detached(priority: .userInitiated) {
                try backend.start(config, assets)
            }.value
            guard isCurrent(id) else { return }
            let reference = try await Task.detached(priority: .userInitiated) {
                try backend.trajectory(config, nil, assets)
            }.value
            guard isCurrent(id) else { return }
            task = started.task
            baseline = started.baseline
            referenceTrajectory = reference
            phase = .learning

            var state = started.state
            var stoppedEarly = false
            for _ in 0..<generations {
                if stopRequested { stoppedEarly = true; break }
                let current = state
                let step = try await Task.detached(priority: .userInitiated) {
                    try backend.step(current, assets)
                }.value
                guard isCurrent(id) else { return }
                state = step.state
                history.append(step)
                if step.improved {
                    bestOffsets = step.bestOffsetsDeg
                    let offsets = step.bestOffsetsDeg
                    let learned = try await Task.detached(priority: .userInitiated) {
                        try backend.trajectory(config, offsets, assets)
                    }.value
                    guard isCurrent(id) else { return }
                    learnedTrajectory = learned
                    track = .learned
                }
            }

            // 나아진 것이 없으면 비교할 것도 없다.
            guard !bestOffsets.isEmpty else {
                phase = .finished(stoppedEarly: stoppedEarly)
                return
            }
            phase = .validating
            let offsets = bestOffsets
            let zeros = [Double](repeating: 0, count: offsets.count)
            let seeds = Self.validationSeeds
            let before = try await Task.detached(priority: .userInitiated) {
                try backend.evaluate(config, zeros, seeds, assets)
            }.value
            guard isCurrent(id) else { return }
            let after = try await Task.detached(priority: .userInitiated) {
                try backend.evaluate(config, offsets, seeds, assets)
            }.value
            guard isCurrent(id) else { return }
            validation = Validation(before: before, after: after)
            phase = .finished(stoppedEarly: stoppedEarly)
        } catch {
            guard isCurrent(id) else { return }
            phase = .failed(MotionSimController.describe(error))
        }
    }
}
