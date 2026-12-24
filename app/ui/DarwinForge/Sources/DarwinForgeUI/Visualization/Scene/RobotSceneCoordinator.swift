import Combine
import ForgeCore
import SceneKit
import SwiftUI
import simd

/// `RobotScene3D` 의 scene 그래프 소유자.
///
/// **W0 (2026-06-11)**: 종전 `RobotScene3D.Coordinator` 중첩 클래스를 최상위로 승격.
/// `RobotScene3D` 는 `public typealias Coordinator = RobotSceneCoordinator` 로 소스 호환.
/// 무대(조명/바닥/그리드/축) 구성은 `SceneStage` 로 위임 — 로직 변화 0, 픽셀 동일.
public final class RobotSceneCoordinator {
    public let scene: SCNScene
    public let cameraNode: SCNNode
    private let meshRig: MeshRig?
    private let primitiveRig: DarwinOP2Rig?
    private let traceNode: SCNNode
    private let axesNode: SCNNode

    /// **W3 (2026-06-12)**: rig 공통 추상화 핸들(오버레이가 rig 종류 무관 질의).
    private let rigSkeleton: RigSkeleton?
    /// **W3**: 로봇공학 오버레이 노드 풀 소유. scene root 직속(tiltNode 바깥 —
    /// 오버레이는 절대 world 좌표를 쓰므로 tilt 영향과 분리).
    private let overlayLayer = RobotOverlayLayer()
    /// 현재 오버레이 상태 — applyPose/applyHighlight 경로에서 함께 갱신.
    private var currentOverlays: RobotOverlaySet
    private var currentOverlayData: SceneOverlayData?
    private var lastPose: RobotPose = .center
    private var lastHighlight: JointID?

    // MARK: IK 핸들 (손·발 끌기)
    private let robotModel: BundledRobotModel.Loaded?
    private let limbIK: LimbIK?
    private let ikHandles = IKHandleOverlay()
    /// 핸들을 끌어 자세가 바뀔 때 호출. nil 이면 이 화면은 자세 편집 불가 → 핸들 숨김.
    var onPoseEdit: ((RobotPose, PoseEditPhase) -> Void)? {
        didSet { if (onPoseEdit == nil) != (oldValue == nil) { refreshOverlays() } }
    }
    /// 켜면 한쪽 팔다리를 끌 때 반대쪽이 좌우 대칭으로 따라온다.
    var ikMirror = false
    private var dragSession: IKDragSession?

    private struct IKDragSession {
        let handle: IKHandle
        /// 드래그 시작 시 핸들의 scene 위치.
        let startWorld: SCNVector3
        /// 시작 시 화면 깊이(투영 z) — 커서를 같은 깊이의 평면 위로 되쏜다.
        var depth: CGFloat
        let startPose: RobotPose
        /// 다리: 끄는 동안 유지할 발 방향.
        let footOrientation: simd_quatd?
        /// 실제로 자세가 한 번이라도 바뀌었는가.
        var moved = false
    }

    /// 진행 중인 드래그의 화면 깊이.
    var dragDepth: CGFloat? { dragSession?.depth }

    /// IK 핸들이 지금 쓸 수 있는 상태인가.
    var ikHandlesActive: Bool {
        currentOverlays.contains(.ikHandles) && onPoseEdit != nil
            && limbIK != nil && rigSkeleton?.modelFrameNode != nil
    }

    /// **v1.11.18.1 (2026-05-20)** — IMU tilt 적용용 wrapper 노드.
    /// 종전 (v1.11.18): root.eulerAngles 직접 set → MeshRig 의 ROS→SceneKit
    /// 좌표 변환 transform 이 덮어쓰여 robot 이 잘못 보임.
    /// 신: rig.root 를 tiltNode 안에 add. tiltNode.eulerAngles 만 변경 →
    /// root 의 좌표 변환 보존 + IMU 기울기 외부 적용.
    private let tiltNode: SCNNode

    /// P0-F: STL mesh 로드에 실패해 primitive fallback rig을 쓴 경우 true.
    /// 호출자(RobotScene3D)가 SwiftUI overlay로 노란 banner를 띄우는 데 사용.
    public let usingMeshFallback: Bool

    /// 라이브 튜닝(SceneTuning)이 갱신할 조명/IBL/바닥 핸들.
    private let stageHandle: SceneStage.StageHandle
    /// SceneTuning 변경 구독 — 뷰 계층과 무관하게 모든 활성 씬에 즉시 반영.
    private var tuningCancellable: AnyCancellable?

    // MARK: 그래픽 품질
    /// 품질 설정 구독. nil 이면(헤드리스 스냅샷) 품질 경로를 전혀 타지 않는다 — 결정성 보존.
    private var qualityCancellable: AnyCancellable?
    /// 뷰 쪽 품질 구독(안티앨리어싱·프레임) — 뷰와 수명을 같이하도록 여기 보관.
    var viewQualityCancellable: AnyCancellable?
    /// 모델 클릭으로 관절이 선택될 때 호출. nil 이면 클릭 선택 없음.
    var onJointPick: ((JointID) -> Void)?
    /// IBL 을 껐다 켤 때 되돌릴 강도(preset 값, 사용자가 튜닝하면 그 값).
    private var baseIblIntensity: CGFloat
    /// 단순 음영에서 IBL 대신 어두운 면을 채우는 환경광. 평소 강도 0.
    private let ambientFill = SCNLight()
    /// 이 장면의 PBR 머티리얼 전부(로봇·바닥·소품). 단순 음영 전환 대상 — 장면마다 따로
    /// 들고 있어 다른 장면(헤드리스 스냅샷 포함)에 영향을 주지 않는다.
    private var pbrMaterials: [SCNMaterial] = []
    private var simpleShadingApplied = false
    private(set) var appliedQuality: ViewportQualityProfile?
    /// 조작 중 임시로 낮춘 상태인가.
    private var interactionReduced = false

    /// **W2 (2026-06-11)**: 화면별 환경 프리셋 주입. 기본 `.studio`(= W1 값, 픽셀 동일).
    /// preset 은 빌드 시 고정 — 런타임 변경 미지원(코디네이터 재생성 비용 회피).
    public convenience init(preset: ScenePreset = .studio) {
        self.init(preset: preset, model: BundledRobotModel.op2)
    }

    /// 화면용 — 품질 설정을 구독한다. (헤드리스 스냅샷은 위 init 을 써서 구독하지 않는다.)
    @MainActor
    convenience init(preset: ScenePreset, quality: ViewportQualityStore) {
        self.init(preset: preset, model: BundledRobotModel.op2)
        applyQuality(quality.profile)
        qualityCancellable = quality.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self, weak quality] in
                MainActor.assumeIsolated {
                    guard let self, let quality else { return }
                    self.applyQuality(quality.profile)
                }
            }
    }

    /// - Parameter model: 로봇 기구 모델(테스트 주입용). nil 이면 내장 리그 + IK 비활성.
    init(preset: ScenePreset, model: BundledRobotModel.Loaded?) {
        robotModel = model
        limbIK = model.map { LimbIK(model: $0.model, shapes: $0.shapes) }
        let spec = SceneEnvironmentSpec.spec(for: preset)
        baseIblIntensity = spec.iblIntensity
        currentOverlays = RobotOverlaySet.defaults(for: preset)   // W3: 화면별 기본 오버레이.
        scene = SCNScene()
        scene.background.contents = NSColor.clear

        // ── 무대: 조명(key+rim) + IBL + 바닥 + 그리드 — SceneStage 로 위임(preset 스펙 소비).
        let lights = SceneStage.installLighting(into: scene, spec: spec)

        // ── 카메라 — InteractiveSceneView default와 동일 위치 (snapshot test consistency).
        let cam = SCNCamera()
        cam.fieldOfView = 28                                  // 살짝 좁혀서 perspective distortion 감소
        cam.zNear = 0.03
        cam.zFar = 60
        // HDR + bloom은 흰 robot에서 burn-out을 만들어 비활성화.
        cam.wantsHDR = false
        cam.bloomIntensity = 0
        cameraNode = SCNNode()
        cameraNode.camera = cam
        let dAz: CGFloat = InteractiveSceneView.defaultAzimuth
        let dEl: CGFloat = InteractiveSceneView.defaultElevation
        let dD:  CGFloat = InteractiveSceneView.defaultDistance
        let dT = InteractiveSceneView.defaultTarget
        let cosE: CGFloat = cos(dEl)
        let cx: CGFloat = dD * cosE * sin(dAz)
        let cy: CGFloat = dD * sin(dEl)
        let cz: CGFloat = dD * cosE * cos(dAz)
        cameraNode.position = SCNVector3(
            CGFloat(dT.x) + cx,
            CGFloat(dT.y) + cy,
            CGFloat(dT.z) + cz
        )
        cameraNode.look(at: dT)
        scene.rootNode.addChildNode(cameraNode)

        // ── 그라운드 + 그리드(셰이더 AA) + 소품.
        let floorNode = SceneStage.makeFloor(spec: spec)
        scene.rootNode.addChildNode(floorNode)
        scene.rootNode.addChildNode(GridFloorMaterial.makeGridNode(style: spec.grid))
        scene.rootNode.addChildNode(SceneStage.makeProps(spec: spec))

        // 라이브 튜닝 핸들 — 조명/IBL/바닥 참조 보관.
        stageHandle = SceneStage.StageHandle(
            keyLight: lights.key, rimLight: lights.rim,
            floorMaterial: floorNode.geometry?.firstMaterial, scene: scene)

        axesNode = SceneStage.makeAxes()
        scene.rootNode.addChildNode(axesNode)

        // 단순 음영용 환경광 — 강도 0 으로 붙여 두고 품질 "낮음"에서만 올린다.
        ambientFill.type = .ambient
        ambientFill.intensity = 0
        let ambientNode = SCNNode()
        ambientNode.light = ambientFill
        scene.rootNode.addChildNode(ambientNode)

        // ── 휴머노이드: ROBOTIS-OP2-Common URDF + STL mesh (Apache 2.0).
        //    실패 시 primitive 폴백 rig 사용.
        // **v1.11.18.1**: tiltNode wrapper 도입 — IMU 기울기 적용을 별도 노드로 분리.
        tiltNode = SCNNode()
        scene.rootNode.addChildNode(tiltNode)
        if let mr = try? MeshRig(model: model) {
            meshRig = mr
            primitiveRig = nil
            usingMeshFallback = false
            tiltNode.addChildNode(mr.root)  // 종전: scene.rootNode 직접
            rigSkeleton = mr
        } else {
            meshRig = nil
            let pr = DarwinOP2Rig()
            primitiveRig = pr
            usingMeshFallback = true   // P0-F: SwiftUI overlay에서 banner를 띄우게 시그널.
            tiltNode.addChildNode(pr.root)  // 종전: scene.rootNode 직접
            rigSkeleton = pr
        }

        // **W3**: 오버레이 root 를 scene root 직속으로(tilt 바깥). 오버레이 노드는
        // rig 의 절대 world 좌표를 직접 쓰므로 tiltNode 자식이면 이중 적용된다.
        scene.rootNode.addChildNode(overlayLayer.root)
        scene.rootNode.addChildNode(ikHandles.container)

        traceNode = SCNNode()
        scene.rootNode.addChildNode(traceNode)

        // 2026-05-17 perf audit CRITICAL fix: SCNNode pool 신규.
        // 종전: applyFootTrace 매 50ms 마다 200 SCNNode + SCNSphere + SCNMaterial
        //       alloc → ~600 object/tick × ARC churn = GC pressure 심각.
        // 신규: pool 200 개 1회 alloc, position + opacity 만 갱신, isHidden 으로
        //       활성 개수 조절.
        traceDotPool = (0..<Self.traceDotPoolSize).map { _ in
            let dot = SCNSphere(radius: 0.011)
            let m = SCNMaterial()
            m.diffuse.contents = NSColor.systemOrange
            m.emission.contents = NSColor.orange
            m.lightingModel = .constant
            dot.firstMaterial = m
            let n = SCNNode(geometry: dot)
            n.isHidden = true   // 초기 — trace 가 없으면 모두 숨김
            traceNode.addChildNode(n)
            return n
        }

        // **W2 충돌 회피**: 종전 init 의 `applyTuning()` 은 preset 조명/바닥/IBL 을
        // SceneTuning 의 절대 기본값(550/180/1.0/0.10…)으로 덮어써 화면별 프리셋을
        // 무력화한다. preset 은 빌드 시 spec 이 소유하므로 init 에선 **머티리얼 튜닝만**
        // 적용한다(머티리얼은 전 화면 공용). 라이브 패널 슬라이더를 사용자가 움직이면
        // 그때 full applyTuning() 이 절대값으로 조명/바닥까지 오버라이드(디버그 도구).
        RigMaterials.applyTuning(SceneTuning.shared)
        var seen = Set<ObjectIdentifier>()
        scene.rootNode.enumerateHierarchy { node, _ in
            for material in node.geometry?.materials ?? []
            where material.lightingModel == .physicallyBased
                && seen.insert(ObjectIdentifier(material)).inserted {
                pbrMaterials.append(material)
            }
        }
        tuningCancellable = SceneTuning.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.applyTuning() }
    }

    /// 2026-05-17 perf audit: footTrail max 200 (WalkLabSession.swift:1108) 정합.
    private static let traceDotPoolSize = 200
    private var traceDotPool: [SCNNode] = []

    // MARK: bindings

    public func applyPose(_ pose: RobotPose) {
        meshRig?.apply(pose: pose)
        primitiveRig?.apply(pose: pose)
        lastPose = pose
        refreshOverlays()   // W3: pose 변경과 동일 경로에서 오버레이 갱신(자체 타이머 없음).
    }

    /// 물리 시뮬의 몸통 자세(없으면 종전처럼 바닥에 세운다). mesh 리그에서만 동작한다.
    public func applyBasePose(_ base: RobotBasePose?) {
        guard meshRig?.basePose != base else { return }
        meshRig?.setBasePose(base)
        refreshOverlays()
    }

    public func applyHighlightPublic(_ joint: JointID?) {
        meshRig?.highlight(joint)
        primitiveRig?.highlight(joint)
        lastHighlight = joint
        refreshOverlays()
    }

    /// **W3**: 활성 오버레이 집합 + 외부 텔레메트리 주입(화면 토글/세션 데이터).
    /// 값이 바뀐 경우에만 즉시 재갱신.
    public func applyOverlays(_ overlays: RobotOverlaySet, data: SceneOverlayData?) {
        let changed = overlays != currentOverlays || data != currentOverlayData
        currentOverlays = overlays
        currentOverlayData = data
        // 발 고정은 IK 핸들이 켜져 있을 때만 의미가 있다.
        meshRig?.setFeetPlanted(overlays.contains(.footLock) && overlays.contains(.ikHandles))
        if changed { refreshOverlays() }
    }

    /// 저장된 pose/highlight/overlays/data 로 오버레이 풀 갱신. 0-alloc 경로.
    private func refreshOverlays() {
        guard let rig = rigSkeleton else { return }
        overlayLayer.update(overlays: currentOverlays,
                            pose: lastPose,
                            highlight: lastHighlight,
                            data: currentOverlayData,
                            rig: rig,
                            model: robotModel)
        ikHandles.setEnabled(ikHandlesActive, footLock: meshRig?.feetArePlanted ?? false)
        ikHandles.update(rig: rig, pose: lastPose, ik: limbIK)
    }

    // MARK: - IK 핸들 드래그

    /// 화면 좌표에서 집힌 핸들 (없으면 nil).
    func ikHandle(at point: CGPoint, in view: SCNView) -> IKHandle? {
        guard ikHandlesActive else { return nil }
        let hits = view.hitTest(point, options: [
            .rootNode: ikHandles.container,
            .searchMode: SCNHitTestSearchMode.all.rawValue,
            .ignoreHiddenNodes: true,
        ])
        for hit in hits {
            if let handle = ikHandles.handle(for: hit.node) { return handle }
        }
        return nil
    }

    /// 핸들 드래그 시작 — 뷰 없이도 호출 가능(테스트).
    @discardableResult
    func beginHandleDrag(_ handle: IKHandle, depth: CGFloat = 0) -> Bool {
        guard ikHandlesActive, ikHandles.visibleHandles.contains(handle),
              let node = ikHandles.node(for: handle), let ik = limbIK else { return false }
        var footOrientation: simd_quatd?
        if case .limb(let limb) = handle, limb.isLeg {
            footOrientation = simd_quatd(
                IKSolver.rotation(of: ik.effectorTransform(pose: lastPose, limb: limb)))
        }
        dragSession = IKDragSession(handle: handle, startWorld: node.worldPosition, depth: depth,
                                    startPose: lastPose, footOrientation: footOrientation)
        ikHandles.setActive(handle)
        return true
    }

    /// 핸들을 scene 좌표 `world` 로 끈다. 풀린 자세는 `onPoseEdit(.changed)` 로 나간다.
    func moveHandleDrag(toWorld world: SCNVector3) {
        guard let session = dragSession, let ik = limbIK,
              let frame = rigSkeleton?.modelFrameNode else { return }
        var next: RobotPose?
        switch session.handle {
        case .limb(let limb):
            let t = frame.convertPosition(world, from: nil)
            let target = SIMD3(Double(t.x), Double(t.y), Double(t.z))
            // 닿지 않으면 가장 가까운 자세 — 손이 목표 쪽으로 끝까지 뻗는다.
            var pose = ik.solve(pose: lastPose, limb: limb, target: target,
                                orientation: session.footOrientation).pose
            if ikMirror { pose = ik.mirroring(limb, in: pose) }
            next = pose
        case .pelvis:
            // 발은 제자리, 몸통을 시작점 대비 이동량만큼. 누적 오차가 없도록 항상
            // 드래그 시작 자세에서 다시 푼다.
            let d = SCNVector3(world.x - session.startWorld.x,
                               world.y - session.startWorld.y,
                               world.z - session.startWorld.z)
            let local = frame.convertVector(d, from: nil)
            let solution = ik.shiftBody(pose: session.startPose,
                                        by: SIMD3(Double(local.x), Double(local.y), Double(local.z)))
            // 발이 떨어져야만 가능한 위치면 무시 — 마지막으로 가능했던 자세 유지.
            if solution.reached { next = solution.pose }
        }
        guard let pose = next, pose != lastPose else { return }
        dragSession?.moved = true
        applyPose(pose)                    // 즉시 미리보기(상위 상태 갱신을 기다리지 않는다).
        onPoseEdit?(pose, .changed)
    }

    func endHandleDrag() {
        guard let session = dragSession else { return }
        dragSession = nil
        ikHandles.setActive(nil)
        // 핸들을 눌렀다 떼기만 한 경우엔 "확정"을 알리지 않는다 — 확정은 실시간 반영이
        // 켜져 있으면 로봇 전송으로 이어지므로, 바뀐 게 없는데 보내서는 안 된다.
        guard session.moved else { return }
        onPoseEdit?(lastPose, .ended)
    }

    /// 테스트 전용 — STL 리그 접근.
    var testRig: MeshRig? { meshRig }

    /// 현재 화면의 핸들 scene 위치 (테스트·진단용).
    func ikHandleWorldPosition(_ handle: IKHandle) -> SCNVector3? {
        guard ikHandles.visibleHandles.contains(handle) else { return nil }
        return ikHandles.node(for: handle)?.worldPosition
    }

    /// 2026-05-17 perf audit fix: pool 재사용 — alloc 0.
    /// 종전 매 50ms 600+ object alloc/dealloc → 0 alloc, position/opacity 만 update.
    func applyFootTrace(_ trace: [SIMD3<Double>]) {
        let activeCount = min(trace.count, traceDotPool.count)

        // trace.count < 2 (점만 있음) — 전부 숨김.
        guard trace.count > 1 else {
            for node in traceDotPool where !node.isHidden {
                node.isHidden = true
            }
            return
        }

        // 활성 노드 — position + opacity update.
        for idx in 0..<activeCount {
            let p = trace[idx]
            let alpha = CGFloat(idx) / CGFloat(max(activeCount - 1, 1))
            let node = traceDotPool[idx]
            node.position = SCNVector3(-CGFloat(p.y),
                                       CGFloat(p.z) * 0.5 + 0.001,
                                       -CGFloat(p.x))
            // material 은 1회 alloc된 sphere 의 first material — opacity 만 갱신.
            if let mat = node.geometry?.firstMaterial {
                mat.diffuse.contents = NSColor.systemOrange
                    .withAlphaComponent(0.25 + alpha * 0.65)
                mat.emission.contents = NSColor.orange
                    .withAlphaComponent(alpha * 0.55)
            }
            if node.isHidden { node.isHidden = false }
        }

        // 비활성 노드 — 숨김 (alloc 없이 visibility 토글만).
        if activeCount < traceDotPool.count {
            for idx in activeCount..<traceDotPool.count {
                let node = traceDotPool[idx]
                if !node.isHidden { node.isHidden = true }
            }
        }
    }

    func applyHighlight(_ joint: JointID?) {
        applyHighlightPublic(joint)
    }

    func applyAxesVisible(_ visible: Bool) {
        axesNode.isHidden = !visible
    }

    /// 라이브 튜닝값(SceneTuning.shared)을 조명/IBL/바닥 + 모든 카테고리 머티리얼에 적용.
    /// `RobotScene3D.make/updateNSView` 에서 호출(패널 슬라이더 변경 → body 재평가 경유).
    func applyTuning() {
        let t = SceneTuning.shared
        SceneStage.apply(t, to: stageHandle)
        RigMaterials.applyTuning(t)
        // 튜닝이 IBL 강도를 절대값으로 덮어쓰므로, 품질이 IBL 을 끈 상태면 다시 끈다.
        baseIblIntensity = CGFloat(t.iblIntensity)
        if let quality = appliedQuality { applyQuality(quality) }
    }

    // MARK: - 그래픽 품질

    /// 단순 음영에서 IBL 을 대신하는 환경광 강도.
    static let simpleShadingAmbient: CGFloat = 450

    /// 품질 단계의 장면 쪽 파라미터(그림자·음영·IBL)를 적용한다.
    /// 뷰 쪽(안티앨리어싱·프레임·해상도)은 `InteractiveSceneView.applyQuality` 가 맡는다.
    func applyQuality(_ profile: ViewportQualityProfile) {
        appliedQuality = profile
        let key = stageHandle.keyLight
        key.castsShadow = profile.shadows
        key.shadowMapSize = CGSize(width: profile.shadowMapSize, height: profile.shadowMapSize)
        key.shadowSampleCount = interactionReduced ? 1 : profile.shadowSampleCount

        if profile.simpleShading != simpleShadingApplied {
            simpleShadingApplied = profile.simpleShading
            for material in pbrMaterials {
                material.lightingModel = profile.simpleShading ? .blinn : .physicallyBased
            }
        }
        ambientFill.intensity = profile.simpleShading ? Self.simpleShadingAmbient : 0
        scene.lightingEnvironment.intensity = profile.simpleShading ? 0 : baseIblIntensity
    }

    /// 드래그·줌 하는 동안 그림자 샘플을 1 로 낮춘다(끝나면 복원).
    func setInteractionReduced(_ reduced: Bool) {
        guard reduced != interactionReduced else { return }
        interactionReduced = reduced
        guard let profile = appliedQuality else { return }
        stageHandle.keyLight.shadowSampleCount = reduced ? 1 : profile.shadowSampleCount
    }

    // MARK: - 초점 · 선택

    /// 선택(하이라이트)된 관절의 scene 위치 — 뷰포트 "초점 맞추기"가 쓴다.
    var highlightedJointWorldPosition: SCNVector3? {
        guard let joint = lastHighlight else { return nil }
        return rigSkeleton?.linkWorldPosition(joint)
    }

    /// 화면 좌표 아래에 있는 관절(없으면 nil). 가장 앞에 있는 mesh 가 속한 관절.
    func joint(at point: CGPoint, in view: SCNView) -> JointID? {
        guard let rig = rigSkeleton else { return nil }
        let hits = view.hitTest(point, options: [
            .rootNode: rig.rootNode,
            .searchMode: SCNHitTestSearchMode.closest.rawValue,
            .ignoreHiddenNodes: true,
        ])
        guard let node = hits.first?.node else { return nil }
        return jointOwning(node, in: rig)
    }

    /// `node` 에서 부모로 올라가며 처음 만나는 관절 anchor 의 관절.
    func jointOwning(_ node: SCNNode, in rig: RigSkeleton) -> JointID? {
        var anchors: [ObjectIdentifier: JointID] = [:]
        for joint in JointID.allCases {
            if let anchor = rig.jointAnchor(joint) { anchors[ObjectIdentifier(anchor)] = joint }
        }
        var current: SCNNode? = node
        while let n = current {
            if let joint = anchors[ObjectIdentifier(n)] { return joint }
            if n === rig.rootNode { return nil }
            current = n.parent
        }
        return nil
    }

    /// **v1.11.18 (2026-05-19)**: IMU 기반 robot tilt 적용.
    /// **v1.11.18.1 (2026-05-20) — bug fix**: tiltNode wrapper 사용. 종전 직접
    /// root.eulerAngles set → MeshRig 의 ROS→SceneKit 좌표 변환 transform (root)
    /// 덮어써져서 robot 이 잘못 보였음. tiltNode 는 transform 미설정이라 안전.
    ///
    /// 축 매핑 (SceneKit world frame, Y up):
    /// - pitchDeg → X 축 회전 (전후 기울기, robot 의 forward = -Z)
    /// - rollDeg → Z 축 회전 (좌우 기울기, robot 의 좌우 = X)
    /// SceneKit eulerAngles 는 radian. CGFloat 인자 (macOS).
    func applyImuTilt(rollDeg: Double, pitchDeg: Double) {
        let safeRoll = ImuAttitudeDisplayMapping.sanitize(rollDeg)
        let safePitch = ImuAttitudeDisplayMapping.sanitize(pitchDeg)
        let rollRad = CGFloat(safeRoll * .pi / 180.0)
        let pitchRad = CGFloat(safePitch * .pi / 180.0)
        tiltNode.eulerAngles = SCNVector3(x: pitchRad, y: 0, z: rollRad)
    }
}

/// 핸들 드래그로 자세가 바뀌는 단계.
public enum PoseEditPhase: Sendable {
    /// 끄는 중 — 화면 미리보기만. 로봇으로 보내지 않는다.
    case changed
    /// 손을 뗌 — 확정. 실시간 반영이 켜져 있으면 이때 한 번 보낸다.
    case ended
}

extension RobotSceneCoordinator: SceneDragInterceptor {
    public func beginSceneDrag(at point: CGPoint, in view: SCNView) -> Bool {
        guard let handle = ikHandle(at: point, in: view),
              let node = ikHandleWorldPosition(handle) else { return false }
        // 핸들의 화면 깊이를 기억 — 커서를 카메라와 평행한 그 평면 위로 되쏜다.
        return beginHandleDrag(handle, depth: view.projectPoint(node).z)
    }

    public func continueSceneDrag(to point: CGPoint, in view: SCNView) {
        guard let depth = dragDepth else { return }
        moveHandleDrag(toWorld: view.unprojectPoint(SCNVector3(point.x, point.y, depth)))
    }

    public func endSceneDrag() { endHandleDrag() }
}
