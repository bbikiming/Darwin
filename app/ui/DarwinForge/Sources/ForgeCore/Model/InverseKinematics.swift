import Foundation
import simd

/// 수치 역기구학 — damped least squares(DLS).
///
/// `RobotModel` 의 관절 사슬 하나를 움직여 끝 링크의 한 점을 목표 위치(선택적으로
/// 목표 방향)에 맞춘다. 해석해가 아니라 반복법이라 어떤 URDF 사슬에도 쓸 수 있고,
/// 관절 한계에 걸리거나 닿지 않는 목표에서는 **가장 가까운 자세**로 수렴한다.
public enum IKSolver {

    public struct Options: Sendable {
        public var maxIterations = 80
        /// 감쇠 계수 λ — 특이 자세(쭉 편 팔다리) 근처에서 폭주 방지.
        public var damping = 0.02
        /// 한 반복에서 관절이 움직일 수 있는 최대 각(rad).
        public var maxStep = 0.25
        /// 위치 수렴 허용 오차 (m).
        public var positionTolerance = 0.0005
        /// 방향 수렴 허용 오차 (rad).
        public var orientationTolerance = 0.01
        /// 방향 오차 가중(rad → m 환산). 클수록 방향을 더 엄격히 지킨다.
        public var orientationWeight = 0.05

        public init() {}
    }

    public struct Result: Sendable {
        /// 사슬 관절의 해 (다른 관절은 입력 그대로).
        public var angles: [String: Double]
        /// 남은 위치 오차 (m).
        public var positionError: Double
        /// 남은 방향 오차 (rad). 방향 목표가 없으면 0.
        public var orientationError: Double
        public var iterations: Int
        public var converged: Bool
    }

    /// - Parameters:
    ///   - chain: 움직일 관절 이름. 순서 무관하나 모두 `tipLink` 의 조상이어야 한다.
    ///   - toolOffset: `tipLink` frame 에서 본 제어점.
    ///   - start: 시작 자세(모든 관절). 사슬 밖 관절은 고정.
    ///   - targetPosition: 루트 링크 frame 의 목표 위치.
    ///   - targetOrientation: 루트 링크 frame 에서 `tipLink` 가 가져야 할 방향. nil 이면 위치만.
    ///   - limits: 관절별 허용 범위(rad). 없는 관절은 URDF limit.
    public static func solve(model: RobotModel,
                             chain: [String],
                             tipLink: String,
                             toolOffset: SIMD3<Double> = .zero,
                             start: [String: Double],
                             targetPosition: SIMD3<Double>,
                             targetOrientation: simd_quatd? = nil,
                             limits: [String: ClosedRange<Double>] = [:],
                             options: Options = Options()) -> Result {
        let joints = chain.compactMap { model.joint(named: $0) }
            .filter { $0.kind == .revolute || $0.kind == .continuous }
        var angles = start
        let ranges: [ClosedRange<Double>] = joints.map { j in
            if let r = limits[j.name] { return r }
            return j.lower < j.upper ? j.lower...j.upper : -Double.pi...Double.pi
        }
        // 시작값을 한계 안으로.
        for (i, j) in joints.enumerated() {
            angles[j.name] = min(max(angles[j.name] ?? 0, ranges[i].lowerBound), ranges[i].upperBound)
        }

        let rows = targetOrientation == nil ? 3 : 6
        var best = angles
        var bestCost = Double.infinity
        var bestPos = Double.infinity
        var bestOri = 0.0
        var iterations = 0
        var converged = false

        for iter in 0..<max(1, options.maxIterations) {
            iterations = iter + 1
            let transforms = model.linkTransforms(angles: angles)
            guard let tip = transforms[tipLink] else { break }
            let p4 = tip * SIMD4(toolOffset.x, toolOffset.y, toolOffset.z, 1)
            let p = SIMD3(p4.x, p4.y, p4.z)
            let dp = targetPosition - p

            var dw = SIMD3<Double>.zero
            if let target = targetOrientation {
                let current = simd_quatd(rotation(of: tip))
                var q = target * current.inverse
                if q.real < 0 { q = simd_quatd(vector: -q.vector) }   // 짧은 쪽 회전.
                let angle = 2 * atan2(simd_length(q.imag), q.real)
                dw = angle > 1e-12 ? simd_normalize(q.imag) * angle : .zero
            }
            let posErr = simd_length(dp), oriErr = simd_length(dw)
            let cost = posErr + options.orientationWeight * oriErr
            if cost < bestCost {
                bestCost = cost; best = angles; bestPos = posErr; bestOri = oriErr
            }
            if posErr <= options.positionTolerance
                && (targetOrientation == nil || oriErr <= options.orientationTolerance) {
                converged = true
                break
            }

            // 기하 자코비안: 열 i = [axis × (p − origin); w·axis].
            var jac = [[Double]](repeating: [Double](repeating: 0, count: joints.count), count: rows)
            for (i, j) in joints.enumerated() {
                guard let t = transforms[j.child] else { continue }
                let axis = simd_normalize(rotation(of: t) * j.axis)
                let origin = SIMD3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
                let lin = simd_cross(axis, p - origin)
                jac[0][i] = lin.x; jac[1][i] = lin.y; jac[2][i] = lin.z
                if rows == 6 {
                    jac[3][i] = options.orientationWeight * axis.x
                    jac[4][i] = options.orientationWeight * axis.y
                    jac[5][i] = options.orientationWeight * axis.z
                }
            }
            var err = [dp.x, dp.y, dp.z]
            if rows == 6 {
                err += [options.orientationWeight * dw.x,
                        options.orientationWeight * dw.y,
                        options.orientationWeight * dw.z]
            }

            // Δq = Jᵀ (J Jᵀ + λ² I)⁻¹ e
            var a = [[Double]](repeating: [Double](repeating: 0, count: rows), count: rows)
            for r in 0..<rows {
                for c in 0..<rows {
                    var s = 0.0
                    for k in 0..<joints.count { s += jac[r][k] * jac[c][k] }
                    a[r][c] = s
                }
                a[r][r] += options.damping * options.damping
            }
            guard let y = solveLinear(a, err) else { break }
            var dq = [Double](repeating: 0, count: joints.count)
            for k in 0..<joints.count {
                var s = 0.0
                for r in 0..<rows { s += jac[r][k] * y[r] }
                dq[k] = s
            }
            let biggest = dq.map(abs).max() ?? 0
            let scale = biggest > options.maxStep ? options.maxStep / biggest : 1
            var moved = 0.0
            for (i, j) in joints.enumerated() {
                let old = angles[j.name] ?? 0
                let new = min(max(old + dq[i] * scale, ranges[i].lowerBound), ranges[i].upperBound)
                moved = max(moved, abs(new - old))
                angles[j.name] = new
            }
            // 모든 관절이 한계에 막혀 더 못 움직이면 종료.
            if moved < 1e-9 { break }
        }

        return Result(angles: best, positionError: bestPos, orientationError: bestOri,
                      iterations: iterations, converged: converged)
    }

    /// 4x4 강체 변환의 회전 부분.
    public static func rotation(of m: simd_double4x4) -> simd_double3x3 {
        simd_double3x3(SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z),
                       SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
                       SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z))
    }

    /// 부분 피벗 가우스 소거. 특이 행렬이면 nil.
    static func solveLinear(_ matrix: [[Double]], _ rhs: [Double]) -> [Double]? {
        let n = rhs.count
        var a = matrix, b = rhs
        for col in 0..<n {
            var pivot = col
            for r in (col + 1)..<max(col + 1, n) where abs(a[r][col]) > abs(a[pivot][col]) { pivot = r }
            guard abs(a[pivot][col]) > 1e-14 else { return nil }
            if pivot != col { a.swapAt(pivot, col); b.swapAt(pivot, col) }
            for r in 0..<n where r != col {
                let f = a[r][col] / a[col][col]
                guard f != 0 else { continue }
                for c in col..<n { a[r][c] -= f * a[col][c] }
                b[r] -= f * b[col]
            }
        }
        return (0..<n).map { b[$0] / a[$0][$0] }
    }
}

// MARK: - 자세(RobotPose) 수준 IK

/// IK 로 움직일 수 있는 팔다리.
public enum Limb: String, CaseIterable, Sendable, Hashable {
    case leftArm, rightArm, leftLeg, rightLeg

    public var joints: [JointID] {
        switch self {
        case .leftArm:  return [.lShoulderPitch, .lShoulderRoll, .lElbow]
        case .rightArm: return [.rShoulderPitch, .rShoulderRoll, .rElbow]
        case .leftLeg:  return [.lHipYaw, .lHipRoll, .lHipPitch, .lKnee, .lAnklePitch, .lAnkleRoll]
        case .rightLeg: return [.rHipYaw, .rHipRoll, .rHipPitch, .rKnee, .rAnklePitch, .rAnkleRoll]
        }
    }

    /// 끝 링크 (URDF 이름).
    public var tipLink: String {
        switch self {
        case .leftArm:  return "l_el_link"
        case .rightArm: return "r_el_link"
        case .leftLeg:  return "l_ank_roll_link"
        case .rightLeg: return "r_ank_roll_link"
        }
    }

    public var isLeg: Bool { self == .leftLeg || self == .rightLeg }

    public var mirrored: Limb {
        switch self {
        case .leftArm: return .rightArm
        case .rightArm: return .leftArm
        case .leftLeg: return .rightLeg
        case .rightLeg: return .leftLeg
        }
    }
}

/// `RobotPose` 를 입출력으로 하는 팔다리 IK.
///
/// - 팔: 손끝(아래팔 끝) **위치**만 맞춘다 (3 자유도).
/// - 다리: 발목 **위치 + 발 방향 유지** (6 자유도) — 끌어도 발바닥 각도가 변하지 않는다.
///
/// 결과는 모터 raw 값으로 양자화되고 `JointID.degreeLimits` 로 제한된다.
public struct LimbIK: Sendable {

    public struct Solution: Sendable {
        public let pose: RobotPose
        /// 목표와의 거리 (m) — 양자화 후 실제 자세 기준.
        public let positionError: Double
        /// 목표에 닿았는가 (오차 ≤ `reachTolerance`).
        public let reached: Bool
    }

    public let model: RobotModel
    /// 끝 링크 frame 에서 본 제어점.
    public let toolOffsets: [Limb: SIMD3<Double>]
    /// 이 거리(m) 안이면 "닿음"으로 본다. 모터 분해능(0.088°)에 의한 오차 포함.
    public var reachTolerance = 0.003
    public var options = IKSolver.Options()

    /// - Parameter shapes: 있으면 손끝을 아래팔 형상의 먼 쪽 끝으로 잡는다. 없으면 팔꿈치 아래 12 cm.
    public init(model: RobotModel, shapes: [String: LinkShape] = [:]) {
        self.model = model
        var offsets: [Limb: SIMD3<Double>] = [:]
        for limb in Limb.allCases {
            if limb.isLeg {
                offsets[limb] = .zero          // 발목 관절 중심.
            } else if let box = shapes[limb.tipLink]?.box {
                offsets[limb] = Self.farEnd(of: box)
            } else {
                offsets[limb] = SIMD3(0, 0, -0.12)
            }
        }
        self.toolOffsets = offsets
    }

    /// 상자의 가장 긴 축을 따라, 링크 원점에서 먼 쪽 면의 중심.
    static func farEnd(of box: OrientedBox) -> SIMD3<Double> {
        let h = box.halfExtents
        let axes = [box.axes.columns.0, box.axes.columns.1, box.axes.columns.2]
        let i = h.x >= h.y && h.x >= h.z ? 0 : (h.y >= h.z ? 1 : 2)
        let a = box.center + axes[i] * h[i], b = box.center - axes[i] * h[i]
        return simd_length(a) >= simd_length(b) ? a : b
    }

    /// 제어점의 현재 위치 (루트 링크 frame).
    public func effectorPosition(pose: RobotPose, limb: Limb) -> SIMD3<Double> {
        let t = effectorTransform(pose: pose, limb: limb)
        let o = toolOffsets[limb] ?? .zero
        let p = t * SIMD4(o.x, o.y, o.z, 1)
        return SIMD3(p.x, p.y, p.z)
    }

    /// 끝 링크 frame (루트 링크 frame 기준).
    public func effectorTransform(pose: RobotPose, limb: Limb) -> simd_double4x4 {
        model.linkTransforms(angles: pose.urdfJointAngles)[limb.tipLink] ?? matrix_identity_double4x4
    }

    /// 한 팔다리를 움직여 제어점을 `target`(루트 링크 frame)으로.
    ///
    /// - Parameter orientation: 다리에서 유지할 발 방향. nil 이면 `pose` 의 현재 발 방향.
    public func solve(pose: RobotPose, limb: Limb, target: SIMD3<Double>,
                      orientation: simd_quatd? = nil) -> Solution {
        var limits: [String: ClosedRange<Double>] = [:]
        for j in limb.joints {
            let d = j.degreeLimits
            limits[j.urdfJointName] = (d.lowerBound * .pi / 180)...(d.upperBound * .pi / 180)
        }
        var keep: simd_quatd?
        if limb.isLeg {
            keep = orientation
                ?? simd_quatd(IKSolver.rotation(of: effectorTransform(pose: pose, limb: limb)))
        }
        let result = IKSolver.solve(
            model: model,
            chain: limb.joints.map(\.urdfJointName),
            tipLink: limb.tipLink,
            toolOffset: toolOffsets[limb] ?? .zero,
            start: pose.urdfJointAngles,
            targetPosition: target,
            targetOrientation: keep,
            limits: limits,
            options: options)

        var updates: [JointID: Int] = [:]
        for j in limb.joints {
            guard let a = result.angles[j.urdfJointName] else { continue }
            updates[j] = Kinematics.raw(fromRadians: a)
        }
        let solved = pose.with(updates)
        let error = simd_length(effectorPosition(pose: solved, limb: limb) - target)
        return Solution(pose: solved, positionError: error, reached: error <= reachTolerance)
    }

    /// `limb` 의 관절 값을 반대쪽 팔다리에 좌우 대칭으로 복사.
    /// 기존 "좌우 함께" 슬라이더와 같은 규칙(`mirrorSignFlip`)이라 결과가 일치한다.
    public func mirroring(_ limb: Limb, in pose: RobotPose) -> RobotPose {
        var updates: [JointID: Int] = [:]
        for j in limb.joints {
            let deg = pose.degrees(j)
            updates[j.mirrored] = Kinematics.raw(fromDegrees: j.mirrorSignFlip ? -deg : deg)
        }
        return pose.with(updates)
    }

    /// **발 고정 상태에서 몸통 이동** — 두 발은 제자리에 두고 몸통(루트 링크)을
    /// `delta`(루트 링크 frame, m)만큼 옮긴 자세.
    ///
    /// 몸통 기준으로 보면 두 발이 `-delta` 만큼 움직이는 것과 같다. 발 방향은 유지.
    /// 어느 한 발이라도 닿지 않으면 `reached == false` (자세는 가장 가까운 해).
    public func shiftBody(pose: RobotPose, by delta: SIMD3<Double>) -> Solution {
        var out = pose
        var worst = 0.0
        var reached = true
        for limb in [Limb.leftLeg, .rightLeg] {
            let t = effectorTransform(pose: pose, limb: limb)
            let target = effectorPosition(pose: pose, limb: limb) - delta
            let s = solve(pose: out, limb: limb, target: target,
                          orientation: simd_quatd(IKSolver.rotation(of: t)))
            out = s.pose
            worst = max(worst, s.positionError)
            reached = reached && s.reached
        }
        return Solution(pose: out, positionError: worst, reached: reached)
    }
}
