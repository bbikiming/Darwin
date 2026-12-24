import ForgeCore
import Metal
import SceneKit
import SwiftUI

/// SceneKit 기반 16-DOF 휴머노이드 실시간 뷰어 — ROBOTIS-OP2 비주얼 모사.
///
/// Webots `robotis-op2` proto의 mesh를 직접 import하지 않고 SceneKit primitives
/// (SCNBox/SCNSphere/SCNCylinder/SCNCapsule)로 외형을 재현. 모든 관절에는 회전
/// 노드 + MX-28T 모터 그룹 + 본 메시가 묶여 있다.
///
/// **W0 (2026-06-11)**: scene 그래프 소유 로직은 `RobotSceneCoordinator`,
/// 무대(조명/바닥/그리드/축)는 `SceneStage`, 프리미티브 rig 은 `DarwinOP2Rig.swift`
/// 로 분리. 본 파일은 NSViewRepresentable 결선 + 헤드리스 렌더 extension 만 보유.
public struct RobotScene3D: NSViewRepresentable {
    /// **W0**: 종전 중첩 `Coordinator` 클래스를 `RobotSceneCoordinator` 로 승격.
    /// 소스 호환을 위한 typealias — `RobotScene3D.Coordinator` 참조 보존.
    public typealias Coordinator = RobotSceneCoordinator

    public let pose: RobotPose
    public let footTrace: [SIMD3<Double>]
    public let highlight: JointID?
    public let showAxes: Bool
    /// P0-F: STL mesh fallback 신호용. 코디네이터가 활성 시 banner 띄우도록 호출자가 구독.
    public let onMeshFallback: ((Bool) -> Void)?
    /// SwiftUI 측에서 ViewCube 등으로 카메라를 조작할 때 사용. nil이면 자체 인터랙션만.
    public let cameraController: CameraController?
    /// **v1.11.18 (2026-05-19)** — IMU 기반 base orientation tilt.
    /// 실시간 imuRollDeg/imuPitchDeg 가 robot 전체 root 노드의 eulerAngles 에 적용.
    /// 사용자 워크랩 진입 시 robot 의 실제 기울기 시각화 (sim/real 무관).
    /// default 0 — 종전 호출처는 변경 X.
    public let imuRollDeg: Double
    public let imuPitchDeg: Double
    /// **W2**: 화면별 3D 환경 프리셋(조명·IBL tint·바닥·그리드·소품). 화면당 고정.
    public let preset: ScenePreset
    /// **W3**: 활성 로봇공학 오버레이. nil 이면 preset 기본값(코디네이터가 소유).
    public let overlays: RobotOverlaySet?
    /// **W3**: 오버레이가 소비할 외부 텔레메트리(FSR·ZMP verdict 등). nil 이면 휴리스틱.
    public let overlayData: SceneOverlayData?
    /// IK 핸들을 끌어 자세가 바뀔 때 호출. nil(기본)이면 핸들이 나타나지 않는다 —
    /// 자세를 편집할 수 있는 화면(스튜디오)만 넘긴다.
    public let onPoseEdit: ((RobotPose, PoseEditPhase) -> Void)?
    /// 한쪽을 끌면 반대쪽이 좌우 대칭으로 따라오게 한다.
    public let ikMirror: Bool
    /// 모델의 부위를 클릭했을 때 그 관절을 알린다. nil(기본)이면 클릭 선택 없음.
    public let onJointPick: ((JointID) -> Void)?
    /// 물리 시뮬이 준 몸통 위치·회전. nil(기본)이면 로봇을 바닥에 세워 둔다.
    public let basePose: RobotBasePose?
    /// 있으면 자세를 SwiftUI 갱신 없이 이 통로로도 받는다(재생용).
    let live: RobotSceneLiveSource?

    public init(pose: RobotPose,
                footTrace: [SIMD3<Double>] = [],
                highlight: JointID? = nil,
                showAxes: Bool = true,
                onMeshFallback: ((Bool) -> Void)? = nil,
                cameraController: CameraController? = nil,
                imuRollDeg: Double = 0,
                imuPitchDeg: Double = 0,
                preset: ScenePreset = .studio,
                overlays: RobotOverlaySet? = nil,
                overlayData: SceneOverlayData? = nil,
                onPoseEdit: ((RobotPose, PoseEditPhase) -> Void)? = nil,
                ikMirror: Bool = false,
                onJointPick: ((JointID) -> Void)? = nil,
                basePose: RobotBasePose? = nil,
                live: RobotSceneLiveSource? = nil) {
        self.basePose = basePose
        self.live = live
        self.onJointPick = onJointPick
        self.onPoseEdit = onPoseEdit
        self.ikMirror = ikMirror
        self.pose = pose
        self.footTrace = footTrace
        self.highlight = highlight
        self.showAxes = showAxes
        self.onMeshFallback = onMeshFallback
        self.cameraController = cameraController
        self.imuRollDeg = imuRollDeg
        self.imuPitchDeg = imuPitchDeg
        self.preset = preset
        self.overlays = overlays
        self.overlayData = overlayData
    }

    /// overlays 가 nil 이면 preset 기본값을 코디네이터에서 가져온다.
    private func resolvedOverlays() -> RobotOverlaySet {
        overlays ?? RobotOverlaySet.defaults(for: preset)
    }

    public func makeNSView(context: Context) -> InteractiveSceneView {
        let view = InteractiveSceneView(frame: .zero)
        view.scene = context.coordinator.scene
        view.backgroundColor = .clear
        view.autoenablesDefaultLighting = false
        // 안티앨리어싱·프레임 상한·해상도는 그래픽 품질 설정이 정한다(ViewportQualityStore).
        // 종전 고정값(4× MSAA, 30fps)은 "높음" 단계와 같다(프레임 상한만 60).
        view.pointOfView = context.coordinator.cameraNode
        view.applyCamera()                         // orbit state → 카메라 적용
        view.dragInterceptor = context.coordinator  // IK 핸들이 카메라보다 먼저 드래그를 받는다.
        let coordinator = context.coordinator
        let quality = ViewportQualityStore.shared
        view.applyQuality(quality.profile, showStatistics: quality.showStatistics,
                          reduceWhileInteracting: quality.reduceWhileInteracting)
        view.onInteractionReducedChange = { [weak coordinator] reduced in
            coordinator?.setInteractionReduced(reduced)
        }
        coordinator.viewQualityCancellable = quality.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak view, weak quality] in
                MainActor.assumeIsolated {
                    guard let view, let quality else { return }
                    view.applyQuality(quality.profile, showStatistics: quality.showStatistics,
                                      reduceWhileInteracting: quality.reduceWhileInteracting)
                }
            }
        // 초점 맞추기(F) — 선택된 관절이 있으면 그 위치로.
        view.focusPointProvider = { [weak coordinator] in coordinator?.highlightedJointWorldPosition }
        // 모델 클릭 → 관절 선택. 콜백은 코디네이터가 최신 것으로 들고 있다.
        coordinator.onJointPick = onJointPick
        view.onClickWithoutDrag = { [weak coordinator, weak view] point in
            guard let coordinator, let view, let pick = coordinator.onJointPick,
                  let joint = coordinator.joint(at: point, in: view) else { return }
            pick(joint)
        }
        // 화면(preset)별로 마지막 시점을 기억한다.
        view.enableCameraPersistence(defaults: .standard,
                                     key: "df.viewport.camera.\(preset.rawValue)")
        context.coordinator.onPoseEdit = onPoseEdit
        context.coordinator.ikMirror = ikMirror
        connectLive(to: context.coordinator)
        context.coordinator.applyOverlays(resolvedOverlays(), data: overlayData)  // W3: pose 전 주입.
        context.coordinator.applyPose(pose)
        context.coordinator.applyBasePose(basePose)
        context.coordinator.applyFootTrace(footTrace)
        context.coordinator.applyHighlight(highlight)
        context.coordinator.applyAxesVisible(showAxes)
        context.coordinator.applyImuTilt(rollDeg: imuRollDeg, pitchDeg: imuPitchDeg)
        // ViewCube/Home 버튼이 카메라를 조작할 수 있도록 controller에 view 등록.
        if let controller = cameraController {
            Task { @MainActor in controller.view = view }
        }
        // P0-F: makeNSView 한 번 호출 시 fallback 여부를 호출자에게 통지.
        if let cb = onMeshFallback {
            let active = context.coordinator.usingMeshFallback
            Task { @MainActor in cb(active) }
        }
        return view
    }

    public func updateNSView(_ nsView: InteractiveSceneView, context: Context) {
        context.coordinator.onJointPick = onJointPick
        context.coordinator.onPoseEdit = onPoseEdit
        context.coordinator.ikMirror = ikMirror
        connectLive(to: context.coordinator)
        context.coordinator.applyOverlays(resolvedOverlays(), data: overlayData)  // W3.
        context.coordinator.applyPose(pose)
        context.coordinator.applyBasePose(basePose)
        context.coordinator.applyFootTrace(footTrace)
        context.coordinator.applyHighlight(highlight)
        context.coordinator.applyAxesVisible(showAxes)
        context.coordinator.applyImuTilt(rollDeg: imuRollDeg, pitchDeg: imuPitchDeg)
    }

    /// 뷰포트는 주는 만큼 채운다. 이것을 정해 두지 않으면 SwiftUI 가 자세가 바뀔 때마다 AppKit 뷰에
    /// 크기를 다시 묻고, 그 답을 기다리는 바깥 배치가 전부 다시 계산된다(재생 중 초당 30번).
    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: InteractiveSceneView,
                             context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 480, height: 360))
    }

    private func connectLive(to coordinator: Coordinator) {
        live?.sink = { [weak coordinator] pose, base in
            coordinator?.applyPose(pose)
            coordinator?.applyBasePose(base)
        }
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(preset: preset, quality: .shared)
    }
}

// MARK: - Headless rendering (for visual self-tests)

public extension RobotScene3D {
    /// 헤드리스 SCNRenderer로 한 프레임 렌더 → NSImage.
    /// 자체 검증(스크린샷 비교) 또는 docs/preview용.
    @MainActor
    static func renderImage(pose: RobotPose,
                            size: CGSize = CGSize(width: 1024, height: 768),
                            highlight: JointID? = nil,
                            cameraOverride: SCNVector3? = nil,
                            preset: ScenePreset = .studio,
                            overlays: RobotOverlaySet? = nil,
                            overlayData: SceneOverlayData? = nil) -> NSImage? {
        let coord = Coordinator(preset: preset)
        // **W3**: 오버레이 주입(nil 이면 preset 기본값) → pose/highlight 순으로 갱신.
        coord.applyOverlays(overlays ?? RobotOverlaySet.defaults(for: preset), data: overlayData)
        coord.applyPose(pose)
        coord.applyHighlightPublic(highlight)

        if let cam = cameraOverride {
            coord.cameraNode.position = cam
            coord.cameraNode.look(at: SCNVector3(0, 0.27, 0))
        }

        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        let renderer = SCNRenderer(device: device, options: nil)
        renderer.scene = coord.scene
        renderer.pointOfView = coord.cameraNode
        return renderer.snapshot(atTime: 0,
                                 with: size,
                                 antialiasingMode: .multisampling4X)
    }

    /// 헤드리스 PNG 저장. 성공 시 true.
    @MainActor
    @discardableResult
    static func writePNG(pose: RobotPose,
                         to url: URL,
                         size: CGSize = CGSize(width: 1024, height: 768),
                         highlight: JointID? = nil,
                         cameraOverride: SCNVector3? = nil,
                         preset: ScenePreset = .studio,
                         overlays: RobotOverlaySet? = nil,
                         overlayData: SceneOverlayData? = nil) -> Bool {
        guard let img = renderImage(pose: pose, size: size,
                                    highlight: highlight,
                                    cameraOverride: cameraOverride,
                                    preset: preset,
                                    overlays: overlays,
                                    overlayData: overlayData),
              let tiff = img.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            return false
        }
        return (try? png.write(to: url)) != nil
    }
}
