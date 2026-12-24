import SceneKit
import XCTest
import simd
@testable import DarwinForgeUI

/// **W4 (2026-06-12)** — `InteractiveSceneView` idle 계약 + 전환 플래그 가드.
///
/// 핵심 회귀 방지:
/// ① 턴테이블이 켜지면 `isFullyIdle` 가 반드시 false (idle skip 과 충돌하면 회전이 멈춤).
/// ② 프로그램적 프리셋 전환 중에도 false (lerp 이 진행되어야 함).
/// ③ 기본 정지 상태에서는 true (idle CPU 계약 보존).
@MainActor
final class InteractiveSceneBehaviorTests: XCTestCase {

    private func makeView() -> InteractiveSceneView {
        let v = InteractiveSceneView(frame: .zero)
        // 카메라 노드 부여(applyCamera/DOF 가 pointOfView 를 요구).
        let camNode = SCNNode()
        camNode.camera = SCNCamera()
        let scene = SCNScene()
        scene.rootNode.addChildNode(camNode)
        v.scene = scene
        v.pointOfView = camNode
        return v
    }

    func testFreshViewIsIdle() {
        let v = makeView()
        XCTAssertTrue(v.isFullyIdle, "정지 상태 신규 view 는 idle 이어야 함")
    }

    func testTurntableBreaksIdle() {
        let v = makeView()
        XCTAssertTrue(v.isFullyIdle)
        v.turntableRadPerSec = 0.45
        XCTAssertFalse(v.isFullyIdle, "턴테이블 켜짐 → 절대 idle 아님(회전 tick 필요)")
        v.turntableRadPerSec = 0
        XCTAssertTrue(v.isFullyIdle, "턴테이블 끄면 다시 idle 복귀")
    }

    func testProgrammaticTransitionBreaksIdle() {
        let v = makeView()
        XCTAssertTrue(v.isFullyIdle)
        v.goToFace(.back)   // ease 전환 시작 → isTransitioning = true
        XCTAssertFalse(v.isFullyIdle, "프리셋 전환 중에는 idle 이 아니어야 함")
    }

    func testInstantTransitionStaysIdle() {
        let v = makeView()
        // instant 경로(롤백용)는 즉시 도달 → 전환 플래그 미설정 → idle 유지.
        v.transitionTo(azimuth: InteractiveSceneView.defaultAzimuth + 0.5,
                       elevation: InteractiveSceneView.defaultElevation,
                       instant: true)
        XCTAssertTrue(v.isFullyIdle, "instant 전환은 1프레임 도달 → idle 유지")
    }

    func testDepthOfFieldTogglesCameraFlag() {
        let v = makeView()
        XCTAssertEqual(v.pointOfView?.camera?.wantsDepthOfField, false)
        v.depthOfFieldEnabled = true
        XCTAssertEqual(v.pointOfView?.camera?.wantsDepthOfField, true)
        XCTAssertEqual(v.pointOfView?.camera?.fStop ?? 0, 5.6, accuracy: 1e-6)
        v.depthOfFieldEnabled = false
        XCTAssertEqual(v.pointOfView?.camera?.wantsDepthOfField, false)
    }

    // MARK: - 입력 (줌 방향 · 이동 모드)

    private func wheelEvent(deltaY: Int32) throws -> NSEvent {
        let cg = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                                       wheelCount: 1, wheel1: deltaY, wheel2: 0, wheel3: 0))
        return try XCTUnwrap(NSEvent(cgEvent: cg))
    }

    private func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    /// 휠 줌은 스크롤한 방향으로만 움직인다 — 관성이 반대로 튀지 않는다.
    /// (종전: 한 칸에 8% 멀어졌다가 관성으로 23% 가까워졌다.)
    func testWheelZoomInertiaKeepsTheScrollDirection() throws {
        for delta in [Int32(1), -1, 3, -3] {
            let v = makeView()
            let start = v.desiredDistanceForTesting
            let event = try wheelEvent(deltaY: delta)
            XCTAssertFalse(event.hasPreciseScrollingDeltas)
            v.scrollWheel(with: event)
            let afterEvent = v.desiredDistanceForTesting
            XCTAssertNotEqual(afterEvent, start, "delta \(delta): 스크롤이 거리를 바꿔야 함")
            let outward = afterEvent > start
            for _ in 0..<240 { v.tickForTesting() }
            let settled = v.desiredDistanceForTesting
            if outward {
                XCTAssertGreaterThanOrEqual(settled, afterEvent, "delta \(delta): 관성이 되돌아가면 안 됨")
            } else {
                XCTAssertLessThanOrEqual(settled, afterEvent, "delta \(delta): 관성이 되돌아가면 안 됨")
            }
            // 관성은 "조금 더"일 뿐 — 한 번 스크롤한 양의 두 배를 넘지 않는다.
            XCTAssertLessThan(abs(log(settled / afterEvent)), abs(log(afterEvent / start)) * 2 + 1e-9,
                              "delta \(delta): 관성이 과함")
            XCTAssertTrue(v.isFullyIdle, "delta \(delta): 관성이 끝나면 idle 로 돌아와야 함")
        }
    }

    /// 빈 곳 좌클릭 드래그 = 회전(타깃 고정), 스페이스+드래그·우클릭 드래그 = 이동(타깃 이동).
    func testDragModeIsDecidedAtMouseDown() throws {
        func cameraPosition(_ v: InteractiveSceneView) -> SCNVector3 { v.pointOfView!.position }
        func distanceToDefaultTarget(_ v: InteractiveSceneView) -> CGFloat {
            let p = cameraPosition(v), t = InteractiveSceneView.defaultTarget
            return sqrt(pow(p.x - t.x, 2) + pow(p.y - t.y, 2) + pow(p.z - t.z, 2))
        }
        func drag(_ v: InteractiveSceneView, right: Bool) throws {
            if right {
                v.rightMouseDown(with: try mouse(.rightMouseDown, 100, 100))
                v.rightMouseDragged(with: try mouse(.rightMouseDragged, 160, 130))
                v.rightMouseUp(with: try mouse(.rightMouseUp, 160, 130))
            } else {
                v.mouseDown(with: try mouse(.leftMouseDown, 100, 100))
                v.mouseDragged(with: try mouse(.leftMouseDragged, 160, 130))
                v.mouseUp(with: try mouse(.leftMouseUp, 160, 130))
            }
            for _ in 0..<240 { v.tickForTesting() }
        }

        // 회전: 카메라는 움직이지만 타깃까지 거리는 그대로.
        let orbit = makeView()
        orbit.setFrameSize(NSSize(width: 800, height: 600))
        orbit.applyCamera()
        orbit.isSpaceHeld = { false }
        let orbitStartDistance = distanceToDefaultTarget(orbit)
        let orbitStart = cameraPosition(orbit)
        try drag(orbit, right: false)
        XCTAssertNotEqual(cameraPosition(orbit).x, orbitStart.x)
        for _ in 0..<240 { orbit.tickForTesting() }
        XCTAssertEqual(distanceToDefaultTarget(orbit), orbitStartDistance, accuracy: 0.05,
                       "회전은 타깃을 옮기지 않는다")

        // 스페이스+드래그, 우클릭 드래그: 타깃이 옮겨져 기본 타깃까지 거리가 달라진다.
        for right in [false, true] {
            let pan = makeView()
            pan.setFrameSize(NSSize(width: 800, height: 600))
            pan.applyCamera()
            pan.isSpaceHeld = { !right }
            // 이동은 카메라 방향을 바꾸지 않는다 — 시선 벡터가 그대로다.
            let before = pan.pointOfView!.simdWorldFront
            try drag(pan, right: right)
            let after = pan.pointOfView!.simdWorldFront
            XCTAssertEqual(simd_distance(before, after), 0, accuracy: 1e-3,
                           "right=\(right): 이동은 시선 방향을 바꾸지 않는다")
            XCTAssertGreaterThan(simd_distance(pan.pointOfView!.simdWorldPosition,
                                               orbit.pointOfView!.simdWorldPosition), 0)
        }
    }

    /// 드래그가 끝나면 다음 드래그는 다시 스페이스 상태를 묻는다 — 이동 모드가 굳지 않는다.
    func testPanModeDoesNotStickAfterTheDragEnds() throws {
        let v = makeView()
        v.setFrameSize(NSSize(width: 800, height: 600))
        v.applyCamera()
        var held = true
        v.isSpaceHeld = { held }
        v.mouseDown(with: try mouse(.leftMouseDown, 100, 100))
        v.mouseDragged(with: try mouse(.leftMouseDragged, 150, 100))
        v.mouseUp(with: try mouse(.leftMouseUp, 150, 100))
        for _ in 0..<240 { v.tickForTesting() }
        let frontAfterPan = v.pointOfView!.simdWorldFront

        held = false
        v.mouseDown(with: try mouse(.leftMouseDown, 100, 100))
        v.mouseDragged(with: try mouse(.leftMouseDragged, 200, 100))
        v.mouseUp(with: try mouse(.leftMouseUp, 200, 100))
        for _ in 0..<240 { v.tickForTesting() }
        XCTAssertGreaterThan(simd_distance(frontAfterPan, v.pointOfView!.simdWorldFront), 0.01,
                             "스페이스를 뗀 뒤의 드래그는 회전이어야 한다")
    }
}
