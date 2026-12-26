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

    // MARK: 전후 비교의 해석

    func testComparisonDecodesIntervalsAndPairedVerdict() throws {
        let json = """
            {"ok":true,"kind":"learn_compare","task":{"page":13},
             "before":{"cost":1,"total":100,"passed":89,"mean_saturated_seconds":0.62,"mean_max_tilt_deg":30.8,
                       "mean_max_torque":2.4,"pass_ci95":[0.813687035,0.937458036],"runs":[]},
             "after":{"cost":2,"total":100,"passed":81,"mean_saturated_seconds":0.68,"mean_max_tilt_deg":37.6,
                      "mean_max_torque":2.4,"pass_ci95":[0.722211546,0.874852485],"runs":[]},
             "paired":{"total":100,"both_passed":75,"improved":6,"worsened":14,"both_failed":5,
                       "p_value":0.11531829833984375,"p_text":"p=0.12","alpha":0.05,"verdict":"unclear"}}
            """
        let comparison = try JSONDecoder().decode(MotionLearnComparison.self, from: Data(json.utf8))
        XCTAssertEqual(comparison.before.passed, 89)
        XCTAssertEqual(comparison.after.passed, 81)
        XCTAssertEqual(comparison.before.passInterval, 0.813687035...0.937458036)
        XCTAssertEqual(comparison.after.passInterval, 0.722211546...0.874852485)
        XCTAssertEqual(comparison.paired,
                       MotionLearnPaired(total: 100, bothPassed: 75, improved: 6, worsened: 14, bothFailed: 5,
                                         pValue: 0.11531829833984375, pText: "p=0.12", verdict: .unclear))
        for (name, verdict) in [("better", MotionLearnPaired.Verdict.better), ("worse", .worse)] {
            let paired = try JSONDecoder().decode(MotionLearnPaired.self, from: Data("""
                {"total":3,"both_passed":1,"improved":1,"worsened":1,"both_failed":0,
                 "p_value":1,"p_text":"p=1","alpha":0.05,"verdict":"\(name)"}
                """.utf8))
            XCTAssertEqual(paired.verdict, verdict)
        }
    }

    /// 구간은 덧붙인 정보다: 없거나 모양이 달라도 평가의 나머지는 읽힌다.
    func testEvaluationWithoutIntervalStillDecodes() throws {
        func decode(_ interval: String) throws -> MotionLearnEvaluation {
            try JSONDecoder().decode(MotionLearnEvaluation.self, from: Data("""
                {"cost":50,"total":13,"passed":10,"mean_saturated_seconds":0.5,"mean_max_tilt_deg":30,
                 "mean_max_torque":2\(interval)}
                """.utf8))
        }
        let plain = try decode("")
        XCTAssertNil(plain.passInterval)
        XCTAssertEqual(plain, MotionLearnEvaluation(cost: 50, total: 13, passed: 10, meanSaturatedSeconds: 0.5,
                                                    meanMaxTiltDeg: 30, meanMaxTorque: 2))
        XCTAssertEqual(try decode(#","pass_ci95":[0.5,0.9]"#).passInterval, 0.5...0.9)
        XCTAssertNil(try decode(#","pass_ci95":[0.9,0.5]"#).passInterval)
        XCTAssertNil(try decode(#","pass_ci95":[0.5]"#).passInterval)
    }

    // MARK: 확인 세트

    func testConfirmationUses100ModelsByDefault() {
        XCTAssertEqual(MotionLearnConfig(page: 12).confirmSeeds, 100)
        XCTAssertEqual(MotionLearnConfig(page: 12, confirmSeeds: 0).confirmSeeds, 0)
    }

    /// `confirm` 은 덧붙인 칸이다: 없거나 null 이면 nil, 있으면 점수. `accepted` 는 세대 응답에만 있다.
    func testStartAndStepDecodeTheConfirmation() throws {
        func start(_ confirm: String) throws -> MotionLearnStart {
            try JSONDecoder().decode(MotionLearnStart.self, from: Data("""
                {"ok":true,"kind":"learn_start","best_cost":932.04,"state":"s0"\(confirm),
                 "task":{"page":13,"start":"stand","pages":[9,13],"steps":7,"joints":[7,8],"dims":14,
                         "in_reference_set":true},
                 "baseline":{"cost":932.04,"total":13,"passed":12,"mean_saturated_seconds":0.5,
                             "mean_max_tilt_deg":30,"mean_max_torque":2,"runs":[]}}
                """.utf8))
        }
        XCTAssertNil(try start("").confirm, "옛 응답에는 칸이 없다")
        XCTAssertNil(try start(#","confirm":null"#).confirm)
        XCTAssertEqual(try start(#","confirm":{"cost":251.5,"passed":86,"total":100}"#).confirm,
                       MotionLearnConfirm(cost: 251.5, passed: 86, total: 100))

        func step(_ confirm: String) throws -> MotionLearnStep {
            try JSONDecoder().decode(MotionLearnStep.self, from: Data("""
                {"ok":true,"kind":"learn_step","generation":3,"generation_best":40,"generation_mean":1659.08,
                 "center_cost":887.07,"best_cost":932.04,"baseline_cost":932.04,"improved":false,"sigma":1.81,
                 "pass_rate":0.4,"best_offsets_deg":[0,0],"state":"s3"\(confirm)}
                """.utf8))
        }
        XCTAssertNil(try step("").confirm)
        XCTAssertNil(try step(#","confirm":null"#).confirm)
        let rejected = try step(#","confirm":{"cost":410.2,"passed":75,"total":100,"accepted":false}"#)
        XCTAssertEqual(rejected.confirm, MotionLearnConfirm(cost: 410.2, passed: 75, total: 100, accepted: false))
        XCTAssertFalse(rejected.improved)
    }

    /// 확인 세트 크기는 엔진까지 간다. 끄면(기본) 확인 점수도 상태의 확인 칸도 없다.
    func testConfirmationReachesTheEngine() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        func config(_ confirmSeeds: Int) -> MotionLearnConfig {
            MotionLearnConfig(page: 12, group: .legs, maxOffsetDeg: 6, sigmaDeg: 1.5,
                              population: 6, trainSeeds: 1, seed: 3, jointFriction: nil,
                              confirmSeeds: confirmSeeds)
        }
        let off = try MotionSim.learnStart(config(0), model: model, motions: motions)
        XCTAssertNil(off.confirm)
        XCTAssertFalse(off.state.contains("confirm"))
        let on = try MotionSim.learnStart(config(8), model: model, motions: motions)
        let first = try XCTUnwrap(on.confirm)
        XCTAssertEqual(first.total, 8)
        XCTAssertLessThanOrEqual(first.passed, 8)
        XCTAssertNil(first.accepted)
        XCTAssertEqual(on.baseline, off.baseline, "선별 세트의 기준 평가는 같다")
        XCTAssertTrue(on.state.contains("\"confirm_seeds\":["))
        XCTAssertThrowsError(try MotionSim.learnStart(config(501), model: model, motions: motions))

        // 탐색은 같다: 세대별 중심 비용과 탐색 폭이 끈 쪽과 같고, 확인은 선별 세트를 이긴 세대에만 돈다.
        var (stateOff, stateOn, best) = (off.state, on.state, on.bestCost)
        for _ in 1...2 {
            let a = try MotionSim.learnStep(state: stateOff, model: model, motions: motions)
            let b = try MotionSim.learnStep(state: stateOn, model: model, motions: motions)
            XCTAssertEqual(a.centerCost, b.centerCost)
            XCTAssertEqual(a.sigma, b.sigma)
            XCTAssertNil(a.confirm)
            XCTAssertEqual(b.confirm != nil, b.centerCost < best)
            XCTAssertEqual(b.improved, b.confirm?.accepted == true)
            (stateOff, stateOn, best) = (a.state, b.state, b.bestCost)
        }
    }

    // MARK: 재생 시간 배율

    func testTimeScaleDecodesAndIsLeftOutOfRequestsWhenOff() throws {
        let json = Data("""
        {"task":{"page":70,"start":"stand","pages":[9,70],"steps":7,"joints":[7,8],"dims":14,
                 "in_reference_set":true},
         "baseline":{"cost":1731.6,"total":13,"passed":5,"mean_saturated_seconds":0.9,
                     "mean_max_tilt_deg":50,"mean_max_torque":2.4},
         "confirm":null,"best_cost":1033.7,"state":"{}",
         "time":{"mode":"page","pct":85,"times_before":[25,9,9,9,9,25,9],"times_after":[21,8,8,8,8,21,8],
                 "scan":[{"pct":85,"passed":86,"total":100,"improved":22,"worsened":0,"p_value":4.8e-7,"clamped":false},
                         {"pct":100,"passed":64,"total":100,"improved":0,"worsened":0,"p_value":1.0,"clamped":false},
                         {"pct":300,"passed":0,"total":0,"improved":0,"worsened":0,"p_value":1.0,"clamped":true}]}}
        """.utf8)
        let started = try JSONDecoder().decode(MotionLearnStart.self, from: json)
        let time = try XCTUnwrap(started.time)
        XCTAssertEqual(time.pct, 85)
        XCTAssertEqual(time.timesBefore, [25, 9, 9, 9, 9, 25, 9])
        XCTAssertEqual(time.timesAfter, [21, 8, 8, 8, 8, 21, 8])
        XCTAssertEqual(time.scan.map(\.pct), [85, 100, 300])
        XCTAssertEqual(time.scan[0], .init(pct: 85, passed: 86, total: 100, improved: 22, worsened: 0,
                                           pValue: 4.8e-7, clamped: false))
        XCTAssertTrue(time.scan[2].clamped)

        // 시간 배율을 끈 응답(`"time":null`)과 칸이 없는 옛 응답은 nil 이다.
        let off = String(data: json, encoding: .utf8)!.components(separatedBy: "\"time\":{")[0] + "\"time\":null}"
        XCTAssertNil(try JSONDecoder().decode(MotionLearnStart.self, from: Data(off.utf8)).time)

        // 기본 설정은 시간을 건드리지 않고, 요청에도 싣지 않는다.
        let plain = MotionLearnConfig(page: 70)
        XCTAssertEqual(plain.timeMode, .off)
        XCTAssertEqual(plain.timePct, 100)
        XCTAssertNil(MotionSim.learnStartRequest(plain, model: model, motions: motions)["time"])
        let paged = MotionSim.learnStartRequest(MotionLearnConfig(page: 70, timeMode: .page),
                                                model: model, motions: motions)
        XCTAssertEqual(paged["time"] as? [String: String], ["mode": "page"])
        XCTAssertNil(MotionSim.withTime(100, ["kind": "learn_eval"])["time_pct"])
        XCTAssertEqual(MotionSim.withTime(70, ["kind": "learn_eval"])["time_pct"] as? Int, 70)
    }

    /// 고른 배율은 재생·평가·비교 요청으로 엔진까지 간다. 비교의 "전"은 배율을 줘도 원본이다.
    func testTimeScaleReachesTheEngine() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        func replay(_ timePct: Int) throws -> MotionSimTrajectory {
            try MotionSim.trajectory(page: 70, group: .legs, offsetsDeg: nil, timePct: timePct,
                                     model: model, motions: motions)
        }
        let original = try replay(100)
        let fast = try replay(70)
        XCTAssertEqual(try XCTUnwrap(original.pages.last).seconds, 130 * 0.008, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(fast.pages.last).seconds, 97 * 0.008, accuracy: 1e-9)
        XCTAssertEqual(original.pages.first?.seconds, fast.pages.first?.seconds, "앞 쪽(9)은 그대로다")
        XCTAssertThrowsError(try replay(10))

        let zeros = [Double](repeating: 0, count: try XCTUnwrap(original.task).dims)
        func compare(_ timePct: Int) throws -> MotionLearnComparison {
            try MotionSim.learnCompare(page: 70, group: .legs, offsetsDeg: zeros, seeds: 4,
                                       jointFriction: nil, scattered: true, timePct: timePct,
                                       model: model, motions: motions)
        }
        let same = try compare(100)
        let timed = try compare(70)
        XCTAssertEqual(same.before, same.after)
        XCTAssertEqual(timed.before, same.before, "전은 원본 그대로")
        XCTAssertNotEqual(timed.after.cost, same.after.cost)
        let alone = try MotionSim.learnEvaluate(page: 70, group: .legs, offsetsDeg: zeros, seeds: 4,
                                                jointFriction: nil, timePct: 70,
                                                model: model, motions: motions)
        let sequential = try MotionSim.learnCompare(page: 70, group: .legs, offsetsDeg: zeros, seeds: 4,
                                                    jointFriction: nil, scattered: false, timePct: 70,
                                                    model: model, motions: motions)
        XCTAssertEqual(sequential.after, alone)

        // 학습을 시간 배율을 켜고 시작한다: 훑기 표가 오고, 고른 배율이 상태에 실린다.
        func config(_ page: Int, _ mode: MotionLearnTimeMode) -> MotionLearnConfig {
            MotionLearnConfig(page: page, group: .legs, maxOffsetDeg: 6, sigmaDeg: 1.5, population: 6,
                              trainSeeds: 1, seed: 3, jointFriction: nil, timeMode: mode)
        }
        let off = try MotionSim.learnStart(config(70, .off), model: model, motions: motions)
        XCTAssertNil(off.time)
        XCTAssertFalse(off.state.contains("time_"))
        let on = try MotionSim.learnStart(config(70, .page), model: model, motions: motions)
        let time = try XCTUnwrap(on.time)
        XCTAssertEqual(on.baseline, off.baseline, "기준 평가는 원본 시간의 것")
        XCTAssertEqual(time.scan.map(\.pct), [70, 85, 100, 120, 150, 200, 300, 400])
        XCTAssertEqual(time.timesBefore, [25, 9, 9, 9, 9, 25, 9])
        XCTAssertLessThan(time.pct, 100, "패스는 빠르게 해야 더 많이 선다")
        XCTAssertTrue(on.state.contains("\"time_pct\":\(time.pct)"))
        XCTAssertNotEqual(on.bestCost, off.bestCost)
        let step = try MotionSim.learnStep(state: on.state, model: model, motions: motions)
        XCTAssertEqual(step.generation, 1)
        // 기준 시나리오에 없는 쪽은 받지 않는다.
        XCTAssertThrowsError(try MotionSim.learnStart(config(237, .page), model: model, motions: motions))
    }

    // MARK: 거울 전이

    func testMirrorDecodesExactAndInexactPairs() throws {
        let task = #"{"page":71,"start":"stand","pages":[9,71],"steps":7,"joints":[7,8],"dims":14,"in_reference_set":true}"#
        func evaluation(_ passed: Int) -> String {
            """
            {"cost":1,"total":100,"passed":\(passed),"mean_saturated_seconds":0.5,"mean_max_tilt_deg":30,
             "mean_max_torque":2.4,"pass_ci95":[0.5,0.9],"runs":[]}
            """
        }
        let exact = try JSONDecoder().decode(MotionLearnMirror.self, from: Data("""
            {"ok":true,"kind":"learn_mirror","from_page":70,"page":71,"task":\(task),
             "residual":{"cells":84,"max_raw":6,"rms_deg":0.4832,"other_max_raw":76,"timing_equal":true,
                         "slopes_mirrored":true,"invalid_mismatch":0,"context_symmetric":true,"exact":true},
             "offsets_deg":[0.5,-1.25],"before":\(evaluation(70)),"after":\(evaluation(91)),
             "paired":{"total":100,"both_passed":68,"improved":23,"worsened":2,"both_failed":7,
                       "p_value":0.00001,"p_text":"p<0.001","alpha":0.05,"verdict":"better"}}
            """.utf8))
        XCTAssertEqual(exact.fromPage, 70)
        XCTAssertEqual(exact.page, 71)
        XCTAssertEqual(exact.task.pages, [9, 71])
        XCTAssertEqual(exact.residual,
                       MotionMirrorResidual(cells: 84, maxRaw: 6, rmsDeg: 0.4832, otherMaxRaw: 76, exact: true))
        XCTAssertEqual(exact.residual.maxDeg, 6.0 * 360 / 4096)
        XCTAssertEqual(exact.offsetsDeg, [0.5, -1.25])
        let comparison = try XCTUnwrap(exact.comparison)
        XCTAssertEqual(comparison.before.passed, 70)
        XCTAssertEqual(comparison.after.passed, 91)
        XCTAssertEqual(comparison.paired.verdict, .better)

        // 거울상이 아닌 쌍: 차이와 짝 쪽의 원본만 온다.
        let inexact = try JSONDecoder().decode(MotionLearnMirror.self, from: Data("""
            {"ok":true,"kind":"learn_mirror","from_page":12,"page":13,"task":\(task),
             "residual":{"cells":84,"max_raw":75,"rms_deg":1.5149,"other_max_raw":300,"timing_equal":true,
                         "slopes_mirrored":true,"invalid_mismatch":0,"context_symmetric":true,"exact":false},
             "before":\(evaluation(88))}
            """.utf8))
        XCTAssertFalse(inexact.residual.exact)
        XCTAssertEqual(inexact.residual.maxDeg, 6.59, accuracy: 0.005)
        XCTAssertNil(inexact.offsetsDeg)
        XCTAssertEqual(inexact.before?.passed, 88)
        XCTAssertNil(inexact.after)
        XCTAssertNil(inexact.paired)
        XCTAssertNil(inexact.comparison)
    }

    /// 패스(70 → 71)는 거울상이라 보정을 옮겨 재고, 킥(12 → 13)은 거울상이 아니라 옮기지 않는다.
    func testMirrorReachesTheEngine() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        func mirror(_ page: Int, _ offsets: [Double], seeds: Int = 3, group: MotionLearnGroup = .legs,
                    timePct: Int = 100) throws -> MotionLearnMirror {
            try MotionSim.learnMirror(page: page, group: group, offsetsDeg: offsets, seeds: seeds,
                                      jointFriction: nil, scattered: true, timePct: timePct,
                                      model: model, motions: motions)
        }
        // 스텝 7 × 다리 12. 첫 스텝의 오른 엉덩이 돌림(7번 관절)에만 +2°.
        var offsets = [Double](repeating: 0, count: 84)
        offsets[0] = 2
        let pass = try mirror(70, offsets)
        XCTAssertEqual(pass.fromPage, 70)
        XCTAssertEqual(pass.page, 71)
        XCTAssertEqual(pass.task.pages, [9, 71])
        XCTAssertTrue(pass.residual.exact)
        XCTAssertEqual(pass.residual.maxRaw, 6)
        XCTAssertEqual(pass.residual.cells, 84)
        // 짝 관절(8번, 왼 엉덩이 돌림)로 가고 부호가 뒤집힌다.
        var moved = [Double](repeating: 0, count: 84)
        moved[1] = -2
        XCTAssertEqual(pass.offsetsDeg, moved)
        let compared = try XCTUnwrap(pass.comparison)
        XCTAssertEqual(compared.before.total, 3)
        // 71번에서 옮긴 보정을 직접 비교한 것과 같다.
        let direct = try MotionSim.learnCompare(page: 71, group: .legs, offsetsDeg: moved, seeds: 3,
                                                jointFriction: nil, scattered: true,
                                                model: model, motions: motions)
        XCTAssertEqual(compared, direct)
        // 고른 배율도 짝 쪽으로 간다: 전은 원본 그대로, 후가 달라진다.
        let timed = try XCTUnwrap(try mirror(70, offsets, timePct: 85).comparison)
        XCTAssertEqual(timed.before, compared.before)
        XCTAssertNotEqual(timed.after.cost, compared.after.cost)
        // seeds 0: 굴리지 않고 차이와 옮긴 보정만.
        let idle = try mirror(70, offsets, seeds: 0)
        XCTAssertEqual(idle.offsetsDeg, moved)
        XCTAssertNil(idle.before)
        XCTAssertNil(idle.comparison)

        let kick = try mirror(12, offsets)
        XCTAssertEqual(kick.page, 13)
        XCTAssertFalse(kick.residual.exact)
        XCTAssertEqual(kick.residual.maxRaw, 75)
        XCTAssertNil(kick.offsetsDeg)
        XCTAssertEqual(kick.before?.total, 3)
        XCTAssertNil(kick.comparison)

        // 짝이 없는 쪽, 다리가 아닌 묶음, 길이가 틀린 보정은 받지 않는다.
        XCTAssertThrowsError(try mirror(15, offsets))
        XCTAssertThrowsError(try mirror(70, [Double](repeating: 0, count: 140), group: .all))
        XCTAssertThrowsError(try mirror(70, [1]))
    }

    func testUnavailableBuildThrows() throws {
        try XCTSkipIf(MotionSim.isAvailable, "물리 포함 빌드")
        XCTAssertThrowsError(try MotionSim.trajectory(page: 12, group: .legs, offsetsDeg: nil,
                                                      model: model, motions: motions))
        XCTAssertThrowsError(try MotionSim.learnStart(MotionLearnConfig(page: 12), model: model, motions: motions))
        XCTAssertThrowsError(try MotionSim.learnMirror(page: 70, group: .legs, offsetsDeg: [], seeds: 0,
                                                       scattered: true, model: model, motions: motions))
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
        XCTAssertNotNil(check.passInterval, "뽑은 표본의 평가에는 구간이 붙는다")
        XCTAssertNil(started.baseline.passInterval, "기준 모델이 섞인 기준 평가에는 붙지 않는다")
    }

    /// 원본을 원본과 견주면 갈린 짝이 없다. 씨앗 고르는 방식은 엔진까지 간다.
    func testComparingTheReferenceWithItselfFindsNoChange() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        let dims = try XCTUnwrap(MotionSim.trajectory(page: 12, group: .legs, offsetsDeg: nil,
                                                      model: model, motions: motions).task?.dims)
        let zeros = [Double](repeating: 0, count: dims)
        func compare(scattered: Bool) throws -> MotionLearnComparison {
            try MotionSim.learnCompare(page: 12, group: .legs, offsetsDeg: zeros, seeds: 4,
                                       scattered: scattered, model: model, motions: motions)
        }
        let sequential = try compare(scattered: false)
        XCTAssertEqual(sequential.before, sequential.after)
        XCTAssertEqual(sequential.before.total, 4)
        XCTAssertEqual(sequential.paired.total, 4)
        XCTAssertEqual(sequential.paired.improved, 0)
        XCTAssertEqual(sequential.paired.worsened, 0)
        XCTAssertEqual(sequential.paired.pValue, 1)
        XCTAssertEqual(sequential.paired.pText, "p=1")
        XCTAssertEqual(sequential.paired.verdict, .unclear)
        let interval = try XCTUnwrap(sequential.before.passInterval)
        XCTAssertTrue(interval.contains(Double(sequential.before.passed) / 4))

        // 연속 번호는 learnEvaluate(5000 부터)와 같은 모델이고, 흩은 번호는 다른 모델이다.
        let alone = try MotionSim.learnEvaluate(page: 12, group: .legs, offsetsDeg: zeros, seeds: 4,
                                                model: model, motions: motions)
        XCTAssertEqual(sequential.before, alone)
        let scattered = try compare(scattered: true)
        XCTAssertEqual(scattered.before, scattered.after)
        XCTAssertNotEqual(scattered.before.cost, sequential.before.cost)
        XCTAssertThrowsError(try MotionSim.learnCompare(page: 12, group: .legs, offsetsDeg: [1], seeds: 4,
                                                        scattered: false, model: model, motions: motions))
    }

    /// 학습은 기본으로 관절 마찰의 추정 범위 전체에서 돈다. 범위가 엔진까지 가는지, 잘못된 범위는 거부되는지 본다.
    func testJointFrictionRangeReachesTheEngine() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        XCTAssertEqual(MotionLearnConfig(page: 12).jointFriction, 0.03...0.4)
        func config(_ range: ClosedRange<Double>?) -> MotionLearnConfig {
            MotionLearnConfig(page: 12, group: .legs, maxOffsetDeg: 6, sigmaDeg: 2,
                              population: 6, trainSeeds: 1, seed: 3, jointFriction: range)
        }
        let ranged = try MotionSim.learnStart(config(0.03...0.4), model: model, motions: motions)
        let plain = try MotionSim.learnStart(config(nil), model: model, motions: motions)
        let fixed = try MotionSim.learnStart(config(0.03...0.03), model: model, motions: motions)
        XCTAssertNotEqual(ranged.baseline.cost, plain.baseline.cost, "범위를 주면 흔든 모델의 마찰이 달라진다")
        XCTAssertEqual(fixed.baseline.cost, plain.baseline.cost, accuracy: 0, "모델 값으로 고정 = 주지 않음")
        XCTAssertTrue(ranged.state.contains("\"joint_friction\":[0.03,0.4]"), "상태가 범위를 들고 다닌다")
        XCTAssertThrowsError(try MotionSim.learnStart(config(0.1...9), model: model, motions: motions))

        let zeros = [Double](repeating: 0, count: ranged.task.dims)
        let a = try MotionSim.learnEvaluate(page: 12, group: .legs, offsetsDeg: zeros, seeds: 4,
                                            jointFriction: 0.4...0.4, model: model, motions: motions)
        let b = try MotionSim.learnEvaluate(page: 12, group: .legs, offsetsDeg: zeros, seeds: 4,
                                            jointFriction: nil, model: model, motions: motions)
        XCTAssertNotEqual(a.cost, b.cost)

        // 화면 재생: 범위의 아래 끝이 모델 값이면 그대로고, 다르면 그 마찰에서 재생한다.
        func replay(_ range: ClosedRange<Double>?) throws -> MotionSimTrajectory {
            try MotionSim.trajectory(page: 12, group: .legs, offsetsDeg: nil, jointFriction: range,
                                     model: model, motions: motions)
        }
        let nominal = try replay(nil)
        XCTAssertEqual(try replay(0.03...0.4).frames, nominal.frames)
        XCTAssertNotEqual(try replay(0.4...0.4).frames, nominal.frames)
    }

    func testTamperedStateIsRejected() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        XCTAssertThrowsError(try MotionSim.learnStep(state: "{\"nope\":1}", model: model, motions: motions))
    }
}
