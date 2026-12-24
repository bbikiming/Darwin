import XCTest
@testable import ForgeCore

/// 학습·궤적 요청의 래퍼. 물리 없이 빌드한 곳에서는 해석(디코딩)만 확인한다.
final class MotionLearningTests: XCTestCase {

    private func repo(_ path: String) -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(path)
    }

    private var model: URL { repo("models/op2/scene.xml") }
    private var motions: URL {
        repo("research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin")
    }

    private func row(time: Double, page: Double, tiltCos: Double = 1) -> [Double] {
        [time, page] + [Double](repeating: 2048, count: 20) + [0, 0, 0.34]
            + [1, 0, 0, 0, 1, 0, 0, 0, tiltCos]
    }

    func testFrameNeedsExactly34FiniteNumbers() {
        XCTAssertNotNil(MotionSimFrame(row: row(time: 0, page: 0)))
        XCTAssertNil(MotionSimFrame(row: Array(row(time: 0, page: 0).dropLast())))
        var bad = row(time: 0, page: 0)
        bad[5] = .nan
        XCTAssertNil(MotionSimFrame(row: bad))
    }

    func testFrameFieldsAndTilt() throws {
        let frame = try XCTUnwrap(MotionSimFrame(row: row(time: 1.25, page: 12, tiltCos: 0)))
        XCTAssertEqual(frame.time, 1.25)
        XCTAssertEqual(frame.page, 12)
        XCTAssertEqual(frame.joints.count, 20)
        XCTAssertEqual(frame.position.z, 0.34)
        XCTAssertEqual(frame.tiltDeg, 90, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(MotionSimFrame(row: row(time: 0, page: 0))).tiltDeg, 0, accuracy: 1e-9)
    }

    private func trajectoryJSON(frames: String) -> Data {
        Data("""
        {"passed":true,"pages":[],"frame_seconds":0.032,"frames":\(frames),
         "task":{"page":12,"start":"stand","pages":[9,12],"steps":7,"joints":[7,8],"dims":14,
                 "in_reference_set":true}}
        """.utf8)
    }

    func testTrajectoryDecodesAndPicksFramesByTime() throws {
        let rows = (0..<4).map { row(time: Double($0) * 0.032, page: Double($0)) }
        let json = trajectoryJSON(frames: String(data: try JSONEncoder().encode(rows), encoding: .utf8)!)
        let trajectory = try JSONDecoder().decode(MotionSimTrajectory.self, from: json)
        XCTAssertEqual(trajectory.frames.count, 4)
        XCTAssertEqual(trajectory.duration, 0.096, accuracy: 1e-9)
        XCTAssertEqual(trajectory.task?.dims, 14)
        XCTAssertEqual(trajectory.frame(at: -1)?.page, 0)
        XCTAssertEqual(trajectory.frame(at: 0.04)?.page, 1)
        XCTAssertEqual(trajectory.frame(at: 99)?.page, 3)
    }

    func testTrajectoryRejectsShortRow() {
        XCTAssertThrowsError(try JSONDecoder().decode(MotionSimTrajectory.self,
                                                      from: trajectoryJSON(frames: "[[1,2,3]]")))
        let empty = try? JSONDecoder().decode(MotionSimTrajectory.self, from: trajectoryJSON(frames: "[]"))
        XCTAssertNotNil(empty)
        XCTAssertNil(empty?.frame(at: 0))
        XCTAssertEqual(empty?.duration, 0)
    }

    func testUnavailableBuildThrows() throws {
        try XCTSkipIf(MotionSim.isAvailable, "물리 포함 빌드")
        XCTAssertThrowsError(try MotionSim.trajectory(page: 12, group: .legs, offsetsDeg: nil,
                                                      model: model, motions: motions))
        XCTAssertThrowsError(try MotionSim.learnStart(MotionLearnConfig(page: 12), model: model, motions: motions))
    }

    // MARK: 실제 엔진

    func testReferenceTrajectoryOfKick() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        let trajectory = try MotionSim.trajectory(page: 12, group: .legs, offsetsDeg: nil,
                                                  model: model, motions: motions)
        XCTAssertTrue(trajectory.passed)
        XCTAssertEqual(trajectory.task?.pages, [9, 12])
        XCTAssertEqual(trajectory.task?.joints, Array(7...18))
        XCTAssertGreaterThan(trajectory.frames.count, 50)
        XCTAssertEqual(trajectory.frames.first?.page, 0, "안정화 구간부터 기록한다")
        XCTAssertEqual(trajectory.frames.last?.page, 12)
        XCTAssertGreaterThan(trajectory.duration, 2)
        // 서 있는 동안 몸통은 0.3 m 근처, 거의 수직.
        let last = try XCTUnwrap(trajectory.frames.last)
        XCTAssertGreaterThan(last.position.z, 0.25)
        XCTAssertLessThan(last.tiltDeg, 20)
        // 시간은 고르게 늘어난다.
        let step = trajectory.frames[1].time - trajectory.frames[0].time
        XCTAssertEqual(step, trajectory.frameSeconds, accuracy: 1e-9)
    }

    func testZeroOffsetsMatchReference() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        let reference = try MotionSim.trajectory(page: 12, group: .legs, offsetsDeg: nil,
                                                 model: model, motions: motions)
        let zeros = [Double](repeating: 0, count: (reference.task?.dims ?? 0))
        let same = try MotionSim.trajectory(page: 12, group: .legs, offsetsDeg: zeros,
                                            model: model, motions: motions)
        XCTAssertEqual(same.frames, reference.frames)
    }

    func testWrongOffsetCountIsRejected() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        XCTAssertThrowsError(try MotionSim.trajectory(page: 12, group: .legs, offsetsDeg: [1, 2, 3],
                                                      model: model, motions: motions))
    }

    func testShortLearningRunNeverGetsWorse() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        let config = MotionLearnConfig(page: 12, group: .legs, maxOffsetDeg: 6, sigmaDeg: 2,
                                       population: 6, trainSeeds: 2, seed: 3)
        let started = try MotionSim.learnStart(config, model: model, motions: motions)
        XCTAssertEqual(started.task.page, 12)
        XCTAssertEqual(started.bestCost, started.baseline.cost, accuracy: 1e-9)
        XCTAssertGreaterThan(started.baseline.total, 0)

        var state = started.state
        var best = started.bestCost
        for generation in 1...2 {
            let step = try MotionSim.learnStep(state: state, model: model, motions: motions)
            XCTAssertEqual(step.generation, generation)
            XCTAssertLessThanOrEqual(step.bestCost, best + 1e-9, "최고 비용은 나빠지지 않는다")
            XCTAssertEqual(step.bestOffsetsDeg.count, started.task.dims)
            XCTAssertTrue(step.bestOffsetsDeg.allSatisfy { abs($0) <= 6 + 1e-9 })
            XCTAssertEqual(step.baselineCost, started.baseline.cost, accuracy: 1e-9)
            best = step.bestCost
            state = step.state
        }
        let check = try MotionSim.learnEvaluate(page: 12, group: .legs,
                                                offsetsDeg: [Double](repeating: 0, count: started.task.dims),
                                                seeds: 3, model: model, motions: motions)
        XCTAssertEqual(check.total, 3)
        XCTAssertLessThanOrEqual(check.passed, 3)
    }

    func testTamperedStateIsRejected() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        XCTAssertThrowsError(try MotionSim.learnStep(state: "{\"nope\":1}", model: model, motions: motions))
    }
}
