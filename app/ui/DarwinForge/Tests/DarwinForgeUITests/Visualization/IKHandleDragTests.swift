import ForgeCore
import SceneKit
import XCTest
import simd
@testable import DarwinForgeUI

/// 뷰포트 IK 핸들 — 표시 조건, 드래그 → 자세 편집, 미러, 발 고정, 바닥 접지.
final class IKHandleDragTests: XCTestCase {

    private let loaded = RobotModelRigTests.loaded

    /// 자세 편집 콜백을 기록하는 코디네이터.
    private final class Recorder {
        var edits: [(pose: RobotPose, phase: PoseEditPhase)] = []
    }

    private func makeCoordinator(overlays: RobotOverlaySet = [.ikHandles],
                                 pose: RobotPose = .walkReady,
                                 editable: Bool = true)
        -> (RobotSceneCoordinator, Recorder) {
        let coord = RobotSceneCoordinator(preset: .studio, model: loaded)
        let rec = Recorder()
        if editable { coord.onPoseEdit = { p, phase in rec.edits.append((p, phase)) } }
        coord.applyOverlays(overlays, data: nil)
        coord.applyPose(pose)
        return (coord, rec)
    }

    private func v(_ p: SCNVector3) -> SIMD3<Double> { SIMD3(Double(p.x), Double(p.y), Double(p.z)) }
    private func scn(_ p: SIMD3<Double>) -> SCNVector3 { SCNVector3(p.x, p.y, p.z) }

    // MARK: - 표시 조건

    func testHandlesAppearOnlyWhenEnabledAndEditable() {
        let (off, _) = makeCoordinator(overlays: [])
        XCTAssertFalse(off.ikHandlesActive)
        XCTAssertNil(off.ikHandleWorldPosition(.limb(.leftArm)))

        // 자세 편집 콜백이 없는 화면(워크랩 등)에서는 토글이 켜져도 핸들이 없다.
        let (readOnly, _) = makeCoordinator(editable: false)
        XCTAssertFalse(readOnly.ikHandlesActive)
        XCTAssertFalse(readOnly.beginHandleDrag(.limb(.leftArm)))

        let (on, _) = makeCoordinator()
        XCTAssertTrue(on.ikHandlesActive)
        for limb in Limb.allCases { XCTAssertNotNil(on.ikHandleWorldPosition(.limb(limb)), "\(limb)") }
        XCTAssertNil(on.ikHandleWorldPosition(.pelvis), "골반 핸들은 발 고정에서만")
    }

    func testFootLockSwapsFootHandlesForThePelvisHandle() {
        let (coord, _) = makeCoordinator(overlays: [.ikHandles, .footLock])
        XCTAssertNotNil(coord.ikHandleWorldPosition(.pelvis))
        XCTAssertNotNil(coord.ikHandleWorldPosition(.limb(.leftArm)))
        XCTAssertNil(coord.ikHandleWorldPosition(.limb(.leftLeg)))
        XCTAssertFalse(coord.beginHandleDrag(.limb(.rightLeg)), "고정된 발은 끌 수 없다")
        // 발 고정만 켜고 IK 핸들을 끄면 아무 효과 없음.
        let (lockOnly, _) = makeCoordinator(overlays: [.footLock])
        XCTAssertFalse(lockOnly.ikHandlesActive)
    }

    func testHandleSitsOnTheEffector() throws {
        let (coord, _) = makeCoordinator()
        let ik = LimbIK(model: loaded.model, shapes: loaded.shapes)
        let rig = try MeshRig(model: loaded)
        rig.apply(pose: .walkReady)
        for limb in Limb.allCases {
            let local = ik.effectorPosition(pose: .walkReady, limb: limb)
            let expected = v(try XCTUnwrap(rig.modelFrameNode).convertPosition(scn(local), to: nil))
            let actual = v(try XCTUnwrap(coord.ikHandleWorldPosition(.limb(limb))))
            XCTAssertLessThan(simd_length(expected - actual), 1e-6, "\(limb)")
        }
    }

    // MARK: - 드래그 → 자세

    func testDraggingAHandMovesOnlyThatArmAndReportsPhases() throws {
        let (coord, rec) = makeCoordinator()
        let start = v(try XCTUnwrap(coord.ikHandleWorldPosition(.limb(.leftArm))))
        XCTAssertTrue(coord.beginHandleDrag(.limb(.leftArm)))

        let target = start + SIMD3(0.0, 0.03, -0.03)     // 위로 3 cm, 앞으로 3 cm
        coord.moveHandleDrag(toWorld: scn(target))
        let edited = try XCTUnwrap(rec.edits.last)
        XCTAssertEqual(edited.phase, .changed)
        for j in JointID.allCases where !Limb.leftArm.joints.contains(j) {
            XCTAssertEqual(edited.pose.raw(j), RobotPose.walkReady.raw(j), "\(j)")
        }
        XCTAssertNotEqual(Limb.leftArm.joints.map { edited.pose.raw($0) },
                          Limb.leftArm.joints.map { RobotPose.walkReady.raw($0) })
        // 핸들이 목표로 따라왔다.
        let now = v(try XCTUnwrap(coord.ikHandleWorldPosition(.limb(.leftArm))))
        XCTAssertLessThan(simd_length(now - target), 0.006)
        XCTAssertLessThan(simd_length(now - target), simd_length(start - target))

        coord.endHandleDrag()
        let final = try XCTUnwrap(rec.edits.last)
        XCTAssertEqual(final.phase, .ended)
        XCTAssertEqual(final.pose, edited.pose)
        XCTAssertEqual(rec.edits.filter { $0.phase == .ended }.count, 1)
        // 끝난 뒤의 move 는 무시.
        let count = rec.edits.count
        coord.moveHandleDrag(toWorld: scn(start))
        XCTAssertEqual(rec.edits.count, count)
    }

    func testMirrorDragMovesTheOtherSideSymmetrically() throws {
        let (coord, rec) = makeCoordinator()
        coord.ikMirror = true
        let start = v(try XCTUnwrap(coord.ikHandleWorldPosition(.limb(.leftArm))))
        coord.beginHandleDrag(.limb(.leftArm))
        coord.moveHandleDrag(toWorld: scn(start + SIMD3(0, 0.04, 0)))
        let pose = try XCTUnwrap(rec.edits.last).pose
        for j in Limb.leftArm.joints {
            let sign = j.mirrorSignFlip ? -1.0 : 1.0
            XCTAssertEqual(pose.degrees(j.mirrored), pose.degrees(j) * sign, accuracy: 0.2, "\(j)")
        }
        // scene 에서 좌우는 X — 두 손 핸들이 x 대칭.
        let l = v(try XCTUnwrap(coord.ikHandleWorldPosition(.limb(.leftArm))))
        let r = v(try XCTUnwrap(coord.ikHandleWorldPosition(.limb(.rightArm))))
        XCTAssertEqual(l.x, -r.x, accuracy: 0.004)
        XCTAssertEqual(l.y, r.y, accuracy: 0.004)
    }

    func testDraggingAFootKeepsTheSoleOrientationAndTheOtherLeg() throws {
        let (coord, rec) = makeCoordinator()
        let start = v(try XCTUnwrap(coord.ikHandleWorldPosition(.limb(.rightLeg))))
        coord.beginHandleDrag(.limb(.rightLeg))
        coord.moveHandleDrag(toWorld: scn(start + SIMD3(0, 0.03, 0)))   // 발을 3 cm 든다
        let pose = try XCTUnwrap(rec.edits.last).pose
        for j in Limb.leftLeg.joints { XCTAssertEqual(pose.raw(j), RobotPose.walkReady.raw(j)) }
        let ik = LimbIK(model: loaded.model, shapes: loaded.shapes)
        func up(_ p: RobotPose) -> SIMD3<Double> {
            let t = ik.effectorTransform(pose: p, limb: .rightLeg)
            return simd_normalize(SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z))
        }
        let tilt = acos(max(-1, min(1, simd_dot(up(.walkReady), up(pose))))) * 180 / .pi
        XCTAssertLessThan(tilt, 2.5)
        // 든 발이 실제로 올라갔다 (다른 발이 바닥을 지킨다).
        let now = v(try XCTUnwrap(coord.ikHandleWorldPosition(.limb(.rightLeg))))
        XCTAssertGreaterThan(now.y - start.y, 0.02)
    }

    // MARK: - 화면 좌표 경로 (hitTest → unproject)

    /// 창 없이 만든 실제 `InteractiveSceneView` — 코디네이터의 scene·카메라를 그대로 쓴다.
    private func makeView(for coord: RobotSceneCoordinator) -> InteractiveSceneView {
        let view = InteractiveSceneView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        view.scene = coord.scene
        view.pointOfView = coord.cameraNode
        view.dragInterceptor = coord
        return view
    }

    func testScreenPointOnAHandleStartsADragAndEmptySpaceDoesNot() throws {
        let (coord, rec) = makeCoordinator()
        let view = makeView(for: coord)
        let world = try XCTUnwrap(coord.ikHandleWorldPosition(.limb(.leftArm)))
        let screen = view.projectPoint(world)
        let onHandle = CGPoint(x: screen.x, y: screen.y)

        XCTAssertEqual(coord.ikHandle(at: onHandle, in: view), .limb(.leftArm))
        XCTAssertNil(coord.ikHandle(at: CGPoint(x: 5, y: 5), in: view), "빈 곳은 카메라 몫")
        XCTAssertFalse(coord.beginSceneDrag(at: CGPoint(x: 5, y: 5), in: view))

        XCTAssertTrue(coord.beginSceneDrag(at: onHandle, in: view))
        // 화면에서 위로 60 pt — 손이 실제로 올라가야 한다.
        coord.continueSceneDrag(to: CGPoint(x: onHandle.x, y: onHandle.y + 60), in: view)
        let moved = try XCTUnwrap(coord.ikHandleWorldPosition(.limb(.leftArm)))
        XCTAssertGreaterThan(Double(moved.y - world.y), 0.01, "손이 \(moved.y - world.y) m 올라감")
        XCTAssertEqual(rec.edits.last?.phase, .changed)
        // 핸들이 커서를 따라왔다 (화면 좌표 기준 수 pt 이내).
        let after = view.projectPoint(moved)
        XCTAssertEqual(Double(after.y), Double(onHandle.y + 60), accuracy: 12)
        XCTAssertEqual(Double(after.x), Double(onHandle.x), accuracy: 12)

        coord.endSceneDrag()
        XCTAssertEqual(rec.edits.last?.phase, .ended)
    }

    /// 핸들을 눌렀다 떼기만 하면 아무 편집도 알리지 않는다 — `.ended` 는 실시간 반영이
    /// 켜져 있으면 로봇 전송으로 이어지므로, 바뀐 게 없는데 나가면 안 된다.
    func testClickingAHandleWithoutDraggingReportsNoEdit() throws {
        let (coord, rec) = makeCoordinator()
        let view = makeView(for: coord)
        let world = try XCTUnwrap(coord.ikHandleWorldPosition(.limb(.leftArm)))
        let p = view.projectPoint(world)
        XCTAssertTrue(coord.beginSceneDrag(at: CGPoint(x: p.x, y: p.y), in: view))
        coord.endSceneDrag()
        XCTAssertTrue(rec.edits.isEmpty, "클릭만으로 \(rec.edits.count)건의 편집이 나감")
    }

    func testHandleBehindTheRobotCanStillBePicked() throws {
        // 로봇 반대편(가려진 쪽) 손 핸들도 집혀야 한다 — 깊이 테스트를 끈 이유.
        let (coord, _) = makeCoordinator()
        let view = makeView(for: coord)
        for limb in Limb.allCases {
            let world = try XCTUnwrap(coord.ikHandleWorldPosition(.limb(limb)))
            let p = view.projectPoint(world)
            XCTAssertEqual(coord.ikHandle(at: CGPoint(x: p.x, y: p.y), in: view), .limb(limb), "\(limb)")
        }
    }

    func testMouseEventsOnAHandleDoNotOrbitTheCamera() throws {
        let (coord, rec) = makeCoordinator()
        let view = makeView(for: coord)
        let world = try XCTUnwrap(coord.ikHandleWorldPosition(.limb(.rightArm)))
        let p = view.projectPoint(world)
        func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let cameraBefore = coord.cameraNode.simdWorldTransform
        view.mouseDown(with: try event(.leftMouseDown, p.x, p.y))
        view.mouseDragged(with: try event(.leftMouseDragged, p.x + 30, p.y + 40))
        view.mouseUp(with: try event(.leftMouseUp, p.x + 30, p.y + 40))
        XCTAssertEqual(rec.edits.last?.phase, .ended, "핸들 드래그로 처리돼야 함")
        XCTAssertTrue(rec.edits.contains { $0.phase == .changed })
        let cameraAfter = coord.cameraNode.simdWorldTransform
        XCTAssertEqual(cameraBefore, cameraAfter, "핸들을 끄는 동안 카메라는 움직이지 않는다")
    }

    // MARK: - 발 고정 + 골반

    func testPelvisDragMovesTheBodyWhileFeetStayPlanted() throws {
        let (coord, rec) = makeCoordinator(overlays: [.ikHandles, .footLock])
        let rig = try XCTUnwrap(coord.testRig)
        let lBefore = v(try XCTUnwrap(rig.footNode(.left)).worldPosition)
        let rBefore = v(try XCTUnwrap(rig.footNode(.right)).worldPosition)
        let pelvis = v(try XCTUnwrap(coord.ikHandleWorldPosition(.pelvis)))

        XCTAssertTrue(coord.beginHandleDrag(.pelvis))
        let target = pelvis + SIMD3(0.012, -0.02, 0)        // 옆으로 1.2 cm, 아래로 2 cm
        coord.moveHandleDrag(toWorld: scn(target))
        let pose = try XCTUnwrap(rec.edits.last).pose
        XCTAssertNotEqual(pose, .walkReady)
        // 팔·머리는 그대로, 다리만 풀린다.
        for j in JointID.allCases where !(Limb.leftLeg.joints + Limb.rightLeg.joints).contains(j) {
            XCTAssertEqual(pose.raw(j), RobotPose.walkReady.raw(j), "\(j)")
        }
        // 두 발은 제자리.
        let lAfter = v(try XCTUnwrap(rig.footNode(.left)).worldPosition)
        let rAfter = v(try XCTUnwrap(rig.footNode(.right)).worldPosition)
        XCTAssertLessThan(simd_length(lAfter - lBefore), 0.004, "왼발 \(lAfter - lBefore)")
        XCTAssertLessThan(simd_length(rAfter - rBefore), 0.004, "오른발 \(rAfter - rBefore)")
        // 몸통(골반 핸들)이 목표로 움직였다.
        let now = v(try XCTUnwrap(coord.ikHandleWorldPosition(.pelvis)))
        XCTAssertLessThan(simd_length(now - target), 0.006, "골반 \(now) 목표 \(target)")

        // 다리 길이를 넘는 위치는 무시 — 발이 떨어지는 자세를 만들지 않는다.
        let edits = rec.edits.count
        coord.moveHandleDrag(toWorld: scn(pelvis + SIMD3(0, 0.30, 0)))
        XCTAssertEqual(rec.edits.count, edits)
        coord.endHandleDrag()
        XCTAssertEqual(rec.edits.last?.phase, .ended)
        XCTAssertEqual(rec.edits.last?.pose, pose)
    }

    // MARK: - 바닥 접지

    private func lowestSole(_ rig: MeshRig) throws -> Double {
        var lowest = Double.infinity
        for (side, link) in [(FootSide.left, "l_ank_roll_link"), (.right, "r_ank_roll_link")] {
            let box = try XCTUnwrap(loaded.shapes[link]?.box)
            let node = try XCTUnwrap(rig.footNode(side))
            let ax = [box.axes.columns.0, box.axes.columns.1, box.axes.columns.2]
            for sx in [-1.0, 1.0] { for sy in [-1.0, 1.0] { for sz in [-1.0, 1.0] {
                let c = box.center + ax[0] * (sx * box.halfExtents.x)
                    + ax[1] * (sy * box.halfExtents.y) + ax[2] * (sz * box.halfExtents.z)
                lowest = min(lowest, Double(node.convertPosition(scn(c), to: nil).y))
            } } }
        }
        return lowest
    }

    func testLowestSoleTouchesTheFloorInEveryPose() throws {
        let rig = try MeshRig(model: loaded)
        let crouch = RobotPose.walkReady
            .with(.rHipPitch, raw: 1400).with(.lHipPitch, raw: 2696)
            .with(.rKnee, raw: 3100).with(.lKnee, raw: 996)
        let oneLeg = RobotPose.walkReady.with(.rKnee, raw: 3200).with(.rHipPitch, raw: 1300)
        for (name, pose) in [("center", RobotPose.center), ("walkReady", .walkReady),
                             ("crouch", crouch), ("oneLeg", oneLeg)] {
            rig.apply(pose: pose)
            XCTAssertEqual(try lowestSole(rig), 0, accuracy: 1e-6, name)
        }
        // 접지를 끄면 종전 고정 높이.
        rig.groundsFeet = false
        XCTAssertEqual(Double(rig.rootNode.position.y), Double(MeshRig.defaultRootHeight), accuracy: 1e-6)
        rig.groundsFeet = true
        XCTAssertEqual(try lowestSole(rig), 0, accuracy: 1e-6)
    }

    func testPlantedFeetKeepTheirPlaceWhenThePoseChanges() throws {
        let rig = try MeshRig(model: loaded)
        rig.apply(pose: .walkReady)
        func mid() throws -> SIMD3<Double> {
            (v(try XCTUnwrap(rig.footNode(.left)).worldPosition)
                + v(try XCTUnwrap(rig.footNode(.right)).worldPosition)) / 2
        }
        rig.setFeetPlanted(true)
        let before = try mid()
        // 골반을 앞으로 숙이면(고관절 pitch) 몸통 고정 리그에선 발이 뒤로 간다 — 고정 중엔 발이 그대로.
        rig.apply(pose: RobotPose.walkReady.with(.rHipPitch, raw: 1400).with(.lHipPitch, raw: 2696))
        let after = try mid()
        XCTAssertEqual(after.x, before.x, accuracy: 1e-6)
        XCTAssertEqual(after.z, before.z, accuracy: 1e-6)
        XCTAssertNotEqual(Double(rig.rootNode.position.z), 0, accuracy: 1e-4, "몸통이 대신 움직였어야 함")
        // 풀면 몸통이 중앙으로.
        rig.setFeetPlanted(false)
        XCTAssertEqual(Double(rig.rootNode.position.x), 0, accuracy: 1e-9)
        XCTAssertEqual(Double(rig.rootNode.position.z), 0, accuracy: 1e-9)
    }
}
