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

/// 재생 시간을 어떻게 다룰지.
public enum MotionLearnTimeMode: String, Decodable, Sendable, Equatable {
    /// 시간은 그대로 둔다(기본).
    case off
    /// 학습을 시작할 때 쪽 전체 배율 하나를 훑어 고른다.
    case page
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
    /// 확인 세트의 흔든 모델 수(500 이하, 기본 100). 0 이면 확인하지 않는다.
    /// 켜면 선별 세트를 이긴 보정을 이 세트에서 지금까지의 최고와 한 번 더 겨루게 한다 — 더 많이 서야
    /// (같으면 비용이 낮아야) 최고가 바뀐다. 탐색은 달라지지 않는다. 다섯 쪽 × 학습 씨앗 셋의 비교에서 나쁜 보정의 채택을 줄여 기본으로 켰다.
    public var confirmSeeds: Int
    /// 재생 시간 배율을 고를지(기본 `.off` — 시간은 그대로). `.page` 면 학습을 시작할 때 쪽 전체 배율을
    /// 훑어, 원본보다 유의하게 많이 서는 배율이 있을 때만 바꾸고 그 위에서 보정을 학습한다.
    /// 고른 배율은 시뮬 안의 값이고 서보가 못 따라가는 구간의 거동은 식별하지 못해 꺼 둔다.
    public var timeMode: MotionLearnTimeMode
    /// 이미 고른 재생 시간 배율(%, 100 = 원본). 학습 요청은 보지 않는다 — 학습이 고른 배율
    /// (`MotionLearnStart.time`)을 여기에 적어, 전후 비교와 재생이 학습이 본 것과 같은 동작을 굴리게 한다.
    public var timePct: Int

    /// 서보 감속기 마찰의 추정 범위. 식별하지 못한 값이고 결과를 좌우해서, 한 값에만 맞는 보정이
    /// 나오지 않게 범위 전체에서 학습·검증한다(근거: models/op2/README.md 「액추에이터 값의 범위」).
    public static let estimatedJointFriction: ClosedRange<Double> = 0.03...0.4
    /// 확인 세트의 기본 크기(명령줄 `--confirm` 의 기본과 같다).
    public static let defaultConfirmSeeds = 100

    public init(page: Int, group: MotionLearnGroup = .legs, maxOffsetDeg: Double = 8,
                sigmaDeg: Double = 2, population: Int = 16, trainSeeds: Int = 6, seed: UInt64 = 1,
                jointFriction: ClosedRange<Double>? = MotionLearnConfig.estimatedJointFriction,
                confirmSeeds: Int = MotionLearnConfig.defaultConfirmSeeds, timeMode: MotionLearnTimeMode = .off, timePct: Int = 100) {
        self.jointFriction = jointFriction
        self.confirmSeeds = confirmSeeds
        self.timeMode = timeMode
        self.timePct = timePct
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
    /// 통과율의 95% 구간(0~1). 뽑은 표본이 아닌 평가(학습 시작 때의 기준 평가)에는 없다.
    public let passInterval: ClosedRange<Double>?

    public init(cost: Double, total: Int, passed: Int, meanSaturatedSeconds: Double,
                meanMaxTiltDeg: Double, meanMaxTorque: Double, passInterval: ClosedRange<Double>? = nil) {
        self.cost = cost
        self.total = total
        self.passed = passed
        self.meanSaturatedSeconds = meanSaturatedSeconds
        self.meanMaxTiltDeg = meanMaxTiltDeg
        self.meanMaxTorque = meanMaxTorque
        self.passInterval = passInterval
    }

    enum CodingKeys: String, CodingKey {
        case cost, total, passed
        case meanSaturatedSeconds = "mean_saturated_seconds"
        case meanMaxTiltDeg = "mean_max_tilt_deg"
        case meanMaxTorque = "mean_max_torque"
        case passCI95 = "pass_ci95"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cost = try c.decode(Double.self, forKey: .cost)
        total = try c.decode(Int.self, forKey: .total)
        passed = try c.decode(Int.self, forKey: .passed)
        meanSaturatedSeconds = try c.decode(Double.self, forKey: .meanSaturatedSeconds)
        meanMaxTiltDeg = try c.decode(Double.self, forKey: .meanMaxTiltDeg)
        meanMaxTorque = try c.decode(Double.self, forKey: .meanMaxTorque)
        // [아래, 위]. 모양이 다르면 구간 없이 읽는다 — 구간은 덧붙인 정보라 나머지를 버릴 이유가 아니다.
        if let pair = try c.decodeIfPresent([Double].self, forKey: .passCI95),
           pair.count == 2, pair[0] <= pair[1] {
            passInterval = pair[0]...pair[1]
        } else {
            passInterval = nil
        }
    }
}

/// 보정 전후를 같은 흔든 모델끼리 짝지어 센 표와 그 판정. 계산은 Rust(`stats`)가 하고 여기서는 받기만 한다.
public struct MotionLearnPaired: Decodable, Equatable, Sendable {
    /// 유의 수준 5%(양쪽)에서의 판정.
    public enum Verdict: String, Decodable, Sendable {
        /// 우연으로 보기 어렵게 나아졌다.
        case better
        /// 우연으로 보기 어렵게 나빠졌다.
        case worse
        /// 이 표본으로는 구분할 수 없다("차이 없음"이 아니다).
        case unclear
    }

    /// 짝의 수.
    public let total: Int
    /// 전후 모두 서서 끝난 모델 수.
    public let bothPassed: Int
    /// 원본은 넘어지고 보정한 것은 선 모델 수.
    public let improved: Int
    /// 원본은 서고 보정한 것은 넘어진 모델 수.
    public let worsened: Int
    /// 전후 모두 넘어진 모델 수.
    public let bothFailed: Int
    /// McNemar 정확 검정의 양쪽 p 값.
    public let pValue: Double
    /// 화면에 그대로 보일 p 값 글자열(예: "p=0.12", "p<0.001").
    public let pText: String
    /// 판정.
    public let verdict: Verdict

    public init(total: Int, bothPassed: Int, improved: Int, worsened: Int, bothFailed: Int,
                pValue: Double, pText: String, verdict: Verdict) {
        self.total = total
        self.bothPassed = bothPassed
        self.improved = improved
        self.worsened = worsened
        self.bothFailed = bothFailed
        self.pValue = pValue
        self.pText = pText
        self.verdict = verdict
    }

    enum CodingKeys: String, CodingKey {
        case total, improved, worsened, verdict
        case bothPassed = "both_passed"
        case bothFailed = "both_failed"
        case pValue = "p_value"
        case pText = "p_text"
    }
}

/// 보정 없는 원본과 보정한 동작을 같은 흔든 모델들에서 굴린 비교.
public struct MotionLearnComparison: Decodable, Equatable, Sendable {
    /// 원본(보정 0, 원본 시간).
    public let before: MotionLearnEvaluation
    /// 보정한 동작(재생 시간 배율을 줬으면 배율도 넣은 것).
    public let after: MotionLearnEvaluation
    /// 같은 모델끼리 짝지은 표와 판정.
    public let paired: MotionLearnPaired

    public init(before: MotionLearnEvaluation, after: MotionLearnEvaluation, paired: MotionLearnPaired) {
        self.before = before
        self.after = after
        self.paired = paired
    }
}

/// 두 쪽이 서로의 좌우 거울상에 얼마나 가까운가. 모션 데이터만 보는 값이고, 계산은 Rust 가 한다.
public struct MotionMirrorResidual: Decodable, Equatable, Sendable {
    /// 비교한 칸 수(스텝 × 다리 관절).
    public let cells: Int
    /// 다리 차이의 최대(원시값 눈금, 4096 이 한 바퀴).
    public let maxRaw: Int
    /// 다리 차이의 RMS(도).
    public let rmsDeg: Double
    /// 팔·머리 차이의 최대(눈금). 판정에는 쓰지 않는다.
    public let otherMaxRaw: Int
    /// 스텝 수와 시간이 같은가.
    public let timingEqual: Bool
    /// 게인이 짝 관절끼리 같은가.
    public let slopesMirrored: Bool
    /// 쓰는 관절이 짝끼리 다른 칸 수.
    public let invalidMismatch: Int
    /// 앞에 재생하는 쪽들이 같고 좌우 대칭인가.
    public let contextSymmetric: Bool
    /// 보정을 옮겨도 되는 거울상인가.
    public let exact: Bool

    /// 다리 차이의 최대(도).
    public var maxDeg: Double { Double(maxRaw) * 360 / 4096 }

    public init(cells: Int, maxRaw: Int, rmsDeg: Double, otherMaxRaw: Int, timingEqual: Bool = true,
                slopesMirrored: Bool = true, invalidMismatch: Int = 0, contextSymmetric: Bool = true,
                exact: Bool) {
        self.cells = cells
        self.maxRaw = maxRaw
        self.rmsDeg = rmsDeg
        self.otherMaxRaw = otherMaxRaw
        self.timingEqual = timingEqual
        self.slopesMirrored = slopesMirrored
        self.invalidMismatch = invalidMismatch
        self.contextSymmetric = contextSymmetric
        self.exact = exact
    }

    enum CodingKeys: String, CodingKey {
        case cells, exact
        case maxRaw = "max_raw"
        case rmsDeg = "rms_deg"
        case otherMaxRaw = "other_max_raw"
        case timingEqual = "timing_equal"
        case slopesMirrored = "slopes_mirrored"
        case invalidMismatch = "invalid_mismatch"
        case contextSymmetric = "context_symmetric"
    }
}

/// 한쪽에서 학습한 보정을 좌우 짝 쪽으로 옮겨 그 쪽에서 잰 결과.
public struct MotionLearnMirror: Decodable, Equatable, Sendable {
    /// 보정을 학습한 쪽.
    public let fromPage: Int
    /// 옮겨 간 짝 쪽.
    public let page: Int
    /// 짝 쪽의 과제.
    public let task: MotionLearnTask
    /// 두 쪽이 거울상에 얼마나 가까운가.
    public let residual: MotionMirrorResidual
    /// 옮긴 보정(도). 거울상이 아니면 옮기지 않는다(nil).
    public let offsetsDeg: [Double]?
    /// 짝 쪽의 원본.
    public let before: MotionLearnEvaluation?
    /// 짝 쪽에 옮긴 보정을 넣은 동작. 거울상이 아니면 없다.
    public let after: MotionLearnEvaluation?
    /// 같은 모델끼리 짝지은 표와 판정. 거울상이 아니면 없다.
    public let paired: MotionLearnPaired?

    public init(fromPage: Int, page: Int, task: MotionLearnTask, residual: MotionMirrorResidual,
                offsetsDeg: [Double]? = nil, before: MotionLearnEvaluation? = nil,
                after: MotionLearnEvaluation? = nil, paired: MotionLearnPaired? = nil) {
        self.fromPage = fromPage
        self.page = page
        self.task = task
        self.residual = residual
        self.offsetsDeg = offsetsDeg
        self.before = before
        self.after = after
        self.paired = paired
    }

    /// 옮긴 보정을 짝 쪽에서 잰 전후 비교. 옮기지 않았으면 nil.
    public var comparison: MotionLearnComparison? {
        guard let before, let after, let paired else { return nil }
        return MotionLearnComparison(before: before, after: after, paired: paired)
    }

    enum CodingKeys: String, CodingKey {
        case page, task, residual, before, after, paired
        case fromPage = "from_page"
        case offsetsDeg = "offsets_deg"
    }
}

/// 확인 세트에서 보정 하나를 잰 결과.
public struct MotionLearnConfirm: Decodable, Equatable, Sendable {
    /// 평균 비용 + 벗어난 정도 벌점(작을수록 좋다).
    public let cost: Double
    /// 서서 끝난 수.
    public let passed: Int
    /// 돌린 모델 수.
    public let total: Int
    /// 지금까지의 최고를 이겨 채택됐는가. 학습을 시작할 때의 기준 점수에는 없다(nil).
    public let accepted: Bool?

    public init(cost: Double, passed: Int, total: Int, accepted: Bool? = nil) {
        self.cost = cost
        self.passed = passed
        self.total = total
        self.accepted = accepted
    }
}

/// 재생 시간 배율 훑기의 결과.
public struct MotionLearnTime: Decodable, Equatable, Sendable {
    /// 배율 하나를 흔든 모델들에서 굴려 원본과 같은 모델끼리 견준 줄.
    public struct ScanPoint: Decodable, Equatable, Sendable {
        /// 배율(%).
        public let pct: Int
        /// 서서 끝난 수. 잘린 배율은 0.
        public let passed: Int
        /// 돌린 모델 수. 잘린 배율은 0.
        public let total: Int
        /// 원본에서는 넘어지고 이 배율에서는 선 모델 수.
        public let improved: Int
        /// 원본에서는 서고 이 배율에서는 넘어진 모델 수.
        public let worsened: Int
        /// 원본과의 짝 비교(McNemar 정확 검정)의 p 값.
        public let pValue: Double
        /// 스텝의 `time`·`pause` 가 형식의 상한(255)을 넘어 잘려, 후보에서 뺀 배율인가.
        public let clamped: Bool

        public init(pct: Int, passed: Int, total: Int, improved: Int, worsened: Int, pValue: Double,
                    clamped: Bool) {
            self.pct = pct
            self.passed = passed
            self.total = total
            self.improved = improved
            self.worsened = worsened
            self.pValue = pValue
            self.clamped = clamped
        }

        enum CodingKeys: String, CodingKey {
            case pct, passed, total, improved, worsened, clamped
            case pValue = "p_value"
        }
    }

    /// 고른 배율(%). 100 이면 원본 시간 그대로다(나은 배율이 없었다).
    public let pct: Int
    /// 대상 쪽의 스텝별 시간 칸(원본).
    public let timesBefore: [Int]
    /// 대상 쪽의 스텝별 시간 칸(고른 배율).
    public let timesAfter: [Int]
    /// 훑기 표.
    public let scan: [ScanPoint]

    public init(pct: Int, timesBefore: [Int], timesAfter: [Int], scan: [ScanPoint]) {
        self.pct = pct
        self.timesBefore = timesBefore
        self.timesAfter = timesAfter
        self.scan = scan
    }

    enum CodingKeys: String, CodingKey {
        case pct, scan
        case timesBefore = "times_before"
        case timesAfter = "times_after"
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
    /// 기준 동작의 확인 세트 점수. 확인을 껐으면 nil.
    public let confirm: MotionLearnConfirm?
    /// 재생 시간 배율 훑기의 결과. 시간 배율을 껐으면 nil.
    public let time: MotionLearnTime?

    public init(task: MotionLearnTask, baseline: MotionLearnEvaluation, bestCost: Double, state: String,
                confirm: MotionLearnConfirm? = nil, time: MotionLearnTime? = nil) {
        self.task = task
        self.baseline = baseline
        self.bestCost = bestCost
        self.state = state
        self.confirm = confirm
        self.time = time
    }

    enum CodingKeys: String, CodingKey {
        case task, baseline, state, confirm, time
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
    /// 이 세대에서 최고가 바뀌었는가(확인을 켰으면 확인 세트까지 이겼는가).
    public let improved: Bool
    /// 지금 탐색 폭(도).
    public let sigma: Double
    /// 이 세대 후보들이 서서 끝난 비율(0~1).
    public let passRate: Double
    /// 지금까지의 최고 보정(도, 스텝 우선).
    public let bestOffsetsDeg: [Double]
    /// 다음 세대에 넘기는 상태.
    public let state: String
    /// 이 세대에 확인 세트를 돌렸으면 그 결과. 중심이 선별 세트를 못 이겼거나 확인을 껐으면 nil.
    public let confirm: MotionLearnConfirm?

    public init(generation: Int, centerCost: Double, bestCost: Double, baselineCost: Double,
                improved: Bool, sigma: Double, passRate: Double, bestOffsetsDeg: [Double], state: String,
                confirm: MotionLearnConfirm? = nil) {
        self.generation = generation
        self.centerCost = centerCost
        self.bestCost = bestCost
        self.baselineCost = baselineCost
        self.improved = improved
        self.sigma = sigma
        self.passRate = passRate
        self.bestOffsetsDeg = bestOffsetsDeg
        self.state = state
        self.confirm = confirm
    }

    enum CodingKeys: String, CodingKey {
        case generation, improved, sigma, state, confirm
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
        try call(learnStartRequest(config, model: model, motions: motions), as: MotionLearnStart.self)
    }

    /// `learnStart` 가 보내는 요청. 시간 배율을 끄면 `time` 칸을 싣지 않는다 — 요청이 예전과 같다.
    static func learnStartRequest(_ config: MotionLearnConfig, model: URL, motions: URL) -> [String: Any] {
        var request: [String: Any] = [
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
            "confirm_seeds": config.confirmSeeds,
            "options": frictionOptions(config.jointFriction),
        ]
        if config.timeMode != .off { request["time"] = ["mode": config.timeMode.rawValue] }
        return request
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
    /// `jointFriction` 은 학습 때 쓴 것과 같은 범위를 준다. `timePct` 는 학습이 고른 재생 시간 배율(%)이다.
    public static func learnEvaluate(page: Int, group: MotionLearnGroup, offsetsDeg: [Double], seeds: Int,
                                     jointFriction: ClosedRange<Double>? = MotionLearnConfig.estimatedJointFriction,
                                     timePct: Int = 100,
                                     model: URL, motions: URL) throws -> MotionLearnEvaluation {
        try call(withTime(timePct, [
            "kind": "learn_eval",
            "model": model.path,
            "motions": motions.path,
            "page": page,
            "group": group.rawValue,
            "offsets_deg": offsetsDeg,
            "seeds": seeds,
            "options": frictionOptions(jointFriction),
        ]), as: MotionLearnEvaluation.self)
    }

    /// 재생 시간 배율이 원본(100 %)이 아닐 때만 요청에 싣는다 — 안 쓰면 요청이 예전과 같다.
    static func withTime(_ timePct: Int, _ request: [String: Any]) -> [String: Any] {
        guard timePct != 100 else { return request }
        var request = request
        request["time_pct"] = timePct
        return request
    }

    /// 보정 없는 원본과 보정한 동작을 같은 흔든 모델 `seeds` 벌에서 굴려 짝지어 비교한다(500 이하).
    /// `jointFriction` 은 학습 때 쓴 것과 같은 범위를 준다.
    /// `scattered` 가 참이면 모델 씨앗을 연속 번호 대신 흩은 값으로 고른다 — 연속 번호는 흔든 값들이
    /// 격자를 이뤄 서로 독립인 표본이 아니다. 거짓이면 예전 방식(5000 부터 연속)이다.
    /// `timePct` 는 학습이 고른 재생 시간 배율(%)이다. 100 이 아니면 `after` 는 배율과 보정을 함께 넣은
    /// 동작이고 `before` 는 그대로 원본이다.
    public static func learnCompare(page: Int, group: MotionLearnGroup, offsetsDeg: [Double], seeds: Int,
                                    jointFriction: ClosedRange<Double>? = MotionLearnConfig.estimatedJointFriction,
                                    scattered: Bool, timePct: Int = 100,
                                    model: URL, motions: URL) throws -> MotionLearnComparison {
        try call(withTime(timePct, [
            "kind": "learn_compare",
            "model": model.path,
            "motions": motions.path,
            "page": page,
            "group": group.rawValue,
            "offsets_deg": offsetsDeg,
            "seeds": seeds,
            "seed_scheme": scattered ? "scattered" : "sequential",
            "options": frictionOptions(jointFriction),
        ]), as: MotionLearnComparison.self)
    }

    /// `page` 에서 학습한 보정을 좌우 짝 쪽(12↔13, 70↔71)으로 옮겨, 그 쪽에서 전후를 같은 흔든 모델
    /// `seeds` 벌로 비교한다(500 이하). 두 쪽이 거울상이 아니면 옮기지 않고 차이만 돌려준다. 다리 묶음만 받는다.
    /// `seeds` 가 0 이면 굴리지 않고 차이와 옮긴 보정만 준다. 나머지 인자는 `learnCompare` 와 같은 뜻이다.
    public static func learnMirror(page: Int, group: MotionLearnGroup, offsetsDeg: [Double], seeds: Int,
                                   jointFriction: ClosedRange<Double>? = MotionLearnConfig.estimatedJointFriction,
                                   scattered: Bool, timePct: Int = 100,
                                   model: URL, motions: URL) throws -> MotionLearnMirror {
        try call(withTime(timePct, [
            "kind": "learn_mirror",
            "model": model.path,
            "motions": motions.path,
            "page": page,
            "group": group.rawValue,
            "offsets_deg": offsetsDeg,
            "seeds": seeds,
            "seed_scheme": scattered ? "scattered" : "sequential",
            "options": frictionOptions(jointFriction),
        ]), as: MotionLearnMirror.self)
    }

    /// 쪽 하나를 그 맥락에서 재생하며 화면 재생용 기록을 받는다. `offsetsDeg` 가 nil 이면 기준 동작.
    /// 재생은 기준 모델에서 한다. 학습의 기준 모델은 마찰 범위의 아래 끝을 쓰므로, `jointFriction` 에
    /// 학습 때의 범위를 주면 화면이 학습이 점수를 매긴 것과 같은 조건이 된다.
    /// `timePct` 는 학습이 고른 재생 시간 배율(%)이다 — 100 이 아니면 그 배율로 재생한다.
    public static func trajectory(page: Int, group: MotionLearnGroup, offsetsDeg: [Double]?,
                                  jointFriction: ClosedRange<Double>? = nil, timePct: Int = 100,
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
        return try call(withTime(timePct, request), as: MotionSimTrajectory.self)
    }
}
