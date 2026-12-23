import XCTest
@testable import ForgeCore
@testable import DarwinForgeUI

/// `MotionFramePlan` — 버스로 나갈 쓰기 목록을 미리 만드는 순수 계산.
final class MotionFramePlanTests: XCTestCase {

    private func page(_ steps: [MotionStep]) -> MotionPage {
        MotionPage(id: 1, name: "p", steps: steps)
    }

    func testFrameCountAndDurationFollowThePage() {
        let p = page([
            .from(pose: .center, playMs: 64, pauseMs: 40),
            .from(pose: RobotPose.center.with(.headPan, raw: 2148), playMs: 8),
            .from(pose: .center, playMs: 40),
        ])
        let plan = MotionFramePlan.build(page: p, startPose: RobotPose.center.positions)
        // 64/16 = 4, 8 ms → 1 (올림), 40/16 → 3 (올림).
        XCTAssertEqual(plan.frames.map(\.stepIndex), [0, 0, 0, 0, 1, 2, 2, 2])
        XCTAssertEqual(plan.totalDurationMs, Double(p.totalDurationMs), accuracy: 1e-9,
                       "총 길이는 페이지의 play + pause 합")
        // pause 는 "목표에 닿은 뒤 머무는 시간" 이다 — 다음 step 의 첫 프레임 앞에 붙는다.
        XCTAssertEqual(plan.frames[3].waitBeforeMs, 16, accuracy: 1e-9)
        XCTAssertEqual(plan.frames[4].waitBeforeMs, 40 + 8, accuracy: 1e-9, "step 0 의 pause + step 1 의 play")
        XCTAssertEqual(plan.tailPauseMs, 0, accuracy: 1e-9)
    }

    /// 목표에 닿는 시각이 정확히 play_time 이다 — 게이트가 검사한 `변화량 / play_time`
    /// 과 실제로 나가는 명령의 평균 속도가 같다.
    ///
    /// 종전에는 먼저 쓰고 기다려서 64 ms step 이 48 ms 에 목표에 닿았고, 16 ms 이하의
    /// step 은 t=0 에 변화량 전부를 한 번에 썼다 (play_time 0 과 같은 명령).
    func testEachStepReachesItsTargetExactlyAtItsPlayTime() {
        let p = page([
            .from(pose: RobotPose.center.with(.headPan, raw: 2200), playMs: 64, pauseMs: 24),
            .from(pose: RobotPose.center.with(.headPan, raw: 2370), playMs: 16),
            .from(pose: RobotPose.center.with(.headPan, raw: 2300), playMs: 8, pauseMs: 80),
        ])
        let plan = MotionFramePlan.build(page: p, startPose: RobotPose.center.positions)
        let times = plan.writeTimesMs
        func arrival(of raw: UInt16) -> Double? {
            zip(plan.frames, times).first { frame, _ in
                frame.targets.contains { $0.joint == .headPan && $0.raw == raw }
            }?.1
        }
        XCTAssertEqual(times.first ?? -1, 16, accuracy: 1e-9, "t=0 에는 아무것도 쓰지 않는다")
        XCTAssertEqual(arrival(of: 2200) ?? -1, 64, accuracy: 1e-9, "step 0: play 64 ms")
        // step 1 은 프레임 하나 (16 ms): step 0 의 pause(24) 뒤 16 ms 에 쓴다.
        XCTAssertEqual(arrival(of: 2370) ?? -1, 64 + 24 + 16, accuracy: 1e-9)
        XCTAssertEqual(arrival(of: 2300) ?? -1, 64 + 24 + 16 + 8, accuracy: 1e-9)
        XCTAssertEqual(plan.tailPauseMs, 80, accuracy: 1e-9, "마지막 pause 는 꼬리에")
        XCTAssertEqual(plan.totalDurationMs, Double(p.totalDurationMs), accuracy: 1e-9)

        // 한 프레임짜리 step 도 자기 play_time 만큼 기다린 뒤에 쓴다.
        let single = plan.frames.first { $0.stepIndex == 1 }
        XCTAssertEqual(single?.waitBeforeMs ?? 0, 24 + 16, accuracy: 1e-9)
    }

    func testEachStepEndsExactlyOnItsTargetAndNeverOvershoots() {
        let p = page([
            .from(pose: RobotPose.center.with(.headPan, raw: 2400), playMs: 160),
            .from(pose: RobotPose.center.with(.headPan, raw: 1800), playMs: 160),
        ])
        let plan = MotionFramePlan.build(page: p, startPose: [.headPan: 2000])
        func pan(_ f: MotionFramePlan.Frame) -> Int { Int(f.targets.first { $0.joint == .headPan }!.raw) }
        let first = plan.frames.filter { $0.stepIndex == 0 }.map(pan)
        let second = plan.frames.filter { $0.stepIndex == 1 }.map(pan)
        XCTAssertEqual(first.last, 2400)
        XCTAssertEqual(second.last, 1800)
        XCTAssertEqual(first, first.sorted())
        XCTAssertEqual(second, second.sorted(by: >))
        XCTAssertTrue(first.allSatisfy { (2000...2400).contains($0) })
        XCTAssertTrue(second.allSatisfy { (1800...2400).contains($0) })
        XCTAssertLessThan(first[0] - 2000, 40, "ease-in: 첫 프레임은 출발점 근처")
    }

    /// 출발점을 모르는 관절은 쓰지 않는다.
    func testJointsWithUnknownStartAreNotWritten() {
        let p = page([.from(pose: .center, playMs: 32)])
        let plan = MotionFramePlan.build(page: p, startPose: [.headPan: 2048, .headTilt: 2048])
        XCTAssertEqual(plan.writtenJoints, [.headPan, .headTilt])
    }

    /// 체인 의미: INVALID 인 관절은 직전 목표를 유지하고, 처음 유효해질 때까지는 쓰지 않는다.
    func testInvalidSlotsHoldThePreviousTargetAndStartOnlyWhenFirstValid() {
        var s0 = MotionStep.from(pose: .center, playMs: 16)
        var s1 = MotionStep.from(pose: RobotPose.center.with(.headPan, raw: 2300), playMs: 16)
        var s2 = MotionStep.from(pose: .center, playMs: 16)
        let pan = Int(JointID.headPan.rawValue), tilt = Int(JointID.headTilt.rawValue)
        s0.positions[pan] = MotionStep.invalidBitMask            // 아직 목표 없음
        s2.positions[pan] = MotionStep.invalidBitMask | 999      // 유지 (값은 무시)
        s1.positions[tilt] = MotionStep.torqueOffBitMask         // TORQUE_OFF 도 송출 안 함
        s0.positions[tilt] = 2100
        s2.positions[tilt] = 2200
        let plan = MotionFramePlan.build(page: page([s0, s1, s2]),
                                         startPose: RobotPose.center.positions)
        XCTAssertEqual(plan.frames.count, 3)
        func raw(_ i: Int, _ j: JointID) -> UInt16? { plan.frames[i].targets.first { $0.joint == j }?.raw }
        XCTAssertNil(raw(0, .headPan), "처음 유효해지기 전에는 쓰지 않는다")
        XCTAssertEqual(raw(1, .headPan), 2300)
        XCTAssertEqual(raw(2, .headPan), 2300, "INVALID → 직전 목표 유지 (2048 이 아니다)")
        XCTAssertEqual(raw(0, .headTilt), 2100)
        XCTAssertEqual(raw(1, .headTilt), 2100, "TORQUE_OFF → 유지")
        XCTAssertEqual(raw(2, .headTilt), 2200)
    }

    func testMaskRemovesJointsFromEveryFrameAndFromTheGatedPage() {
        let p = page([.from(pose: RobotPose.center.with(.rKnee, raw: 2500), playMs: 48)])
        let mask: Set<JointID> = [.rKnee, .lKnee]
        let plan = MotionFramePlan.build(page: p, startPose: RobotPose.center.positions, mask: mask)
        XCTAssertTrue(plan.writtenJoints.isDisjoint(with: mask))
        XCTAssertEqual(plan.writtenJoints.count, 18)

        let masked = MotionFramePlan.masking(p, mask: mask)
        XCTAssertEqual(MotionFramePlan.commandedJoints(in: masked).count, 18)
        XCTAssertEqual(MotionFramePlan.flaggedJoints(in: masked.steps[0]), mask)
        XCTAssertEqual(MotionFramePlan.masking(p, mask: []), p)
    }

    /// 0 ms step (게이트가 "아무 관절도 안 움직일 때만" 허용) 도 프레임 하나를 내고 pause 를 지킨다.
    func testZeroPlayTimeStepStillYieldsOneFrameCarryingItsPause() {
        let p = page([
            .from(pose: .center, playMs: 16),
            MotionStep(positions: MotionStep.from(pose: .center).positions, pauseTime: 5, playTime: 0),
        ])
        let plan = MotionFramePlan.build(page: p, startPose: RobotPose.center.positions)
        XCTAssertEqual(plan.frames.count, 2)
        XCTAssertEqual(plan.frames[1].waitBeforeMs, 0, accuracy: 1e-9, "0 ms step — 바로 쓴다 (같은 자세)")
        XCTAssertEqual(plan.tailPauseMs, 40, accuracy: 1e-9)
        XCTAssertEqual(plan.totalDurationMs, 16 + 40, accuracy: 1e-9)
    }

    /// 프레임 계획과 Rust 게이트가 같은 슬롯을 "송출" 로 본다.
    func testValidTargetMatchesTheGateInterpretation() {
        XCTAssertEqual(MotionFramePlan.validTarget(2048), 2048)
        XCTAssertEqual(MotionFramePlan.validTarget(0), 0, "0 은 실제 값이다 (게이트도 그렇게 본다)")
        XCTAssertNil(MotionFramePlan.validTarget(0x4000))
        XCTAssertNil(MotionFramePlan.validTarget(0x2000 | 100))
        XCTAssertNil(MotionFramePlan.validTarget(32767))
        XCTAssertEqual(MotionFramePlan.validTarget(0x8000 | 1000), 1000, "상위 비트는 떨어져 나간다")
    }
}
