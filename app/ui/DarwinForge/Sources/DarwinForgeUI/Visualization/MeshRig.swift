import AppKit
import ForgeCore
import SceneKit

/// ROBOTIS-OP2-Common URDF에서 추출한 joint origin/axis를 따라 STL mesh로
/// 본 트리를 구성한다.
///
/// 좌표계: URDF는 X=정면, Y=좌, Z=위 (ROBOTIS world). 루트 노드에 한 번
/// `-π/2` X-rotation을 걸어 SceneKit Y-up으로 변환. 이후 모든 자식 노드는
/// URDF 좌표를 그대로 사용.
///
/// 출처:
/// - `vendor/robotis-op2-common/urdf/robotis_op2.structure.{leg,arm,head}.xacro`
/// - `vendor/robotis-op2-common/meshes/*.stl` (Apache 2.0)
final class MeshRig: RigSkeleton {

    let root: SCNNode

    /// 회전이 적용되는 joint anchor — JointID → SCNNode.
    private(set) var joints: [JointID: SCNNode] = [:]
    /// 각 link의 mesh node (highlight 대상).
    private var meshes: [JointID: SCNNode] = [:]
    private var allMeshNodes: [SCNNode] = []
    private var originalEmissions: [ObjectIdentifier: NSColor] = [:]
    /// **W3**: 발 anchor(ank_roll) — 지지 다각형·FSR 접지 worldTransform 원천.
    private var footNodes: [FootSide: SCNNode] = [:]

    // MARK: emission 채널 (W3) — highlight 와 한계 경고가 같은 채널 공유.
    /// 현재 highlight 된 선택 관절(highlight 채널).
    private var highlightedJoint: JointID?
    /// 관절별 한계 경고 상태(warn 채널) — .warn85/.warn95 만 보관.
    private var warnStates: [JointID: EmissionState] = [:]

    /// **사이클 125 (audit #19/#36, P1/P2)**: 개별 STL 로드 실패 카운트. 호출자 (Robot3DViewport)
    /// 가 본 count 를 구독 → ≥1 이면 사용자에게 "일부 mesh 실패 (plain cube fallback)" overlay.
    /// 종전 silent fallback (OSLog only) → caller flag 구독 안 하면 사용자 통지 0.
    private(set) var stlLoadFailureCount: Int = 0
    /// **사이클 125 (audit #36)**: 실패 mesh 이름 — debugging + UI 표시용.
    private(set) var stlLoadFailureNames: [String] = []

    /// URDF axis (ROBOTIS world): 회전 부호와 축 방향.
    /// 방향이 음수면 양수 명령에 음 방향 회전.
    private var jointAxes: [JointID: SCNVector3] = [:]

    // MARK: 모델 기반 구성 (URDF)
    /// 리그를 어디서 만들었는가.
    enum BuildSource: Equatable {
        /// 번들된 URDF(`BundledRobotModel`)에서 — 20 관절 전부 구동.
        case urdf
        /// URDF 로드 실패 시의 내장 값(종전 하드코딩). 발목은 고정.
        case builtIn
    }
    private(set) var buildSource: BuildSource = .builtIn
    /// URDF 루트 링크 frame 과 일치하는 노드 — 모델 좌표(무게중심 등)를 scene 으로
    /// 옮길 때 기준. 내장 경로에서도 body 노드가 같은 frame 이다.
    private(set) var modelFrame: SCNNode?
    /// 링크 이름 → mesh 노드 (자기충돌 표시용). URDF 경로에서만 채워진다.
    private var linkMeshes: [String: SCNNode] = [:]
    /// 링크 이름 → 그 링크를 움직이는 관절(emission 합성용).
    private var linkJoint: [String: JointID] = [:]
    private var jointLink: [JointID: String] = [:]
    /// 현재 자기충돌에 관여한 링크(collision 채널).
    private var collidingLinks: Set<String> = []

    // MARK: 바닥 접지 · 발 고정
    /// 내장 값의 기본 루트 높이 — 접지를 끄면 이 값으로 돌아간다.
    static let defaultRootHeight: CGFloat = 0.265
    /// 발바닥 상자(발 링크 frame). 있어야 접지 계산이 가능하다.
    private var soleBoxes: [FootSide: OrientedBox] = [:]
    /// 자세가 바뀔 때마다 가장 낮은 발바닥이 바닥(y=0)에 닿도록 루트 높이를 맞춘다.
    /// 종전엔 고정 높이(0.265 m)라 쪼그리면 발이 뜨고 다리를 펴면 바닥을 파고들었다.
    var groundsFeet = true {
        didSet {
            guard groundsFeet != oldValue else { return }
            if groundsFeet { settleRoot() } else { root.position.y = Self.defaultRootHeight }
        }
    }
    // MARK: 물리 시뮬의 몸통 자세
    /// 물리 시뮬이 준 몸통 자세. 있으면 접지·발 고정 보정을 하지 않고 그대로 놓는다 —
    /// 넘어지는 모습까지 보여야 하기 때문이다.
    private(set) var basePose: RobotBasePose?

    /// ROS(REP 103: x 앞, y 왼쪽, z 위) → SceneKit(y 위, 앞이 −z) 축 바꿈의 회전.
    /// axis-angle (120° around (-1,1,1)/√3) 와 같다.
    static var defaultRootRotation: SCNMatrix4 {
        let n = CGFloat(1.0 / sqrt(3.0))
        return SCNMatrix4MakeRotation(2.0 * CGFloat.pi / 3.0, -n, n, n)
    }

    /// 몸통 자세를 준다. nil 이면 종전(바닥 접지)으로 돌아간다.
    func setBasePose(_ base: RobotBasePose?) {
        guard base != basePose else { return }
        basePose = base
        if let base {
            root.simdTransform = base.sceneTransform
        } else {
            root.transform = Self.defaultRootRotation
            root.position = SCNVector3(0, Self.defaultRootHeight, 0)
            settleRoot()
        }
    }

    /// 가장 낮은 발바닥의 높이(scene y). 몸통 자세를 준 상태에서 바닥과 맞는지 확인하는 데 쓴다.
    var soleClearance: CGFloat? { lowestSoleHeight() }

    /// 발 고정 중이면 두 발목 중점이 머물러야 할 위치(루트 부모 좌표의 x·z).
    private var plantedAnchor: (x: CGFloat, z: CGFloat)?
    var feetArePlanted: Bool { plantedAnchor != nil }

    /// mesh 파일 위치 지정(없으면 앱 번들의 `Meshes/`). 테스트가 vendor 원본을 쓸 때 사용.
    private let meshURL: ((String) -> URL?)?

    convenience init() throws {
        try self.init(model: BundledRobotModel.op2)
    }

    /// - Parameters:
    ///   - model: nil 이면 내장 값으로 구성(폴백·동등성 테스트용).
    ///   - meshURL: mesh 이름 → STL 파일. nil 이면 앱 번들에서 찾는다.
    init(model: BundledRobotModel.Loaded?, meshURL: ((String) -> URL?)? = nil) throws {
        self.meshURL = meshURL
        root = SCNNode()
        // ROS REP 103 (Z up, X forward, Y left) → SceneKit (Y up, X right, Z toward camera).
        // 변환: ROS X+(정면) → SceneKit Z-,  ROS Y+(좌) → SceneKit X-,  ROS Z+(위) → SceneKit Y+.
        // Maya/3ds Max viewport convention "Front view = looking in -Z" 와 정합.
        // 이 회전행렬은 axis-angle (120° around (-1,1,1)/√3) 와 동치.
        root.transform = Self.defaultRootRotation
        // 발이 Y=0 평면에 닿도록 들어올림.
        // **Sprint 16 정정**: walkReady 가 deep squat (knee ±53°) 로 변경되면서
        // 발 IK 위치가 더 멀어짐. 이전 0.345 m 은 발이 floor 아래로 침수 →
        // robot 이 공중에 떠있어 보임 (의자에 앉기 등 깊은 squat 자세). 새 hip
        // 높이 0.265 m — walkReady deep squat 시 발 floor 정확 접지.
        root.position = SCNVector3(0, Self.defaultRootHeight, 0)
        if let model {
            buildBody(from: model.model)
            buildSource = .urdf
            if let l = model.shapes["l_ank_roll_link"]?.box { soleBoxes[.left] = l }
            if let r = model.shapes["r_ank_roll_link"]?.box { soleBoxes[.right] = r }
            settleRoot()
            DFLog.visualization.info(
                "MeshRig: built from URDF model (\(model.model.joints.count, privacy: .public) joints, \(model.shapes.count, privacy: .public) link shapes)")
        } else {
            try buildBody()
            buildSource = .builtIn
            DFLog.visualization.warning("MeshRig: URDF model unavailable — built from built-in values")
        }
    }

    // MARK: - Pose application

    func apply(pose: RobotPose) {
        for j in JointID.allCases {
            guard let node = joints[j], let axis = jointAxes[j] else { continue }
            let rad = Float(pose.radians(j))
            node.rotation = SCNVector4(axis.x, axis.y, axis.z, CGFloat(rad))
        }
        settleRoot()
    }

    /// **발 고정** — 켜면 지금 두 발이 있는 자리를 기억하고, 이후 자세가 바뀌어도
    /// 발이 아니라 **몸통이** 움직이도록 루트를 옮긴다. 끄면 몸통을 중앙으로 되돌린다.
    func setFeetPlanted(_ planted: Bool) {
        guard planted != feetArePlanted else { return }
        if planted, let mid = footMidpoint() {
            plantedAnchor = (mid.x, mid.z)
        } else {
            plantedAnchor = nil
            root.position.x = 0
            root.position.z = 0
        }
        settleRoot()
    }

    /// 루트 위치 보정 — 수평은 발 고정 anchor, 수직은 바닥 접지.
    /// URDF 모델로 만든 리그에서만 동작(내장 폴백은 종전 고정 높이).
    private func settleRoot() {
        guard buildSource == .urdf, basePose == nil else { return }
        if let anchor = plantedAnchor, let mid = footMidpoint() {
            root.position.x += anchor.x - mid.x
            root.position.z += anchor.z - mid.z
        }
        if groundsFeet, let lowest = lowestSoleHeight() {
            root.position.y -= lowest
        }
    }

    /// 두 발목 중점 (루트 부모 좌표).
    private func footMidpoint() -> SCNVector3? {
        guard let l = footNodes[.left], let r = footNodes[.right] else { return nil }
        let a = l.convertPosition(SCNVector3(0, 0, 0), to: root.parent)
        let b = r.convertPosition(SCNVector3(0, 0, 0), to: root.parent)
        return SCNVector3((a.x + b.x) / 2, (a.y + b.y) / 2, (a.z + b.z) / 2)
    }

    /// 두 발바닥 상자의 꼭짓점 중 가장 낮은 높이 (루트 부모 좌표의 y).
    private func lowestSoleHeight() -> CGFloat? {
        var lowest: CGFloat?
        for (side, box) in soleBoxes {
            guard let node = footNodes[side] else { continue }
            let ax = [box.axes.columns.0, box.axes.columns.1, box.axes.columns.2]
            for sx in [-1.0, 1.0] {
                for sy in [-1.0, 1.0] {
                    for sz in [-1.0, 1.0] {
                        let c = box.center + ax[0] * (sx * box.halfExtents.x)
                            + ax[1] * (sy * box.halfExtents.y) + ax[2] * (sz * box.halfExtents.z)
                        let y = node.convertPosition(SCNVector3(c.x, c.y, c.z), to: root.parent).y
                        lowest = min(lowest ?? y, y)
                    }
                }
            }
        }
        return lowest
    }

    /// **W3**: 선택 관절 highlight. emission 채널을 직접 쓰지 않고 우선순위 합성을
    /// 경유 — 한계 경고(warn85/warn95)가 켜진 관절은 highlight 가 덮어쓰지 않는다.
    func highlight(_ joint: JointID?) {
        let prev = highlightedJoint
        highlightedJoint = joint
        if let p = prev { refreshEmission(p) }
        if let j = joint { refreshEmission(j) }
    }

    // MARK: - RigSkeleton (W3)

    var rootNode: SCNNode { root }

    func jointAnchor(_ joint: JointID) -> SCNNode? { joints[joint] }

    func linkWorldPosition(_ joint: JointID) -> SCNVector3? {
        joints[joint]?.worldPosition
    }

    func footNode(_ side: FootSide) -> SCNNode? { footNodes[side] }

    func jointAxisDirection(_ joint: JointID) -> SCNVector3? { jointAxes[joint] }

    /// 한계 경고(warn) 채널 갱신 — highlight 채널은 `highlight(_:)` 소유.
    /// `.highlight` 입력은 무시(설계: highlight 는 별도 경로). `.none` 은 warn 해제.
    func setEmissionState(_ joint: JointID, _ state: EmissionState) {
        guard state != .highlight else { return }
        if state == .none {
            warnStates[joint] = nil
        } else {
            warnStates[joint] = state
        }
        refreshEmission(joint)
    }

    var modelFrameNode: SCNNode? { modelFrame }

    /// 자기충돌에 관여한 링크 갱신(collision 채널). 바뀐 링크만 다시 칠한다.
    func setCollidingLinks(_ names: Set<String>) {
        guard names != collidingLinks else { return }
        let changed = names.symmetricDifference(collidingLinks)
        collidingLinks = names
        for name in changed { refreshEmission(link: name) }
    }

    /// 관절의 최종 emission 상태 = collision > warn(95>85) > highlight > none.
    private func resolvedEmission(_ joint: JointID) -> EmissionState {
        if let link = jointLink[joint], collidingLinks.contains(link) { return .collision }
        if let w = warnStates[joint] { return w }
        if joint == highlightedJoint { return .highlight }
        return .none
    }

    /// 합성 결과를 실제 mesh emission 에 반영. 원래 색은 originalEmissions 캐시.
    private func refreshEmission(_ joint: JointID) {
        guard let mesh = meshes[joint] else { return }
        let key = ObjectIdentifier(mesh)
        mesh.geometry?.firstMaterial?.emission.contents =
            resolvedEmission(joint).emissionColor ?? originalEmissions[key] ?? NSColor.black
    }

    /// 링크 이름 기준 갱신 — 관절이 없는 링크(몸통)도 collision 채널을 탄다.
    private func refreshEmission(link name: String) {
        if let joint = linkJoint[name] { return refreshEmission(joint) }
        guard let mesh = linkMeshes[name] else { return }
        let state: EmissionState = collidingLinks.contains(name) ? .collision : .none
        mesh.geometry?.firstMaterial?.emission.contents =
            state.emissionColor ?? originalEmissions[ObjectIdentifier(mesh)] ?? NSColor.black
    }

    // MARK: - Build

    /// **URDF 기반 구성** — 링크·관절·mesh 배치를 전부 모델에서 읽는다.
    ///
    /// 링크마다 노드 하나: `부모 링크 노드 → (origin·rpy frame) → 관절 anchor`. anchor 가
    /// 곧 자식 링크의 frame 이며 관절 회전은 anchor 에 걸린다. 종전 하드코딩과 달리
    /// 발목(ank_pitch/ank_roll)도 관절로 등록돼 자세에 따라 움직인다.
    private func buildBody(from model: RobotModel) {
        var linkNodes: [String: SCNNode] = [:]
        let rootLinkNode = SCNNode()
        rootLinkNode.name = model.rootLink
        root.addChildNode(rootLinkNode)
        linkNodes[model.rootLink] = rootLinkNode
        modelFrame = rootLinkNode
        attachVisual(of: model.links[model.rootLink], to: rootLinkNode, joint: nil)

        for joint in model.orderedJoints {
            guard let parentNode = linkNodes[joint.parent] else { continue }
            let anchor = makeJointAnchor(
                parent: parentNode,
                origin: SCNVector3(joint.origin.xyz.x, joint.origin.xyz.y, joint.origin.xyz.z),
                initialRPY: SCNVector3(joint.origin.rpy.x, joint.origin.rpy.y, joint.origin.rpy.z))
            anchor.name = joint.child
            linkNodes[joint.child] = anchor

            var jointID: JointID?
            if joint.kind == .revolute || joint.kind == .continuous,
               let id = JointID(urdfJointName: joint.name) {
                jointID = id
                joints[id] = anchor
                jointAxes[id] = SCNVector3(joint.axis.x, joint.axis.y, joint.axis.z)
                linkJoint[joint.child] = id
                jointLink[id] = joint.child
            }
            attachVisual(of: model.links[joint.child], to: anchor, joint: jointID)
        }

        // 발 anchor — 지지 다각형·FSR 접지 오버레이의 worldTransform 원천.
        if let l = linkNodes["l_ank_roll_link"] { footNodes[.left] = l }
        if let r = linkNodes["r_ank_roll_link"] { footNodes[.right] = r }
    }

    /// 링크의 `<visual>` mesh 를 링크 노드에 부착 (없으면 무시).
    private func attachVisual(of link: RobotModel.Link?, to node: SCNNode, joint: JointID?) {
        guard let link, let visual = link.visual else { return }
        let o = visual.origin
        if let mesh = attachVisualMesh(
            named: visual.meshName, to: node,
            meshOrigin: SCNVector3(o.xyz.x, o.xyz.y, o.xyz.z),
            meshRPY: SCNVector3(o.rpy.x, o.rpy.y, o.rpy.z),
            scale: Float(visual.scale.x),
            linkID: joint) {
            linkMeshes[link.name] = mesh
        }
    }

    /// **내장 값 구성(폴백)** — URDF 를 읽지 못했을 때만 쓴다. 값은 같은 URDF 에서
    /// 손으로 옮겨 적은 것이며 `MeshRigModelEquivalenceTests` 가 두 경로의 일치를 지킨다.
    /// 각 joint의 origin은 부모 link의 frame에서의 좌표 + 초기 회전(rpy).
    /// 시각 mesh는 visuals.xacro에 따라 `rpy(0,0,-π/2)` + `scale 0.001` 적용.
    private func buildBody() throws {
        // body link — 모든 부위의 부모.
        let body = SCNNode()
        root.addChildNode(body)
        modelFrame = body
        attachVisualMesh(named: "geo_op_body", to: body)

        // ── 머리: head_pan → head_tilt
        let headPanAnchor = makeJointAnchor(parent: body,
                                             origin: SCNVector3(0, 0, 0.0205))
        joints[.headPan] = headPanAnchor
        jointAxes[.headPan] = SCNVector3(0, 0, 1)
        attachVisualMesh(named: "geo_op_neck", to: headPanAnchor,
                         meshOriginZ: 0.03,
                         linkID: .headPan)

        // head_tilt: rpy(0, 33°, 0). 33° 초기 pitch가 mesh의 head_tilt anchor에
        // 적용되어 있어 우리는 회전 0일 때 head_tilt mesh가 자연스럽게 정렬됨.
        let headTiltAnchor = makeJointAnchor(
            parent: headPanAnchor,
            origin: SCNVector3(0, 0, 0.03),
            initialRPY: SCNVector3(0, Float(33.0 * Double.pi / 180.0), 0))
        joints[.headTilt] = headTiltAnchor
        jointAxes[.headTilt] = SCNVector3(0, -1, 0)
        attachVisualMesh(named: "geo_op_head", to: headTiltAnchor,
                         meshRPY: SCNVector3(0, Float.pi, Float.pi / 2),
                         linkID: .headTilt,
                         applyDefaultZRotation: false)
        // 눈·이마 카메라·정수리 LED 액센트는 제거 — 실기와 무관한 장식이라 STL 원형만
        // 표시한다 (사용자 결정 2026-06-12).

        // ── 좌측 팔
        try buildArm(side: .left, body: body)
        // ── 우측 팔
        try buildArm(side: .right, body: body)
        // ── 좌측 다리
        try buildLeg(side: .left, body: body)
        // ── 우측 다리
        try buildLeg(side: .right, body: body)
    }

    private enum Side { case left, right }

    private func buildArm(side: Side, body: SCNNode) throws {
        let yMul: Float = (side == .left) ? 1 : -1
        let signMul: Float = (side == .left) ? 1 : -1
        let shoPitchKey: JointID = (side == .left) ? .lShoulderPitch : .rShoulderPitch
        let shoRollKey:  JointID = (side == .left) ? .lShoulderRoll  : .rShoulderRoll
        let elbowKey:    JointID = (side == .left) ? .lElbow         : .rElbow
        let shoulderMesh = (side == .left) ? "geo_op_left_shoulder"   : "geo_op_right_shoulder"
        let upperArmMesh = (side == .left) ? "geo_op_left_upper-arm"  : "geo_op_right_upper-arm"
        let lowerArmMesh = (side == .left) ? "geo_op_left_lower-arm"  : "geo_op_right_lower-arm"

        // sho_pitch: origin (0, ±0.0575, 0)
        let pitchAnchor = makeJointAnchor(parent: body,
                                           origin: SCNVector3(0, yMul * 0.0575, 0))
        joints[shoPitchKey] = pitchAnchor
        jointAxes[shoPitchKey] = SCNVector3(0, signMul * 1.0, 0)
        attachVisualMesh(named: shoulderMesh, to: pitchAnchor, linkID: shoPitchKey)

        // sho_roll: origin (0, ±0.0245, -0.016), rpy (±45°, 0, 0)
        let rollAnchor = makeJointAnchor(
            parent: pitchAnchor,
            origin: SCNVector3(0, yMul * 0.0245, -0.016),
            initialRPY: SCNVector3(signMul * Float(45.0 * Double.pi / 180.0), 0, 0))
        joints[shoRollKey] = rollAnchor
        jointAxes[shoRollKey] = SCNVector3(-1, 0, 0)
        attachVisualMesh(named: upperArmMesh, to: rollAnchor, linkID: shoRollKey)

        // elbow: origin (0.016, 0, -0.06), rpy (0, -π/2, 0)
        let elbowAnchor = makeJointAnchor(
            parent: rollAnchor,
            origin: SCNVector3(0.016, 0, -0.06),
            initialRPY: SCNVector3(0, -Float.pi / 2, 0))
        joints[elbowKey] = elbowAnchor
        jointAxes[elbowKey] = SCNVector3(0, signMul * 1.0, 0)
        attachVisualMesh(named: lowerArmMesh, to: elbowAnchor, linkID: elbowKey)
    }

    private func buildLeg(side: Side, body: SCNNode) throws {
        let yMul: Float = (side == .left) ? 1 : -1
        let pitchSign: Float = (side == .left) ? -1 : 1   // l_hip_pitch axis (0,-1,0); r 는 (0,1,0)
        let kneeSign:  Float = (side == .left) ? -1 : 1
        let yawKey:   JointID = (side == .left) ? .lHipYaw   : .rHipYaw
        let rollKey:  JointID = (side == .left) ? .lHipRoll  : .rHipRoll
        let pitchKey: JointID = (side == .left) ? .lHipPitch : .rHipPitch
        let kneeKey:  JointID = (side == .left) ? .lKnee     : .rKnee
        let prefix = (side == .left) ? "geo_op_left" : "geo_op_right"

        // hip_yaw: origin (-0.005, ±0.037, -0.0907)
        let yawAnchor = makeJointAnchor(
            parent: body,
            origin: SCNVector3(-0.005, yMul * 0.037, -0.0907))
        joints[yawKey] = yawAnchor
        jointAxes[yawKey] = SCNVector3(0, 0, -1)
        attachVisualMesh(named: "\(prefix)_hip-yaw", to: yawAnchor, linkID: yawKey)

        // hip_roll: origin (0, 0, -0.0315)
        let rollAnchor = makeJointAnchor(
            parent: yawAnchor,
            origin: SCNVector3(0, 0, -0.0315))
        joints[rollKey] = rollAnchor
        jointAxes[rollKey] = SCNVector3(-1, 0, 0)
        attachVisualMesh(named: "\(prefix)_hip-roll", to: rollAnchor, linkID: rollKey)

        // hip_pitch: origin (0, 0, 0)
        let pitchAnchor = makeJointAnchor(parent: rollAnchor, origin: SCNVector3(0, 0, 0))
        joints[pitchKey] = pitchAnchor
        jointAxes[pitchKey] = SCNVector3(0, pitchSign, 0)
        attachVisualMesh(named: "\(prefix)_thigh", to: pitchAnchor, linkID: pitchKey)

        // knee: origin (0, 0, -0.093)
        let kneeAnchor = makeJointAnchor(parent: pitchAnchor,
                                          origin: SCNVector3(0, 0, -0.093))
        joints[kneeKey] = kneeAnchor
        jointAxes[kneeKey] = SCNVector3(0, kneeSign, 0)
        // 우측 knee는 mesh visual origin이 (0,0,-0.093)으로 명시됨 (URDF visuals.xacro).
        let shinMeshOriginZ: Float = (side == .right) ? -0.093 : 0
        attachVisualMesh(named: "\(prefix)_shin", to: kneeAnchor,
                         meshOriginZ: shinMeshOriginZ,
                         linkID: kneeKey)

        // ── 발목 (정적): ank_pitch + ank_roll → foot.
        // 우리 16-DOF 모델은 ankle을 직접 제어하지 않지만, 발 mesh를 정확한 위치에
        // 표시하기 위해 정적 anchor로 둔다.
        let ankPitchAnchor = SCNNode()
        ankPitchAnchor.position = SCNVector3(0, 0, -0.093)
        kneeAnchor.addChildNode(ankPitchAnchor)
        attachVisualMesh(named: "\(prefix)_ankle", to: ankPitchAnchor, linkID: nil)

        let ankRollAnchor = SCNNode()
        // l_ank_roll origin (0,0,0) — URDF
        ankPitchAnchor.addChildNode(ankRollAnchor)
        attachVisualMesh(named: "\(prefix)_foot", to: ankRollAnchor, linkID: nil)
        // **W3**: 발 anchor 기록 — 지지 다각형·FSR 접지 오버레이의 worldTransform 원천.
        footNodes[side == .left ? .left : .right] = ankRollAnchor
    }

    // MARK: - Head details (W4)

    /// **W4 (2026-06-12)**: 프리미티브 rig(`DarwinOP2Rig`)에만 있던 얼굴 디테일을
    /// STL 머리에도 이식 — 보라 LED 눈 2개(디스크, emission 0.85) + 이마 카메라 +
    // MARK: - Helpers

    /// joint anchor 노드 생성 — 부모 frame에서의 origin + 초기 회전(rpy).
    /// URDF: 자식 link = parent에서 (origin 만큼 translate) 후 (rpy 만큼 rotate).
    /// SceneKit transform = T * R 이므로 같은 노드에 position/eulerAngles 둘 다
    /// 설정해도 URDF와 일치하지만, joint 동적 회전과 충돌하지 않도록 분리한다.
    ///
    /// 노드 구조: parent → frame(position=origin, rpy) → anchor(joint rotation 적용)
    private func makeJointAnchor(parent: SCNNode,
                                  origin: SCNVector3,
                                  initialRPY: SCNVector3 = SCNVector3(0, 0, 0)) -> SCNNode {
        if initialRPY.x != 0 || initialRPY.y != 0 || initialRPY.z != 0 {
            // T 다음 R: position이 parent local에서 적용된 후 rpy 회전.
            let frame = SCNNode()
            frame.position = origin
            frame.eulerAngles = initialRPY
            parent.addChildNode(frame)
            let anchor = SCNNode()
            frame.addChildNode(anchor)
            return anchor
        } else {
            let anchor = SCNNode()
            anchor.position = origin
            parent.addChildNode(anchor)
            return anchor
        }
    }

    /// 시각 mesh attach.
    /// - meshOriginZ: visuals.xacro의 (0,0,Z) origin offset (knee/neck 특수 케이스)
    /// - meshRPY: visuals.xacro의 추가 rpy (head_tilt 특수 케이스)
    /// - applyDefaultZRotation: visuals.xacro 모든 mesh의 기본 rpy(0,0,-π/2)을 적용.
    @discardableResult
    private func attachVisualMesh(named name: String,
                                   to parent: SCNNode,
                                   meshOriginZ: Float = 0,
                                   meshOrigin: SCNVector3? = nil,
                                   meshRPY: SCNVector3? = nil,
                                   scale: Float = 0.001,
                                   linkID: JointID? = nil,
                                   applyDefaultZRotation: Bool = true) -> SCNNode? {
        do {
            let geom: SCNGeometry
            if let meshURL {
                guard let url = meshURL(name) else { throw STLLoader.Error.fileNotFound(name) }
                geom = try STLLoader.loadGeometry(url: url, scale: scale)
            } else {
                geom = try STLLoader.loadGeometry(named: name, scale: scale)
            }
            // **W1**: PBR 머티리얼 주입(부위 카테고리별 metalness/roughness).
            geom.firstMaterial = RigMaterials.material(forLinkNamed: name)
            let meshNode = SCNNode(geometry: geom)
            // visuals.xacro는 모든 mesh에 rpy(0, 0, -π/2)를 적용.
            // 일부 (head_tilt)는 별도 rpy를 가지므로 override.
            if let rpy = meshRPY {
                meshNode.eulerAngles = rpy
            } else if applyDefaultZRotation {
                meshNode.eulerAngles = SCNVector3(0, 0, -Float.pi / 2)
            }
            meshNode.position = meshOrigin ?? SCNVector3(0, 0, meshOriginZ)
            parent.addChildNode(meshNode)
            allMeshNodes.append(meshNode)
            if let id = linkID {
                meshes[id] = meshNode
            }
            let key = ObjectIdentifier(meshNode)
            originalEmissions[key] = NSColor.black
            return meshNode
        } catch {
            // mesh 로드 실패 시 그냥 plain color cube placeholder.
            // v1.11.23: print → OSLog (subsystem "com.darwinforge" / category "visualization").
            // Codex HIGH fix: privacy=.public — name + error 명시 공개 (Console 에서 표시).
            // **사이클 125 (audit #19/#36, P1/P2)**: stlLoadFailureCount 누적 — caller 가 구독
            // 가능한 flag. plain cube fallback 도 명시 — 종전 silent fallback 위험.
            stlLoadFailureCount += 1
            if !stlLoadFailureNames.contains(name) {
                stlLoadFailureNames.append(name)
            }
            DFLog.visualization.warning("STL load failed for \(name, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

}
