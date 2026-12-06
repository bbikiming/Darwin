import ForgeCore
import SceneKit

/// 뷰포트에서 끌 수 있는 IK 핸들.
enum IKHandle: Hashable {
    /// 팔다리 끝(손끝·발목).
    case limb(Limb)
    /// 골반 — 발 고정 상태에서 몸통을 옮긴다.
    case pelvis

    var nodeName: String {
        switch self {
        case .limb(let l): return "ikHandle.\(l.rawValue)"
        case .pelvis:      return "ikHandle.pelvis"
        }
    }
}

/// IK 핸들 노드 풀 — 손끝 2 · 발목 2 · 골반 1.
///
/// 다른 오버레이와 같이 init 에서 1회 생성하고 update 에선 위치/표시만 바꾼다. 핸들은
/// 깊이 테스트를 끄고 맨 위에 그려 로봇 뒤에 있어도 집을 수 있다.
///
/// 보이는 구성:
/// - 발 고정 꺼짐: 손끝 2 + 발목 2 (몸통 고정, 팔다리가 움직인다)
/// - 발 고정 켜짐: 손끝 2 + 골반 1 (발은 제자리, 골반을 끌면 몸통이 움직인다)
final class IKHandleOverlay {

    let container = SCNNode()
    private var nodes: [IKHandle: SCNNode] = [:]
    private(set) var enabled = false
    private(set) var footLock = false
    private var active: IKHandle?

    static let allHandles: [IKHandle] =
        Limb.allCases.map { IKHandle.limb($0) } + [.pelvis]

    static let radius: CGFloat = 0.016

    init() {
        container.name = "ikHandleOverlay"
        for handle in Self.allHandles {
            let sphere = SCNSphere(radius: Self.radius)
            sphere.segmentCount = 16
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.diffuse.contents = Self.color(for: handle, active: false)
            m.readsFromDepthBuffer = false      // 로봇에 가려도 보이고 집힌다.
            m.writesToDepthBuffer = false
            sphere.firstMaterial = m
            let node = SCNNode(geometry: sphere)
            node.name = handle.nodeName
            node.renderingOrder = 1000
            node.isHidden = true
            container.addChildNode(node)
            nodes[handle] = node
        }
    }

    /// 지금 화면에 보이는(=집을 수 있는) 핸들.
    var visibleHandles: [IKHandle] {
        guard enabled else { return [] }
        return footLock
            ? [.limb(.leftArm), .limb(.rightArm), .pelvis]
            : Limb.allCases.map { .limb($0) }
    }

    func setEnabled(_ on: Bool, footLock: Bool) {
        enabled = on
        self.footLock = footLock
        let visible = Set(visibleHandles)
        for (handle, node) in nodes { node.isHidden = !visible.contains(handle) }
    }

    /// 끌고 있는 핸들 강조 (nil 이면 해제).
    func setActive(_ handle: IKHandle?) {
        guard handle != active else { return }
        if let old = active { recolor(old, active: false) }
        active = handle
        if let new = handle { recolor(new, active: true) }
    }

    /// 핸들을 현재 자세의 제어점 위치로 옮긴다 (pose 변경 경로에서 호출).
    func update(rig: RigSkeleton, pose: RobotPose, ik: LimbIK?) {
        guard enabled, let ik, let frame = rig.modelFrameNode else {
            for node in nodes.values where !node.isHidden { node.isHidden = true }
            return
        }
        let visible = Set(visibleHandles)
        for (handle, node) in nodes {
            guard visible.contains(handle) else { node.isHidden = true; continue }
            let local: SIMD3<Double>
            switch handle {
            case .limb(let limb): local = ik.effectorPosition(pose: pose, limb: limb)
            case .pelvis:         local = Self.pelvisPoint
            }
            node.position = frame.convertPosition(SCNVector3(local.x, local.y, local.z), to: nil)
            node.isHidden = false
        }
    }

    /// 골반 핸들 위치 (루트 링크 frame) — 두 고관절 사이, 몸통 아래쪽.
    static let pelvisPoint = SIMD3<Double>(0, 0, -0.075)

    func handle(for node: SCNNode) -> IKHandle? {
        nodes.first(where: { $0.value === node })?.key
    }

    func node(for handle: IKHandle) -> SCNNode? { nodes[handle] }

    private func recolor(_ handle: IKHandle, active: Bool) {
        nodes[handle]?.geometry?.firstMaterial?.diffuse.contents =
            Self.color(for: handle, active: active)
    }

    private static func color(for handle: IKHandle, active: Bool) -> NSColor {
        if active { return NSColor.systemYellow }
        switch handle {
        case .limb(let l): return (l.isLeg ? NSColor.systemTeal : NSColor.systemBlue)
            .withAlphaComponent(0.85)
        case .pelvis:      return NSColor.systemPurple.withAlphaComponent(0.85)
        }
    }
}
