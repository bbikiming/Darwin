import XCTest
import simd
@testable import ForgeCore

/// 팔다리 IK — 실제 OP2 URDF 로 검증.
final class InverseKinematicsTests: XCTestCase {

    static let model = RobotModelTests.model
    static let ik = LimbIK(model: RobotModelTests.model, shapes: RobotModelTests.shapes)

    private func footUp(_ pose: RobotPose, _ limb: Limb) -> SIMD3<Double> {
        let t = Self.ik.effectorTransform(pose: pose, limb: limb)
        return simd_normalize(SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z))
    }

    private func assertWithinLimits(_ pose: RobotPose, file: StaticString = #filePath, line: UInt = #line) {
        for j in JointID.allCases {
            XCTAssertTrue(j.rawLimits.contains(pose.raw(j)), "\(j) raw \(pose.raw(j))", file: file, line: line)
        }
    }

    func testLinearSolver() throws {
        let x = try XCTUnwrap(IKSolver.solveLinear([[2, 1], [1, 3]], [3, 5]))
        XCTAssertEqual(x[0], 0.8, accuracy: 1e-12)
        XCTAssertEqual(x[1], 1.4, accuracy: 1e-12)
        XCTAssertNil(IKSolver.solveLinear([[1, 2], [2, 4]], [1, 2]), "특이 행렬")
        // 피벗 교환이 필요한 경우.
        let y = try XCTUnwrap(IKSolver.solveLinear([[0, 1], [1, 0]], [2, 3]))
        XCTAssertEqual(y, [3, 2])
    }

    func testHandToolPointIsAtTheFarEndOfTheForearm() throws {
        let tool = try XCTUnwrap(Self.ik.toolOffsets[.leftArm])
        XCTAssertGreaterThan(simd_length(tool), 0.08, "팔꿈치에서 8 cm 이상 떨어진 손끝")
        XCTAssertLessThan(simd_length(tool), 0.16)
        XCTAssertEqual(Self.ik.toolOffsets[.leftLeg], .zero)
    }

    func testArmReachesAPositionItCanReach() {
        // 다른 자세의 손끝 위치를 목표로 — 도달 가능이 보장된다.
        let goalPose = RobotPose.walkReady
            .with(.lShoulderPitch, raw: 2900).with(.lShoulderRoll, raw: 2500).with(.lElbow, raw: 1500)
        let target = Self.ik.effectorPosition(pose: goalPose, limb: .leftArm)
        let s = Self.ik.solve(pose: .walkReady, limb: .leftArm, target: target)
        XCTAssertTrue(s.reached, "오차 \(s.positionError * 1000) mm")
        XCTAssertLessThan(s.positionError, 0.003)
        assertWithinLimits(s.pose)
        // 팔만 움직였다.
        for j in JointID.allCases where !Limb.leftArm.joints.contains(j) {
            XCTAssertEqual(s.pose.raw(j), RobotPose.walkReady.raw(j), "\(j)")
        }
    }

    func testSolvingToCurrentPositionChangesNothing() {
        for limb in Limb.allCases {
            let target = Self.ik.effectorPosition(pose: .walkReady, limb: limb)
            let s = Self.ik.solve(pose: .walkReady, limb: limb, target: target)
            XCTAssertTrue(s.reached, "\(limb)")
            for j in limb.joints {
                XCTAssertEqual(s.pose.raw(j), RobotPose.walkReady.raw(j), accuracy: 2, "\(limb) \(j)")
            }
        }
    }

    func testFootLiftKeepsTheSoleOrientation() {
        let start = RobotPose.walkReady
        let before = footUp(start, .rightLeg)
        let target = Self.ik.effectorPosition(pose: start, limb: .rightLeg) + SIMD3(0.02, 0, 0.03)
        let s = Self.ik.solve(pose: start, limb: .rightLeg, target: target)
        XCTAssertTrue(s.reached, "오차 \(s.positionError * 1000) mm")
        let after = footUp(s.pose, .rightLeg)
        let tilt = acos(max(-1, min(1, simd_dot(before, after)))) * 180 / .pi
        XCTAssertLessThan(tilt, 2.0, "발바닥 방향이 \(tilt)° 변함")
        assertWithinLimits(s.pose)
        // 왼다리는 그대로.
        for j in Limb.leftLeg.joints { XCTAssertEqual(s.pose.raw(j), start.raw(j)) }
    }

    func testUnreachableTargetReportsNotReachedAndStaysInLimits() {
        let far = SIMD3<Double>(1.0, 0.5, 0.5)
        for limb in Limb.allCases {
            let s = Self.ik.solve(pose: .walkReady, limb: limb, target: far)
            XCTAssertFalse(s.reached, "\(limb)")
            XCTAssertGreaterThan(s.positionError, 0.3)
            assertWithinLimits(s.pose)
        }
    }

    func testArmReachesTowardAnUnreachableTarget() {
        // 닿지 않더라도 목표 쪽으로 가까워져야 한다.
        let start = RobotPose.walkReady
        let far = SIMD3<Double>(0.6, 0.2, 0.0)
        let before = simd_length(Self.ik.effectorPosition(pose: start, limb: .leftArm) - far)
        let s = Self.ik.solve(pose: start, limb: .leftArm, target: far)
        XCTAssertLessThan(s.positionError, before - 0.01)
    }

    func testMirroringProducesTheReflectedLimb() {
        let goalPose = RobotPose.walkReady
            .with(.lShoulderPitch, raw: 2800).with(.lShoulderRoll, raw: 2450).with(.lElbow, raw: 1600)
        let mirrored = Self.ik.mirroring(.leftArm, in: goalPose)
        let l = Self.ik.effectorPosition(pose: mirrored, limb: .leftArm)
        let r = Self.ik.effectorPosition(pose: mirrored, limb: .rightArm)
        XCTAssertLessThan(simd_length(r - SIMD3(l.x, -l.y, l.z)), 0.003,
                          "오른손이 왼손의 좌우 대칭 위치여야 함: \(l) vs \(r)")
        // 왼팔 자체는 그대로.
        for j in Limb.leftArm.joints { XCTAssertEqual(mirrored.raw(j), goalPose.raw(j)) }

        // 다리도 마찬가지.
        let legPose = Self.ik.solve(
            pose: .walkReady, limb: .leftLeg,
            target: Self.ik.effectorPosition(pose: .walkReady, limb: .leftLeg) + SIMD3(0.01, 0.01, 0.02)).pose
        let both = Self.ik.mirroring(.leftLeg, in: legPose)
        let lf = Self.ik.effectorPosition(pose: both, limb: .leftLeg)
        let rf = Self.ik.effectorPosition(pose: both, limb: .rightLeg)
        XCTAssertLessThan(simd_length(rf - SIMD3(lf.x, -lf.y, lf.z)), 0.003)
    }

    func testBodyShiftKeepsBothFeetPlanted() {
        let start = RobotPose.walkReady
        // 몸통을 2 cm 낮추고 1 cm 옆으로.
        let delta = SIMD3<Double>(0, 0.01, -0.02)
        let s = Self.ik.shiftBody(pose: start, by: delta)
        XCTAssertTrue(s.reached, "오차 \(s.positionError * 1000) mm")
        for limb in [Limb.leftLeg, .rightLeg] {
            let before = Self.ik.effectorPosition(pose: start, limb: limb)
            let after = Self.ik.effectorPosition(pose: s.pose, limb: limb)
            // 몸통 기준으로 발은 -delta 만큼 — 세계 기준으로는 제자리.
            XCTAssertLessThan(simd_length((after - before) + delta), 0.003, "\(limb)")
            let tilt = acos(max(-1, min(1, simd_dot(footUp(start, limb), footUp(s.pose, limb))))) * 180 / .pi
            XCTAssertLessThan(tilt, 2.0, "\(limb) 발 방향 \(tilt)°")
        }
        // 팔·머리는 건드리지 않는다.
        for j in JointID.allCases where !(Limb.leftLeg.joints + Limb.rightLeg.joints).contains(j) {
            XCTAssertEqual(s.pose.raw(j), start.raw(j), "\(j)")
        }
        assertWithinLimits(s.pose)
    }

    func testBodyShiftBeyondLegLengthIsNotReached() {
        // 다리 길이보다 더 위로 몸통을 들 수는 없다.
        let s = Self.ik.shiftBody(pose: .walkReady, by: SIMD3(0, 0, 0.30))
        XCTAssertFalse(s.reached)
        assertWithinLimits(s.pose)
    }

    func testSolverRespectsCustomLimits() {
        // 팔꿈치를 고정 범위로 묶으면 그 안에서만 푼다.
        let start = RobotPose.walkReady.urdfJointAngles
        let r = IKSolver.solve(
            model: Self.model, chain: ["l_sho_pitch", "l_sho_roll", "l_el"], tipLink: "l_el_link",
            toolOffset: SIMD3(0, 0, -0.1), start: start,
            targetPosition: SIMD3(0.2, 0.2, 0.1),
            limits: ["l_el": -0.1...0.1])
        XCTAssertLessThanOrEqual(abs(r.angles["l_el"] ?? 9), 0.1 + 1e-12)
    }
}
