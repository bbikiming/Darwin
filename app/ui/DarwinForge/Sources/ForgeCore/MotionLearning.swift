import Foundation

// 궤적 최적화(설계서 §6.1 "트랙 A")와 궤적 재생 — Rust `sim::learn` / `sim::request` 의 Swift 래퍼.
//
// 공식 동작 한 쪽의 키프레임을 시뮬에서 조금씩 바꿔 가며, 넘어지지 않고 서보에 무리가 덜 가는
// 쪽으로 좁혀 간다. 로봇에는 아무것도 보내지 않는다. 세대 하나가 요청 하나라서, 부르는 쪽이
// 세대 사이에 진행을 보여 주고 멈출 수 있다. 계산이 길므로 주 스레드에서 부르지 않는다.

/// 학습에서 바꿀 관절 묶음.
public enum MotionLearnGroup: String, CaseIterable, Sendable, Equatable {
    /// 팔 6개.
    case arms
    /// 다리 12개.
    case legs
    /// 전부 20개.
    case all
}

/// 학습 설정.
public struct MotionLearnConfig: Equatable, Sendable {
    /// 다듬을 공식 쪽.
    public var page: Int
    /// 바꿀 관절 묶음.
    public var group: MotionLearnGroup
    /// 보정 한계(도).
    public var maxOffsetDeg: Double
    /// 처음 탐색 폭(도).
    public var sigmaDeg: Double
    /// 세대당 후보 수.
    public var population: Int
    /// 세대마다 새로 뽑는 흔든 모델 수.
    public var trainSeeds: Int
    /// 난수 씨앗.
    public var seed: UInt64
    /// 관절 마른 마찰(N·m)의 범위. 흔든 모델마다 이 안에서 값을 뽑는다. nil 이면 모델 값(0.03) 그대로.
    public var jointFriction: ClosedRange<Double>?

    /// 서보 감속기 마찰의 추정 범위. 식별하지 못한 값이고 결과를 좌우해서, 한 값에만 맞는 보정이
    /// 나오지 않게 범위 전체에서 학습·검증한다(근거: models/op2/README.md 「액추에이터 값의 범위」).
    public static let estimatedJointFriction: ClosedRange<Double> = 0.03...0.4

    public init(page: Int, group: MotionLearnGroup = .legs, maxOffsetDeg: Double = 8,
                sigmaDeg: Double = 2, population: Int = 16, trainSeeds: Int = 6, seed: UInt64 = 1,
                jointFriction: ClosedRange<Double>? = MotionLearnConfig.estimatedJointFriction) {
        self.jointFriction = jointFriction
        self.page = page
        self.group = group
        self.maxOffsetDeg = maxOffsetDeg
        self.sigmaDeg = sigmaDeg
        self.population = population
        self.trainSeeds = trainSeeds
        self.seed = seed
    }
}

/// 무엇을 어떤 맥락에서 다듬는가.
public struct MotionLearnTask: Decodable, Equatable, Sendable {
    /// 다듬는 쪽.
    public let page: Int
    /// 시작 자세: "stand" / "prone" / "supine".
    public let start: String
    /// 차례로 재생하는 쪽(마지막이 대상).
    public let pages: [Int]
    /// 대상 쪽의 스텝 수.
    public let steps: Int
    /// 바꾸는 관절 ID.
    public let joints: [Int]
    /// 변수 개수(스텝 × 관절).
    public let dims: Int
    /// 검증된 기준 시나리오에 든 쪽인가.
    public let inReferenceSet: Bool

    public init(page: Int, start: String, pages: [Int], steps: Int, joints: [Int], dims: Int,
                inReferenceSet: Bool) {
        self.page = page
        self.start = start
        self.pages = pages
        self.steps = steps
        self.joints = joints
        self.dims = dims
        self.inReferenceSet = inReferenceSet
    }

    enum CodingKeys: String, CodingKey {
        case page, start, pages, steps, joints, dims
        case inReferenceSet = "in_reference_set"
    }
}

/// 후보 하나를 여러 모델에서 굴린 집계.
public struct MotionLearnEvaluation: Decodable, Equatable, Sendable {
    /// 종합 비용(작을수록 좋다).
    public let cost: Double
    /// 돌린 모델 수.
    public let total: Int
    /// 서서 끝난 수.
    public let passed: Int
    /// 토크 한계에 닿아 있던 시간의 평균(초).
    public let meanSaturatedSeconds: Double
    /// 최대 기울기의 평균(도).
    public let meanMaxTiltDeg: Double
    /// 최대 토크의 평균(N·m).
    public let meanMaxTorque: Double

    public init(cost: Double, total: Int, passed: Int, meanSaturatedSeconds: Double,
                meanMaxTiltDeg: Double, meanMaxTorque: Double) {
        self.cost = cost
        self.total = total
        self.passed = passed
        self.meanSaturatedSeconds = meanSaturatedSeconds
        self.meanMaxTiltDeg = meanMaxTiltDeg
        self.meanMaxTorque = meanMaxTorque
    }

    enum CodingKeys: String, CodingKey {
        case cost, total, passed
        case meanSaturatedSeconds = "mean_saturated_seconds"
        case meanMaxTiltDeg = "mean_max_tilt_deg"
        case meanMaxTorque = "mean_max_torque"
    }
}

/// 학습을 시작한 직후의 상태.
public struct MotionLearnStart: Decodable, Equatable, Sendable {
    /// 과제.
    public let task: MotionLearnTask
    /// 보정 없는 기준 동작의 평가(선별 세트).
    public let baseline: MotionLearnEvaluation
    /// 지금까지의 최고 비용 — 시작할 때는 기준 동작의 비용.
    public let bestCost: Double
    /// 이어서 `learnStep` 에 그대로 넘기는 상태(내용을 해석하지 않는다).
    public let state: String

    public init(task: MotionLearnTask, baseline: MotionLearnEvaluation, bestCost: Double, state: String) {
        self.task = task
        self.baseline = baseline
        self.bestCost = bestCost
        self.state = state
    }

    enum CodingKeys: String, CodingKey {
        case task, baseline, state
        case bestCost = "best_cost"
    }
}

/// 한 세대의 결과.
public struct MotionLearnStep: Decodable, Equatable, Sendable {
    /// 몇 번째 세대였는가(1부터).
    public let generation: Int
    /// 이 세대 뒤 분포 중심의 비용(선별 세트 — 세대끼리 비교할 수 있다).
    public let centerCost: Double
    /// 지금까지의 최고 비용(선별 세트).
    public let bestCost: Double
    /// 기준 동작의 비용(선별 세트).
    public let baselineCost: Double
    /// 이 세대에서 최고가 바뀌었는가.
    public let improved: Bool
    /// 지금 탐색 폭(도).
    public let sigma: Double
    /// 이 세대 후보들이 서서 끝난 비율(0~1).
    public let passRate: Double
    /// 지금까지의 최고 보정(도, 스텝 우선).
    public let bestOffsetsDeg: [Double]
    /// 다음 세대에 넘기는 상태.
    public let state: String

    public init(generation: Int, centerCost: Double, bestCost: Double, baselineCost: Double,
                improved: Bool, sigma: Double, passRate: Double, bestOffsetsDeg: [Double], state: String) {
        self.generation = generation
        self.centerCost = centerCost
        self.bestCost = bestCost
        self.baselineCost = baselineCost
        self.improved = improved
        self.sigma = sigma
        self.passRate = passRate
        self.bestOffsetsDeg = bestOffsetsDeg
        self.state = state
    }

    enum CodingKeys: String, CodingKey {
        case generation, improved, sigma, state
        case centerCost = "center_cost"
        case bestCost = "best_cost"
        case baselineCost = "baseline_cost"
        case passRate = "pass_rate"
        case bestOffsetsDeg = "best_offsets_deg"
    }
}

/// 시뮬 재생의 한 순간.
public struct MotionSimFrame: Equatable, Sendable {
    /// 안정화 시작부터의 시간(초).
    public let time: Double
    /// 재생 중인 쪽(안정화 구간은 0).
    public let page: Int
    /// 관절 20개의 실제 각도(원시값 눈금, 인덱스 0 이 ID 1).
    public let joints: [Double]
    /// 몸통 위치(m). 물리 좌표: x 앞, y 왼쪽, z 위.
    public let position: SIMD3<Double>
    /// 몸통 회전 행렬(행 우선 9개, 물리 좌표).
    public let rotation: [Double]

    public init(time: Double, page: Int, joints: [Double], position: SIMD3<Double>, rotation: [Double]) {
        self.time = time
        self.page = page
        self.joints = joints
        self.position = position
        self.rotation = rotation
    }

    /// 한 장을 이루는 숫자 수: 시간 1 + 쪽 1 + 관절 20 + 위치 3 + 회전 9.
    public static let rowLength = 34

    /// Rust 가 준 숫자 34개에서 만든다. 길이가 다르거나 유한하지 않은 값이 있으면 nil.
    public init?(row: [Double]) {
        guard row.count == Self.rowLength, row.allSatisfy(\.isFinite) else { return nil }
        self.init(time: row[0], page: Int(row[1]), joints: Array(row[2..<22]),
                  position: SIMD3(row[22], row[23], row[24]), rotation: Array(row[25..<34]))
    }

    /// 몸통이 수직에서 기운 각도(도).
    public var tiltDeg: Double {
        acos(max(-1, min(1, rotation[8]))) * 180 / .pi
    }
}

/// 재생 한 번의 전체 기록.
public struct MotionSimTrajectory: Decodable, Equatable, Sendable {
    /// 끝까지 서 있었는가.
    public let passed: Bool
    /// 쪽별 지표.
    public let pages: [MotionSimPage]
    /// 과제(맥락). 대본 재생에는 없다.
    public let task: MotionLearnTask?
    /// 장 사이의 시간(초).
    public let frameSeconds: Double
    /// 장들.
    public let frames: [MotionSimFrame]

    public init(passed: Bool, pages: [MotionSimPage], task: MotionLearnTask?, frameSeconds: Double,
                frames: [MotionSimFrame]) {
        self.passed = passed
        self.pages = pages
        self.task = task
        self.frameSeconds = frameSeconds
        self.frames = frames
    }

    /// 전체 길이(초).
    public var duration: Double { Double(max(frames.count - 1, 0)) * frameSeconds }

    /// 시각 `time`(초)에 보여 줄 장. 범위를 벗어나면 처음·끝 장. 장이 없으면 nil.
    public func frame(at time: Double) -> MotionSimFrame? {
        guard !frames.isEmpty, frameSeconds > 0 else { return frames.first }
        let index = Int((time / frameSeconds).rounded(.down))
        return frames[min(max(index, 0), frames.count - 1)]
    }

    enum CodingKeys: String, CodingKey {
        case passed, pages, task, frames
        case frameSeconds = "frame_seconds"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        passed = try c.decode(Bool.self, forKey: .passed)
        pages = try c.decode([MotionSimPage].self, forKey: .pages)
        task = try c.decodeIfPresent(MotionLearnTask.self, forKey: .task)
        frameSeconds = try c.decode(Double.self, forKey: .frameSeconds)
        let rows = try c.decode([[Double]].self, forKey: .frames)
        var decoded: [MotionSimFrame] = []
        decoded.reserveCapacity(rows.count)
        for row in rows {
            guard let frame = MotionSimFrame(row: row) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .frames, in: c, debugDescription: "장 하나의 숫자가 34개가 아니거나 유한하지 않다")
            }
            decoded.append(frame)
        }
        frames = decoded
    }
}

extension MotionSim {
    /// 학습을 시작한다: 기준 동작을 평가해 출발점으로 삼는다.
    public static func learnStart(_ config: MotionLearnConfig, model: URL, motions: URL) throws -> MotionLearnStart {
        try call([
            "kind": "learn_start",
            "model": model.path,
            "motions": motions.path,
            "page": config.page,
            "group": config.group.rawValue,
            "max_offset_deg": config.maxOffsetDeg,
            "sigma_deg": config.sigmaDeg,
            "population": config.population,
            "train_seeds": config.trainSeeds,
            "seed": config.seed,
            "options": frictionOptions(config.jointFriction),
        ], as: MotionLearnStart.self)
    }

    /// 한 세대를 돌린다. `state` 는 직전 응답의 것을 그대로 넘긴다.
    public static func learnStep(state: String, model: URL, motions: URL) throws -> MotionLearnStep {
        try call([
            "kind": "learn_step",
            "model": model.path,
            "motions": motions.path,
            "state": state,
        ], as: MotionLearnStep.self)
    }

    /// 학습 요청의 options: 관절 마찰 범위만 싣는다.
    private static func frictionOptions(_ range: ClosedRange<Double>?) -> [String: Any] {
        guard let range else { return [:] }
        return ["joint_friction_range": [range.lowerBound, range.upperBound]]
    }

    /// 보정 하나를 학습에 쓰지 않은 흔든 모델 `seeds` 벌에서 굴려 본다(500 이하).
    /// `jointFriction` 은 학습 때 쓴 것과 같은 범위를 준다.
    public static func learnEvaluate(page: Int, group: MotionLearnGroup, offsetsDeg: [Double], seeds: Int,
                                     jointFriction: ClosedRange<Double>? = MotionLearnConfig.estimatedJointFriction,
                                     model: URL, motions: URL) throws -> MotionLearnEvaluation {
        try call([
            "kind": "learn_eval",
            "model": model.path,
            "motions": motions.path,
            "page": page,
            "group": group.rawValue,
            "offsets_deg": offsetsDeg,
            "seeds": seeds,
            "options": frictionOptions(jointFriction),
        ], as: MotionLearnEvaluation.self)
    }

    /// 쪽 하나를 그 맥락에서 재생하며 화면 재생용 기록을 받는다. `offsetsDeg` 가 nil 이면 기준 동작.
    /// 재생은 기준 모델에서 한다. 학습의 기준 모델은 마찰 범위의 아래 끝을 쓰므로, `jointFriction` 에
    /// 학습 때의 범위를 주면 화면이 학습이 점수를 매긴 것과 같은 조건이 된다.
    public static func trajectory(page: Int, group: MotionLearnGroup, offsetsDeg: [Double]?,
                                  jointFriction: ClosedRange<Double>? = nil,
                                  model: URL, motions: URL) throws -> MotionSimTrajectory {
        var request: [String: Any] = [
            "kind": "trajectory",
            "model": model.path,
            "motions": motions.path,
            "page": page,
            "group": group.rawValue,
            "every_ticks": 4,
        ]
        if let offsetsDeg { request["offsets_deg"] = offsetsDeg }
        if let jointFriction { request["options"] = ["joint_friction": jointFriction.lowerBound] }
        return try call(request, as: MotionSimTrajectory.self)
    }
}
