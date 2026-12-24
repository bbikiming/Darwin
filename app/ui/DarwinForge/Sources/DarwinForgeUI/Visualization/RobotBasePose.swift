import ForgeCore
import SceneKit
import simd

/// 물리 시뮬이 준 몸통(뿌리 링크)의 위치와 회전.
///
/// 좌표는 물리 쪽 그대로다 — ROS REP 103: x 앞, y 왼쪽, z 위, 단위 m. 화면(SceneKit: y 위,
/// 앞이 −z)으로 옮기는 일은 `sceneTransform` 이 한다.
public struct RobotBasePose: Equatable, Sendable {
    /// 몸통 위치(m).
    public let position: SIMD3<Double>
    /// 회전 행렬, 행 우선 9개.
    public let rotation: [Double]

    /// 회전이 9개가 아니거나 유한하지 않은 값이 있으면 nil.
    public init?(position: SIMD3<Double>, rotation: [Double]) {
        guard rotation.count == 9, rotation.allSatisfy(\.isFinite),
              position.x.isFinite, position.y.isFinite, position.z.isFinite else { return nil }
        self.position = position
        self.rotation = rotation
    }

    /// 시뮬 재생의 한 장에서.
    public init?(frame: MotionSimFrame) {
        self.init(position: frame.position, rotation: frame.rotation)
    }

    /// 물리 좌표의 벡터를 화면 좌표로: (x, y, z) → (−y, z, −x).
    static func toScene(_ v: SIMD3<Double>) -> SIMD3<Float> {
        SIMD3(Float(-v.y), Float(v.z), Float(-v.x))
    }

    /// 리그 뿌리 노드에 줄 변환. 리그의 자식들은 물리 좌표로 놓여 있으므로, 회전은
    /// (축 바꿈) × (몸통 회전)이고 위치는 축만 바꾼다.
    var sceneTransform: simd_float4x4 {
        let r = rotation
        // 회전 행렬의 열 = 몸통 축이 세계에서 가리키는 방향.
        let columns = (0..<3).map { j in Self.toScene(SIMD3(r[j], r[3 + j], r[6 + j])) }
        let p = Self.toScene(position)
        return simd_float4x4(columns: (
            SIMD4(columns[0], 0), SIMD4(columns[1], 0), SIMD4(columns[2], 0), SIMD4(p, 1)))
    }
}

extension RobotPose {
    /// 시뮬 재생의 한 장(관절 20개의 원시값)에서 자세를 만든다.
    public init(simFrame frame: MotionSimFrame) {
        var positions: [JointID: Int] = [:]
        for joint in JointID.allCases {
            let index = Int(joint.rawValue) - 1
            guard frame.joints.indices.contains(index) else { continue }
            positions[joint] = min(max(Int(frame.joints[index].rounded()), 0), 4095)
        }
        self.init(positions: positions)
    }
}
