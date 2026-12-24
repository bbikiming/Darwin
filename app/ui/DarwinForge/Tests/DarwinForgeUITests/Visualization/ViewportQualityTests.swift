import ForgeCore
import SceneKit
import XCTest
import simd
@testable import DarwinForgeUI

/// 뷰포트 그래픽 품질 · 렌더 절약 · 초점/직교/커서 줌 · 클릭 선택 · 시점 저장.
@MainActor
final class ViewportQualityTests: XCTestCase {

    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "ViewportQualityTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func env(gpu: Bool = true, lowPowerGPU: Bool = false,
                     lowPowerMode: Bool = false) -> ViewportQualityEnvironment {
        ViewportQualityEnvironment(hasGPU: gpu, isLowPowerGPU: lowPowerGPU,
                                   lowPowerMode: lowPowerMode)
    }

    private func makeView(for coord: RobotSceneCoordinator) -> InteractiveSceneView {
        let view = InteractiveSceneView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        view.scene = coord.scene
        view.pointOfView = coord.cameraNode
        view.applyCamera()
        view.isSpaceHeld = { false }
        return view
    }

    private func settle(_ view: InteractiveSceneView, ticks: Int = 300) {
        for _ in 0..<ticks { view.tickForTesting() }
    }

    /// 화면 좌표로 투영. 카메라 변경이 반영되도록 대기 중인 트랜잭션을 먼저 내보낸다
    /// (그러지 않으면 `projectPoint` 가 이전 카메라로 계산해 검증이 헛돈다).
    private func project(_ view: InteractiveSceneView, _ p: SCNVector3) -> SCNVector3 {
        SCNTransaction.flush()
        return view.projectPoint(p)
    }

    // MARK: - 자동 단계

    func testAutoLevelFollowsTheMachine() {
        XCTAssertEqual(env(gpu: false).autoLevel, .low, "GPU 없음 → 최저")
        XCTAssertEqual(env(gpu: false, lowPowerMode: true).autoLevel, .low)
        // 평범한 기기는 "높음" = 품질 설정 도입 전과 같은 화면.
        XCTAssertEqual(env().autoLevel, .high)
        XCTAssertEqual(env(lowPowerGPU: true).autoLevel, .medium)
        XCTAssertEqual(env(lowPowerMode: true).autoLevel, .medium)
        XCTAssertEqual(env(lowPowerGPU: true, lowPowerMode: true).autoLevel, .low)
        // "최고"는 어떤 조합에서도 자동으로 고르지 않는다.
        for gpu in [true, false] { for lp in [true, false] { for mode in [true, false] {
            XCTAssertNotEqual(env(gpu: gpu, lowPowerGPU: lp, lowPowerMode: mode).autoLevel, .ultra)
        } } }
    }

    // MARK: - 저장소

    func testStoreDefaultsToAutoAndPersistsToItsOwnDefaults() {
        let store = ViewportQualityStore(defaults: defaults, environment: env())
        XCTAssertEqual(store.setting, .auto)
        XCTAssertEqual(store.resolvedLevel, .high)
        XCTAssertFalse(store.showStatistics)
        XCTAssertFalse(store.reduceWhileInteracting)

        store.setting = .low
        store.showStatistics = true
        store.reduceWhileInteracting = true
        XCTAssertEqual(store.resolvedLevel, .low)

        let reloaded = ViewportQualityStore(defaults: defaults, environment: env())
        XCTAssertEqual(reloaded.setting, .low)
        XCTAssertTrue(reloaded.showStatistics)
        XCTAssertTrue(reloaded.reduceWhileInteracting)
    }

    func testUnknownStoredValueFallsBackToAuto() {
        defaults.set("cinematic", forKey: ViewportQualityStore.settingKey)
        XCTAssertEqual(ViewportQualityStore(defaults: defaults, environment: env()).setting, .auto)
    }

    // MARK: - 프로필

    /// "높음"은 품질 설정 도입 전의 고정값과 같아야 한다 — 기존 화면이 달라지지 않는다.
    func testHighProfileMatchesTheFormerFixedValues() {
        let high = ViewportQualityProfile.profile(for: .high)
        XCTAssertEqual(high.antialiasing, .multisampling4X)
        XCTAssertEqual(high.framesPerSecond, 30)
        XCTAssertTrue(high.shadows)
        XCTAssertEqual(high.shadowMapSize, SceneStage.keyShadowMapSize.width)
        XCTAssertEqual(high.shadowSampleCount, SceneStage.keyShadowSampleCount)
        XCTAssertFalse(high.simpleShading)
        XCTAssertFalse(high.halfResolution)
    }

    func testProfilesGetCheaperAsTheLevelDrops() {
        let levels = ViewportQualityLevel.allCases.map(ViewportQualityProfile.profile(for:))
        for (lower, upper) in zip(levels, levels.dropFirst()) {
            XCTAssertLessThanOrEqual(lower.framesPerSecond, upper.framesPerSecond)
            XCTAssertLessThanOrEqual(lower.shadowMapSize, upper.shadowMapSize)
            XCTAssertLessThanOrEqual(lower.shadowSampleCount, upper.shadowSampleCount)
            XCTAssertLessThanOrEqual(lower.antialiasing.rawValue, upper.antialiasing.rawValue)
        }
        XCTAssertFalse(levels[0].shadows)
        XCTAssertTrue(levels[0].simpleShading)
    }

    // MARK: - 장면 적용

    private func keyLight(in scene: SCNScene) throws -> SCNLight {
        try XCTUnwrap(scene.rootNode.childNodes.compactMap(\.light).first { $0.castsShadow
            || ($0.type == .directional && $0.shadowColor as? NSColor == SceneStage.keyShadowColor) })
    }

    func testSceneWithoutAQualityStoreIsLeftUntouched() throws {
        // 헤드리스 스냅샷 경로 — 품질을 전혀 적용하지 않는다.
        let coord = RobotSceneCoordinator(preset: .studio)
        XCTAssertNil(coord.appliedQuality)
        let key = try keyLight(in: coord.scene)
        XCTAssertTrue(key.castsShadow)
        XCTAssertEqual(key.shadowSampleCount, SceneStage.keyShadowSampleCount)
    }

    /// 한 장면을 "낮음"으로 바꿔도 다른 장면(헤드리스 스냅샷 포함)의 음영은 그대로다.
    func testSimpleShadingStaysInsideItsOwnScene() throws {
        func models(_ c: RobotSceneCoordinator) -> Set<SCNMaterial.LightingModel> {
            var found = Set<SCNMaterial.LightingModel>()
            c.scene.rootNode.enumerateHierarchy { node, _ in
                for m in node.geometry?.materials ?? [] { found.insert(m.lightingModel) }
            }
            return found
        }
        let low = RobotSceneCoordinator(preset: .studio)
        let before = models(low)
        XCTAssertTrue(before.contains(.physicallyBased))
        low.applyQuality(.profile(for: .low))
        XCTAssertFalse(models(low).contains(.physicallyBased), "이 장면의 PBR 은 모두 Blinn 으로")

        // 그 뒤에 만든 장면도, 이미 있던 장면도 영향을 받지 않는다.
        let other = RobotSceneCoordinator(preset: .studio)
        XCTAssertEqual(models(other), before)

        low.applyQuality(.profile(for: .high))
        XCTAssertEqual(models(low), before, "되돌리면 원래 음영 그대로(원래 Blinn 이던 것은 Blinn)")
    }

    func testLowThenHighRoundTripsTheScene() throws {
        let store = ViewportQualityStore(defaults: defaults, environment: env())
        store.setting = .high
        let coord = RobotSceneCoordinator(preset: .studio, quality: store)
        let key = try keyLight(in: coord.scene)
        let ibl = coord.scene.lightingEnvironment.intensity
        XCTAssertGreaterThan(ibl, 0)
        let ambient = try XCTUnwrap(coord.scene.rootNode.childNodes
            .compactMap(\.light).first { $0.type == .ambient })
        XCTAssertEqual(ambient.intensity, 0)

        coord.applyQuality(.profile(for: .low))
        XCTAssertFalse(key.castsShadow)
        XCTAssertEqual(coord.scene.lightingEnvironment.intensity, 0)
        XCTAssertEqual(ambient.intensity, RobotSceneCoordinator.simpleShadingAmbient)

        coord.applyQuality(.profile(for: .ultra))
        XCTAssertTrue(key.castsShadow)
        XCTAssertEqual(key.shadowMapSize.width, 2048)
        XCTAssertEqual(key.shadowSampleCount, 16)

        coord.applyQuality(.profile(for: .high))
        XCTAssertTrue(key.castsShadow)
        XCTAssertEqual(key.shadowMapSize, SceneStage.keyShadowMapSize)
        XCTAssertEqual(key.shadowSampleCount, SceneStage.keyShadowSampleCount)
        XCTAssertEqual(coord.scene.lightingEnvironment.intensity, ibl, "IBL 강도가 원래대로")
        XCTAssertEqual(ambient.intensity, 0)
    }

    /// 조명 튜닝 패널이 IBL 을 절대값으로 덮어써도, "낮음"이 꺼 둔 IBL 은 꺼진 채여야 한다.
    func testTuningDoesNotTurnTheIblBackOnInLowQuality() {
        let store = ViewportQualityStore(defaults: defaults, environment: env())
        store.setting = .low
        let coord = RobotSceneCoordinator(preset: .studio, quality: store)
        XCTAssertEqual(coord.scene.lightingEnvironment.intensity, 0)
        coord.applyTuning()
        XCTAssertEqual(coord.scene.lightingEnvironment.intensity, 0)
        coord.applyQuality(.profile(for: .high))
        XCTAssertEqual(coord.scene.lightingEnvironment.intensity,
                       CGFloat(SceneTuning.shared.iblIntensity))
    }

    // MARK: - 뷰 적용 · 렌더 절약

    func testViewTakesAntialiasingAndFrameCapFromTheProfile() {
        let view = makeView(for: RobotSceneCoordinator(preset: .studio))
        for level in ViewportQualityLevel.allCases {
            let profile = ViewportQualityProfile.profile(for: level)
            view.applyQuality(profile, showStatistics: level == .low, reduceWhileInteracting: false)
            XCTAssertEqual(view.antialiasingMode, profile.antialiasing, "\(level)")
            XCTAssertEqual(view.preferredFramesPerSecond, profile.framesPerSecond, "\(level)")
            XCTAssertEqual(view.showsStatistics, level == .low)
        }
    }

    func testOccludedWindowThrottlesAndFreezesTheCamera() {
        let view = makeView(for: RobotSceneCoordinator(preset: .studio))
        view.applyQuality(.profile(for: .high), showStatistics: false, reduceWhileInteracting: false)
        settle(view)
        view.setOccluded(true)
        XCTAssertEqual(view.preferredFramesPerSecond, 1)
        view.turntableRadPerSec = 0.45
        let before = view.pointOfView!.simdWorldPosition
        settle(view, ticks: 60)
        XCTAssertEqual(view.pointOfView!.simdWorldPosition, before, "가려진 동안 카메라는 멈춘다")

        view.setOccluded(false)
        XCTAssertEqual(view.preferredFramesPerSecond, 30)
        settle(view, ticks: 60)
        XCTAssertNotEqual(view.pointOfView!.simdWorldPosition, before, "다시 보이면 이어서 돈다")
    }

    func testInteractionLowersQualityOnlyWhileInteractingAndOnlyWhenEnabled() throws {
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let coord = RobotSceneCoordinator(preset: .studio)
        coord.applyQuality(.profile(for: .high))
        let key = try keyLight(in: coord.scene)
        let view = makeView(for: coord)
        view.onInteractionReducedChange = { [weak coord] in coord?.setInteractionReduced($0) }

        // 꺼져 있으면 끌어도 그대로.
        view.applyQuality(.profile(for: .high), showStatistics: false, reduceWhileInteracting: false)
        view.mouseDown(with: try mouse(.leftMouseDown, 400, 300))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 460, 300))
        view.tickForTesting()
        XCTAssertEqual(view.antialiasingMode, .multisampling4X)
        view.mouseUp(with: try mouse(.leftMouseUp, 460, 300))
        settle(view)

        // 켜면 끄는 동안만 낮아진다.
        view.applyQuality(.profile(for: .high), showStatistics: false, reduceWhileInteracting: true)
        view.mouseDown(with: try mouse(.leftMouseDown, 400, 300))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 460, 300))
        view.tickForTesting()
        XCTAssertTrue(view.interactionReduced)
        XCTAssertEqual(view.antialiasingMode, .none)
        XCTAssertEqual(key.shadowSampleCount, 1)
        view.mouseUp(with: try mouse(.leftMouseUp, 460, 300))
        view.tickForTesting()
        XCTAssertTrue(view.interactionReduced, "관성으로 도는 동안은 낮춘 채")
        settle(view)
        XCTAssertFalse(view.interactionReduced, "멎고 잠시 뒤 복원")
        XCTAssertEqual(view.antialiasingMode, .multisampling4X)
        XCTAssertEqual(key.shadowSampleCount, SceneStage.keyShadowSampleCount)

        // 누르기만 한 클릭(관절 선택)은 품질을 낮추지 않는다.
        view.mouseDown(with: try mouse(.leftMouseDown, 400, 300))
        view.tickForTesting()
        XCTAssertFalse(view.interactionReduced)
        // 낮춘 상태에서 설정을 끄면 즉시 복원.
        view.mouseDragged(with: try mouse(.leftMouseDragged, 440, 300))
        view.tickForTesting()
        XCTAssertTrue(view.interactionReduced)
        view.applyQuality(.profile(for: .high), showStatistics: false, reduceWhileInteracting: false)
        XCTAssertFalse(view.interactionReduced)
        XCTAssertEqual(key.shadowSampleCount, SceneStage.keyShadowSampleCount)
        view.mouseUp(with: try mouse(.leftMouseUp, 400, 300))
    }

    // MARK: - 커서 기준 줌 · 직교 · 초점

    /// 커서 아래의 지점은 줌 전후에 화면의 같은 자리에 있어야 한다.
    func testZoomKeepsThePointUnderTheCursorInPlace() {
        for orthographic in [false, true] {
            let view = makeView(for: RobotSceneCoordinator(preset: .studio))
            view.orthographic = orthographic
            settle(view)
            let cam = view.pointOfView!
            // 타깃 평면 위, 화면 중심에서 벗어난 한 점.
            let world = SCNVector3(
                InteractiveSceneView.defaultTarget.x + cam.worldRight.x * 0.12 + cam.worldUp.x * 0.07,
                InteractiveSceneView.defaultTarget.y + cam.worldRight.y * 0.12 + cam.worldUp.y * 0.07,
                InteractiveSceneView.defaultTarget.z + cam.worldRight.z * 0.12 + cam.worldUp.z * 0.07)
            let before = project(view, world)
            XCTAssertGreaterThan(abs(before.x - 400), 20, "점이 화면 중심에서 벗어나 있어야 의미가 있다")

            view.zoom(by: 0.6, around: NSPoint(x: before.x, y: before.y))
            settle(view)
            let after = project(view, world)
            XCTAssertEqual(Double(after.x), Double(before.x), accuracy: 2, "ortho=\(orthographic)")
            XCTAssertEqual(Double(after.y), Double(before.y), accuracy: 2, "ortho=\(orthographic)")
        }
    }

    func testZoomOutsideTheViewOrAtTheCentreDoesNotMoveTheTarget() {
        let view = makeView(for: RobotSceneCoordinator(preset: .studio))
        settle(view)
        view.zoom(by: 0.7, around: NSPoint(x: 400, y: 300))
        view.zoom(by: 0.9, around: NSPoint(x: -50, y: 9000))
        view.zoom(by: 0.9, around: nil)
        settle(view)
        // 타깃이 그대로면 기본 타깃이 여전히 화면 한가운데에 있다.
        let centre = project(view, InteractiveSceneView.defaultTarget)
        XCTAssertEqual(Double(centre.x), 400, accuracy: 0.5)
        XCTAssertEqual(Double(centre.y), 300, accuracy: 0.5)
    }

    /// 휠 관성(손을 뗀 뒤 이어지는 줌)도 같은 커서 기준이어야 한다.
    func testWheelInertiaKeepsTheSameCursorAnchor() throws {
        let view = makeView(for: RobotSceneCoordinator(preset: .studio))
        settle(view)
        let cam = view.pointOfView!
        let t = InteractiveSceneView.defaultTarget
        let world = SCNVector3(t.x + cam.worldRight.x * 0.12, t.y + cam.worldRight.y * 0.12,
                               t.z + cam.worldRight.z * 0.12)
        let before = project(view, world)
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                                       wheelCount: 1, wheel1: -2, wheel2: 0, wheel3: 0))
        cg.location = .zero
        let event = try XCTUnwrap(NSEvent(cgEvent: cg))
        // 창이 없는 뷰라 이벤트 좌표를 쓸 수 없다 — 같은 경로를 기준점만 지정해 탄다.
        view.zoom(by: 0.8, around: NSPoint(x: before.x, y: before.y))
        view.scrollWheelInertiaForTesting(scale: 0.8, precise: event.hasPreciseScrollingDeltas)
        let atRelease = view.desiredDistanceForTesting
        settle(view)
        XCTAssertLessThan(view.desiredDistanceForTesting, atRelease, "관성이 실제로 더 당겼다")
        let after = project(view, world)
        XCTAssertEqual(Double(after.x), Double(before.x), accuracy: 2)
        XCTAssertEqual(Double(after.y), Double(before.y), accuracy: 2)
    }

    /// 직교 투영으로 바꿔도 타깃 평면의 물체는 같은 크기로 보인다.
    func testOrthographicKeepsTheApparentSizeAtTheTarget() {
        let view = makeView(for: RobotSceneCoordinator(preset: .studio))
        settle(view)
        let cam = view.pointOfView!
        let t = InteractiveSceneView.defaultTarget
        let p = SCNVector3(t.x + cam.worldUp.x * 0.1, t.y + cam.worldUp.y * 0.1, t.z + cam.worldUp.z * 0.1)
        let perspective = project(view, p).y - project(view, t).y

        view.orthographic = true
        XCTAssertEqual(cam.camera?.usesOrthographicProjection, true)
        let ortho = project(view, p).y - project(view, t).y
        XCTAssertEqual(Double(ortho), Double(perspective), accuracy: 1.5)

        view.orthographic = false
        XCTAssertEqual(cam.camera?.usesOrthographicProjection, false)
    }

    func testFocusGoesToTheSelectedJointAndOtherwiseFramesTheRobot() throws {
        let coord = RobotSceneCoordinator(preset: .studio)
        coord.applyPose(.walkReady)
        let view = makeView(for: coord)
        view.focusPointProvider = { [weak coord] in coord?.highlightedJointWorldPosition }
        settle(view)

        coord.applyHighlightPublic(.lElbow)
        let elbow = try XCTUnwrap(coord.highlightedJointWorldPosition)
        view.focusOnSelection()
        settle(view)
        // 관절이 화면 한가운데에 온다.
        let onScreen = project(view, elbow)
        XCTAssertEqual(Double(onScreen.x), 400, accuracy: 2)
        XCTAssertEqual(Double(onScreen.y), 300, accuracy: 2)
        XCTAssertEqual(Double(view.desiredDistanceForTesting),
                       Double(InteractiveSceneView.jointFocusDistance), accuracy: 1e-6)

        coord.applyHighlightPublic(nil)
        view.focusOnSelection()
        settle(view)
        let centre = project(view, InteractiveSceneView.defaultTarget)
        XCTAssertEqual(Double(centre.x), 400, accuracy: 2)
        XCTAssertEqual(Double(centre.y), 300, accuracy: 2)
        XCTAssertGreaterThan(view.desiredDistanceForTesting, InteractiveSceneView.jointFocusDistance)
    }

    // MARK: - 클릭 선택

    func testClickWithoutDragReportsThePointAndADragDoesNot() throws {
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let view = makeView(for: RobotSceneCoordinator(preset: .studio))
        var clicks: [CGPoint] = []
        view.onClickWithoutDrag = { clicks.append($0) }

        view.mouseDown(with: try mouse(.leftMouseDown, 200, 150))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 201, 151))
        view.mouseUp(with: try mouse(.leftMouseUp, 201, 151))
        XCTAssertEqual(clicks.count, 1, "1pt 흔들림은 클릭")

        view.mouseDown(with: try mouse(.leftMouseDown, 200, 150))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 230, 150))
        view.mouseUp(with: try mouse(.leftMouseUp, 230, 150))
        XCTAssertEqual(clicks.count, 1, "끌면 클릭이 아니다")

        // 스페이스(이동)·우클릭은 클릭 선택을 내지 않는다.
        view.isSpaceHeld = { true }
        view.mouseDown(with: try mouse(.leftMouseDown, 200, 150))
        view.mouseUp(with: try mouse(.leftMouseUp, 200, 150))
        view.rightMouseDown(with: try mouse(.rightMouseDown, 200, 150))
        view.rightMouseUp(with: try mouse(.rightMouseUp, 200, 150))
        XCTAssertEqual(clicks.count, 1)
    }

    func testEveryJointAnchorAndItsDescendantsMapBackToThatJoint() throws {
        let coord = RobotSceneCoordinator(preset: .studio)
        let rig: RigSkeleton = try XCTUnwrap(coord.testRig)
        var checked = 0
        for joint in JointID.allCases {
            guard let anchor = rig.jointAnchor(joint) else { continue }
            XCTAssertEqual(coord.jointOwning(anchor, in: rig), joint)
            // 그 관절에 직접 달린 mesh(다른 관절 anchor 가 아닌 자식)도 같은 관절.
            let anchors = Set(JointID.allCases.compactMap { rig.jointAnchor($0) }.map(ObjectIdentifier.init))
            for child in anchor.childNodes where !anchors.contains(ObjectIdentifier(child)) {
                XCTAssertEqual(coord.jointOwning(child, in: rig), joint, "\(joint)")
            }
            checked += 1
        }
        XCTAssertGreaterThan(checked, 10)
        XCTAssertNil(coord.jointOwning(rig.rootNode, in: rig))
        XCTAssertNil(coord.jointOwning(SCNNode(), in: rig), "rig 밖의 노드")
    }

    /// 화면에서 실제로 찍어 본다 — 관절에 달린 mesh 를 누르면 그 관절이, 빈 곳은 nil.
    /// (테스트 환경에서는 STL 이 로드되지 않으므로 팔꿈치 anchor 에 상자를 달아 찍는다.)
    func testPickingAMeshOnScreenReturnsItsJoint() throws {
        let coord = RobotSceneCoordinator(preset: .studio)
        coord.applyPose(.walkReady)
        let view = makeView(for: coord)
        let rig: RigSkeleton = try XCTUnwrap(coord.testRig)
        let anchor = try XCTUnwrap(rig.jointAnchor(.lElbow))
        let box = SCNNode(geometry: SCNBox(width: 0.04, height: 0.04, length: 0.04, chamferRadius: 0))
        anchor.addChildNode(box)
        let p = project(view, box.worldPosition)
        XCTAssertEqual(coord.joint(at: CGPoint(x: p.x, y: p.y), in: view), .lElbow)
        XCTAssertNil(coord.joint(at: CGPoint(x: 3, y: 597), in: view), "빈 곳")
    }

    // MARK: - 시점 저장

    func testCameraIsSavedOnceItSettlesAndRestoredInANewView() throws {
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let key = "camera.test"
        let first = makeView(for: RobotSceneCoordinator(preset: .studio))
        first.enableCameraPersistence(defaults: defaults, key: key)
        settle(first)
        first.mouseDown(with: try mouse(.leftMouseDown, 400, 300))
        first.mouseDragged(with: try mouse(.leftMouseDragged, 520, 340))
        let whileDragging = defaults.array(forKey: key) as? [Double]
        for _ in 0..<30 { first.tickForTesting() }
        XCTAssertEqual(defaults.array(forKey: key) as? [Double], whileDragging,
                       "끄는 중에는 저장하지 않는다")
        first.mouseUp(with: try mouse(.leftMouseUp, 520, 340))
        first.zoom(by: 0.7, around: nil)
        settle(first)
        XCTAssertTrue(first.isFullyIdle)
        let saved = try XCTUnwrap(defaults.array(forKey: key) as? [Double])
        XCTAssertEqual(saved.count, 7)
        XCTAssertEqual(saved[0], Double(first.currentAzimuth), accuracy: 1e-9)

        let second = makeView(for: RobotSceneCoordinator(preset: .studio))
        second.enableCameraPersistence(defaults: defaults, key: key)
        XCTAssertEqual(Double(second.currentAzimuth), Double(first.currentAzimuth), accuracy: 1e-9)
        XCTAssertEqual(Double(second.currentElevation), Double(first.currentElevation), accuracy: 1e-9)
        XCTAssertEqual(Double(second.desiredDistanceForTesting),
                       Double(first.desiredDistanceForTesting), accuracy: 1e-9)
        // 사용자가 줌을 정했으므로 창 폭에 따른 자동 거리가 덮어쓰지 않는다.
        settle(second)
        XCTAssertEqual(Double(second.desiredDistanceForTesting),
                       Double(first.desiredDistanceForTesting), accuracy: 1e-9)
    }

    func testCorruptSavedCameraIsIgnored() {
        for bad: [Any] in [[1.0, 2.0], [1.0, 2.0, 3.0, 4.0, 5.0, 6.0, Double.nan],
                           ["a", "b", "c", "d", "e", "f", "g"]] {
            defaults.set(bad, forKey: "camera.bad")
            let view = makeView(for: RobotSceneCoordinator(preset: .studio))
            view.enableCameraPersistence(defaults: defaults, key: "camera.bad")
            XCTAssertEqual(view.currentAzimuth, InteractiveSceneView.defaultAzimuth)
        }
        // 범위를 벗어난 값은 한계로 잘린다.
        defaults.set([0.5, 99.0, 9999.0, 0.0, 0.2, 0.0, 1.0], forKey: "camera.bad")
        let view = makeView(for: RobotSceneCoordinator(preset: .studio))
        view.enableCameraPersistence(defaults: defaults, key: "camera.bad")
        XCTAssertLessThan(view.currentElevation, .pi / 2)
        XCTAssertEqual(view.desiredDistanceForTesting, view.maxDistance)
    }

    /// 탭 전환처럼 뷰가 창에서 떨어지면, 관성이 끝나기 전이라도 시점을 저장한다.
    func testCameraIsFlushedWhenTheViewLeavesItsWindow() {
        let view = makeView(for: RobotSceneCoordinator(preset: .studio))
        view.enableCameraPersistence(defaults: defaults, key: "camera.flush")
        settle(view)
        view.zoom(by: 0.6, around: nil)
        XCTAssertNotEqual((defaults.array(forKey: "camera.flush") as? [Double])?[2],
                          Double(view.desiredDistanceForTesting))
        view.viewWillMove(toWindow: nil)
        XCTAssertEqual((defaults.array(forKey: "camera.flush") as? [Double])?[2],
                       Double(view.desiredDistanceForTesting))
    }

    /// 좌 드래그 도중 다른 버튼을 눌렀다 떼도 좌 드래그가 "클릭"으로 바뀌지 않는다.
    func testAnotherButtonDuringADragDoesNotTurnItIntoAClick() throws {
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let view = makeView(for: RobotSceneCoordinator(preset: .studio))
        var clicks = 0
        view.onClickWithoutDrag = { _ in clicks += 1 }
        view.mouseDown(with: try mouse(.leftMouseDown, 200, 150))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 260, 150))
        view.rightMouseDown(with: try mouse(.rightMouseDown, 260, 150))
        view.rightMouseUp(with: try mouse(.rightMouseUp, 260, 150))
        view.mouseUp(with: try mouse(.leftMouseUp, 260, 150))
        XCTAssertEqual(clicks, 0)
        // 그리고 드래그 상태가 남지 않는다.
        settle(view)
        XCTAssertTrue(view.isFullyIdle)
    }
}
