import ForgeCore
import SceneKit
import XCTest
@testable import DarwinForgeUI

/// 모션 학습 화면: 상태 전이(가짜 엔진), 몸통 자세의 좌표 변환, 문장·그래프·재생 시계.
@MainActor
final class MotionLearningTests: XCTestCase {

    private let assets = MotionSimAssets(model: URL(fileURLWithPath: "/tmp/scene.xml"),
                                         motions: URL(fileURLWithPath: "/tmp/motion.bin"))

    private nonisolated static let task = MotionLearnTask(page: 12, start: "stand", pages: [9, 12], steps: 2,
                                              joints: [7, 8], dims: 4, inReferenceSet: true)

    private nonisolated static func evaluation(passed: Int, total: Int = 60, tilt: Double = 30) -> MotionLearnEvaluation {
        MotionLearnEvaluation(cost: 50, total: total, passed: passed, meanSaturatedSeconds: 0.5,
                              meanMaxTiltDeg: tilt, meanMaxTorque: 2)
    }

    private nonisolated static func frame(_ i: Int, marker: Double = 0) -> MotionSimFrame {
        MotionSimFrame(time: Double(i) * 0.032, page: i == 0 ? 0 : 12,
                       joints: [Double](repeating: 2048 + marker, count: 20),
                       position: SIMD3(0, 0, 0.34), rotation: [1, 0, 0, 0, 1, 0, 0, 0, 1])
    }

    private nonisolated static func trajectory(marker: Double = 0, passed: Bool = true) -> MotionSimTrajectory {
        MotionSimTrajectory(passed: passed, pages: [], task: task, frameSeconds: 0.032,
                            frames: (0..<10).map { frame($0, marker: marker) })
    }

    private nonisolated static func step(_ generation: Int, improved: Bool, best: Double) -> MotionLearnStep {
        MotionLearnStep(generation: generation, centerCost: best + 5, bestCost: best, baselineCost: 100,
                        improved: improved, sigma: 2, passRate: 0.8,
                        bestOffsetsDeg: improved ? [1, -2, 3, 0.5] : [], state: "s\(generation)")
    }

    /// 2세대째에만 나아지는 가짜 엔진.
    private func backend(improveAt: Set<Int> = [2], failStep: Bool = false,
                         after: Int = 58) -> MotionLearningBackend {
        MotionLearningBackend(
            start: { config, _ in
                XCTAssertEqual(config.page, 12)
                return MotionLearnStart(task: Self.task, baseline: Self.evaluation(passed: 10, total: 13),
                                        bestCost: 100, state: "s0")
            },
            step: { state, _ in
                if failStep { throw MotionSimError.failed("상태가 깨졌다") }
                Thread.sleep(forTimeInterval: 0.002)   // 실제 엔진처럼 세대에 시간이 든다
                let generation = (Int(state.dropFirst()) ?? 0) + 1
                return Self.step(generation, improved: improveAt.contains(generation),
                                 best: improveAt.contains(generation) ? 40 : 100)
            },
            evaluate: { _, offsets, seeds, _ in
                XCTAssertEqual(seeds, MotionLearningController.validationSeeds)
                return offsets.allSatisfy { $0 == 0 } ? Self.evaluation(passed: 44) : Self.evaluation(passed: after, tilt: 20)
            },
            trajectory: { _, offsets, _ in Self.trajectory(marker: offsets == nil ? 0 : 7) })
    }

    private func wait(_ controller: MotionLearningController,
                      until done: (MotionLearningController) -> Bool) async throws {
        for _ in 0..<600 {
            if done(controller) { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("끝나지 않음 — phase \(controller.phase)")
    }

    private func finished(_ controller: MotionLearningController) -> Bool {
        if case .finished = controller.phase { return true }
        if case .failed = controller.phase { return true }
        return false
    }

    // MARK: 상태 전이

    func testFullRunPublishesHistoryTrajectoriesAndValidation() async throws {
        let controller = MotionLearningController(available: true, assets: { [assets] in assets }, backend: backend())
        controller.generations = 5
        controller.start()
        XCTAssertEqual(controller.phase, .preparing)
        try await wait(controller, until: finished)

        XCTAssertEqual(controller.phase, .finished(stoppedEarly: false))
        XCTAssertEqual(controller.history.map(\.generation), [1, 2, 3, 4, 5])
        XCTAssertEqual(controller.task, Self.task)
        XCTAssertEqual(controller.baseline?.passed, 10)
        XCTAssertEqual(controller.bestOffsets, [1, -2, 3, 0.5])
        XCTAssertEqual(controller.referenceTrajectory?.frames.first?.joints.first, 2048)
        XCTAssertEqual(controller.learnedTrajectory?.frames.first?.joints.first, 2055)
        XCTAssertEqual(controller.track, .learned, "나아지면 학습 결과로 넘어가 보여 준다")
        XCTAssertEqual(controller.validation?.before.passed, 44)
        XCTAssertEqual(controller.validation?.after.passed, 58)
        XCTAssertEqual(controller.progress, 1)
    }

    func testNoImprovementSkipsValidation() async throws {
        let controller = MotionLearningController(available: true, assets: { [assets] in assets },
                                                  backend: backend(improveAt: []))
        controller.generations = 5
        controller.start()
        try await wait(controller, until: finished)
        XCTAssertEqual(controller.phase, .finished(stoppedEarly: false))
        XCTAssertNil(controller.validation)
        XCTAssertNil(controller.learnedTrajectory)
        XCTAssertEqual(controller.track, .reference)
        XCTAssertEqual(controller.visibleTrajectory, controller.referenceTrajectory)
    }

    func testStopEndsEarlyButStillValidates() async throws {
        let controller = MotionLearningController(available: true, assets: { [assets] in assets },
                                                  backend: backend(improveAt: [1]))
        controller.generations = 100
        controller.start()
        try await wait(controller) { $0.learnedTrajectory != nil }
        controller.stop()
        try await wait(controller, until: finished)
        XCTAssertEqual(controller.phase, .finished(stoppedEarly: true))
        XCTAssertLessThan(controller.history.count, 100)
        XCTAssertNotNil(controller.validation)
    }

    func testEngineFailureBecomesReadableMessage() async throws {
        let controller = MotionLearningController(available: true, assets: { [assets] in assets },
                                                  backend: backend(failStep: true))
        controller.start()
        try await wait(controller, until: finished)
        guard case .failed(let message) = controller.phase else { return XCTFail("실패여야 함") }
        XCTAssertTrue(message.contains("상태가 깨졌다"))
    }

    func testUnavailableBuildAndMissingAssets() {
        let unavailable = MotionLearningController(available: false, assets: { [assets] in assets }, backend: backend())
        unavailable.start()
        guard case .failed(let why) = unavailable.phase else { return XCTFail("실패여야 함") }
        XCTAssertTrue(why.contains("Apple Silicon"))

        let noAssets = MotionLearningController(available: true, assets: { nil }, backend: backend())
        noAssets.start()
        guard case .failed(let message) = noAssets.phase else { return XCTFail("실패여야 함") }
        XCTAssertTrue(message.contains("build-mac.sh"))
    }

    func testCancelDropsLateResults() async throws {
        let controller = MotionLearningController(available: true, assets: { [assets] in assets }, backend: backend())
        controller.generations = 100
        controller.start()
        try await wait(controller) { !$0.history.isEmpty }
        controller.cancel()
        let count = controller.history.count
        XCTAssertEqual(controller.phase, .finished(stoppedEarly: true))
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(controller.history.count, count, "멈춘 뒤에 온 결과는 버린다")
    }

    func testSelectingAnotherTargetClearsResultsAndLoadsReference() async throws {
        let controller = MotionLearningController(available: true, assets: { [assets] in assets },
                                                  backend: MotionLearningBackend(
                                                    start: { _, _ in throw MotionSimError.failed("안 씀") },
                                                    step: { _, _ in throw MotionSimError.failed("안 씀") },
                                                    evaluate: { _, _, _, _ in throw MotionSimError.failed("안 씀") },
                                                    trajectory: { config, _, _ in
                                                        Self.trajectory(marker: Double(config.page)) }))
        controller.select(MotionLearningTarget.all[1])
        XCTAssertNil(controller.referenceTrajectory)
        try await wait(controller) { $0.referenceTrajectory != nil }
        XCTAssertEqual(controller.referenceTrajectory?.frames.first?.joints.first, 2048 + 13)
        XCTAssertEqual(controller.config.page, 13)
        XCTAssertEqual(controller.phase, .idle)
    }

    // MARK: 마크다운 대본

    private nonisolated static let report = MotionScriptReport(name: "인사", keyframes: 3, steps: 3, pages: 1, seconds: 3,
                                                   peakSpeedDps: 188, joints: [1, 3, 5], warnings: [])

    private func scriptBackend(fail: String? = nil, passed: Bool = true) -> MotionLearningBackend {
        MotionLearningBackend(
            start: { _, _ in throw MotionSimError.failed("안 씀") },
            step: { _, _ in throw MotionSimError.failed("안 씀") },
            evaluate: { _, _, _, _ in throw MotionSimError.failed("안 씀") },
            trajectory: { _, _, _ in Self.trajectory(marker: 1) },
            script: { markdown, _ in
                if let fail { throw MotionSimError.failed(fail) }
                XCTAssertTrue(markdown.contains("오른팔"))
                return MotionScriptResult(report: Self.report, trajectory: Self.trajectory(marker: 9, passed: passed))
            })
    }

    func testLoadingAScriptShowsItInsteadOfTheOfficialMotion() async throws {
        let controller = MotionLearningController(available: true, assets: { [assets] in assets },
                                                  backend: scriptBackend())
        controller.loadScript("## 1초\n- 오른팔 앞으로: 90\n")
        XCTAssertTrue(controller.isLoadingScript)
        try await wait(controller) { $0.script != nil }
        XCTAssertFalse(controller.isLoadingScript)
        XCTAssertEqual(controller.script, Self.report)
        XCTAssertNil(controller.scriptError)
        XCTAssertEqual(controller.visibleTrajectory?.frames.first?.joints.first, 2057)

        // 대본에는 아직 학습이 없다.
        controller.start()
        XCTAssertEqual(controller.phase, .idle)

        // 닫으면 고른 공식 동작으로 돌아간다.
        controller.closeScript()
        XCTAssertNil(controller.script)
        try await wait(controller) { $0.referenceTrajectory != nil }
        XCTAssertEqual(controller.visibleTrajectory?.frames.first?.joints.first, 2049)
    }

    /// 변환이 끝나기 전에 다른 동작을 고르면 "변환 중" 표시가 남지 않는다(검수에서 찾은 고착).
    func testSwitchingAwayWhileAScriptConvertsClearsTheSpinner() async throws {
        var backend = scriptBackend()
        let inner = backend.script
        backend.script = { markdown, assets in
            Thread.sleep(forTimeInterval: 0.1)
            return try inner(markdown, assets)
        }
        let controller = MotionLearningController(available: true, assets: { [assets] in assets },
                                                  backend: backend)
        controller.loadScript("## 1초\n- 오른팔 앞으로: 90\n")
        XCTAssertTrue(controller.isLoadingScript)
        let other = try XCTUnwrap(MotionLearningTarget.all.first { $0 != controller.target })
        controller.select(other)
        XCTAssertFalse(controller.isLoadingScript, "새 작업이 시작되면 바로 꺼진다")
        try await wait(controller) { $0.referenceTrajectory != nil }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(controller.isLoadingScript)
        XCTAssertNil(controller.script, "버려진 변환의 결과는 화면에 오르지 않는다")
    }

    /// 원본을 기다리던 중에 부른 대본이 실패해도 뷰포트가 "불러오는 중"에 머물지 않는다.
    func testAFailedScriptStillLeavesTheOfficialMotionOnScreen() async throws {
        let controller = MotionLearningController(available: true, assets: { [assets] in assets },
                                                  backend: scriptBackend(fail: "모션: 1번째 줄: 틀림"))
        controller.loadReference()
        controller.loadScript("## 1초\n- 오른팔 허리: 20\n")   // 원본 결과를 버리게 만든다
        try await wait(controller) { $0.scriptError != nil }
        try await wait(controller) { $0.referenceTrajectory != nil }
        XCTAssertNil(controller.script)
    }

    func testUnreadableFileGetsItsOwnMessage() {
        let controller = MotionLearningController(available: true, assets: { [assets] in assets },
                                                  backend: scriptBackend())
        controller.rejectScript("파일을 읽지 못했어요.")
        XCTAssertEqual(controller.scriptError, "파일을 읽지 못했어요.")
        XCTAssertFalse(controller.isLoadingScript)
    }

    func testBadScriptKeepsTheScreenAndShowsTheReason() async throws {
        let controller = MotionLearningController(available: true, assets: { [assets] in assets },
                                                  backend: scriptBackend(fail: "모션: 2번째 줄: 모르는 관절 이름이다: 허리"))
        controller.loadReference()
        try await wait(controller) { $0.referenceTrajectory != nil }
        controller.loadScript("## 1초\n- 오른팔 허리: 20\n")
        try await wait(controller) { $0.scriptError != nil }
        XCTAssertEqual(controller.scriptError, "2번째 줄: 모르는 관절 이름이다: 허리", "엔진 탓으로 돌리지 않는다")
        XCTAssertNil(controller.script)
        XCTAssertNotNil(controller.referenceTrajectory, "보던 화면은 그대로")
        XCTAssertFalse(controller.isLoadingScript)

        // 같은 동작을 다시 고르면 오류가 지워진다.
        controller.select(controller.target)
        XCTAssertNil(controller.scriptError)
    }

    func testEmptyAndOversizedScriptsNeverReachTheEngine() {
        let controller = MotionLearningController(available: true, assets: { [assets] in assets },
                                                  backend: MotionLearningBackend(
                                                    start: { _, _ in throw MotionSimError.failed("안 씀") },
                                                    step: { _, _ in throw MotionSimError.failed("안 씀") },
                                                    evaluate: { _, _, _, _ in throw MotionSimError.failed("안 씀") },
                                                    trajectory: { _, _, _ in Self.trajectory() },
                                                    script: { _, _ in XCTFail("엔진을 부르면 안 된다"); throw CancellationError() }))
        controller.loadScript("  \n ")
        XCTAssertEqual(controller.scriptError, "대본이 비어 있어요.")
        XCTAssertFalse(controller.isLoadingScript)
        controller.loadScript(String(repeating: "가", count: MotionSim.scriptMaxBytes))
        XCTAssertTrue(controller.scriptError?.contains("너무 길어요") == true)
    }

    func testScriptStatusSentencesAndLabels() {
        let ok = MotionLearningResultPanel.scriptStatus(report: Self.report, passed: true)
        XCTAssertEqual(ok.title, "새 동작: 인사")
        XCTAssertTrue(ok.detail.contains("서서 끝나요"))
        let fell = MotionLearningResultPanel.scriptStatus(report: Self.report, passed: false)
        XCTAssertTrue(fell.detail.contains("넘어졌어요"))
        let warned = MotionScriptReport(name: "x", keyframes: 1, steps: 1, pages: 1, seconds: 1, peakSpeedDps: 300,
                                        joints: [20], warnings: ["a", "b"])
        XCTAssertTrue(MotionLearningResultPanel.scriptStatus(report: warned, passed: true).detail.contains("2건"))
        XCTAssertTrue(MotionLearningResultPanel.scriptStatus(report: warned, passed: nil).detail.contains("재생하는 중"))

        XCTAssertEqual(MotionLearningResultPanel.bodyParts(joints: [1, 3, 5]), "오른팔")
        XCTAssertEqual(MotionLearningResultPanel.bodyParts(joints: [2, 14, 20]), "왼팔, 왼 다리, 고개")
        XCTAssertEqual(MotionLearningResultPanel.bodyParts(joints: []), "없음")

        XCTAssertEqual(MotionLearningViewport.trackLabel(script: true, learned: false), "새 동작")
        XCTAssertEqual(MotionLearningViewport.trackLabel(script: false, learned: true), "학습 결과")
        XCTAssertEqual(MotionLearningViewport.phaseLabel(frame: Self.frame(0)), "자세 잡는 중")
        XCTAssertEqual(MotionLearningViewport.phaseLabel(frame: Self.frame(3)), "12번 재생")
        let scripted = MotionSimFrame(time: 1, page: 101, joints: [Double](repeating: 2048, count: 20),
                                      position: SIMD3(0, 0, 0.3), rotation: [1, 0, 0, 0, 1, 0, 0, 0, 1])
        XCTAssertEqual(MotionLearningViewport.phaseLabel(frame: scripted), "대본 재생")
    }

    func testScriptFileReaderRejectsBigAndBinaryFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("df-script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = dir.appendingPathComponent("a.md")
        try Data("## 1초\n- 오른 무릎: 10\n".utf8).write(to: good)
        XCTAssertEqual(MotionScriptLoader.readText(at: good), "## 1초\n- 오른 무릎: 10\n")
        let big = dir.appendingPathComponent("big.md")
        try Data(count: MotionSim.scriptMaxBytes + 1).write(to: big)
        XCTAssertNil(MotionScriptLoader.readText(at: big))
        let binary = dir.appendingPathComponent("bin.md")
        try Data([0xff, 0xfe, 0x00, 0xc3]).write(to: binary)
        XCTAssertNil(MotionScriptLoader.readText(at: binary))
        XCTAssertNil(MotionScriptLoader.readText(at: dir.appendingPathComponent("none.md")))
    }

    func testTargetsAreDistinct() {
        let pages = MotionLearningTarget.all.map(\.page)
        XCTAssertEqual(Set(pages).count, pages.count)
        XCTAssertFalse(pages.isEmpty)
    }

    /// 목록의 동작은 전부 검증된 기준 시나리오에 들어 있고, 원본이 시뮬에서 서서 끝난다.
    func testEveryTargetIsAReferenceScenarioThatStands() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        for target in MotionLearningTarget.all {
            let trajectory = try MotionSim.trajectory(
                page: target.page, group: target.group, offsetsDeg: nil, model: repo("models/op2/scene.xml"),
                motions: repo("research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin"))
            XCTAssertEqual(trajectory.task?.inReferenceSet, true, "\(target.page)")
            XCTAssertTrue(trajectory.passed, "\(target.page) 원본이 넘어진다")
            XCTAssertEqual(trajectory.task?.pages.last, target.page)
            XCTAssertGreaterThan(trajectory.task?.dims ?? 0, 0, "\(target.page)")
        }
    }

    // MARK: 몸통 자세

    func testIdentityBasePoseMatchesDefaultRigRotation() throws {
        let base = try XCTUnwrap(RobotBasePose(position: SIMD3(0, 0, 0.3), rotation: [1, 0, 0, 0, 1, 0, 0, 0, 1]))
        let expected = simd_float4x4(MeshRig.defaultRootRotation)
        let got = base.sceneTransform
        for column in 0..<3 {
            for rowIndex in 0..<3 {
                XCTAssertEqual(got[column][rowIndex], expected[column][rowIndex], accuracy: 1e-5)
            }
        }
        XCTAssertEqual(got.columns.3.y, 0.3, accuracy: 1e-6, "물리의 높이(z)가 화면의 y")
    }

    func testBasePoseAxisMapping() throws {
        // 앞으로 0.1, 왼쪽으로 0.2 → 화면에서는 −z 로 0.1, −x 로 0.2.
        let base = try XCTUnwrap(RobotBasePose(position: SIMD3(0.1, 0.2, 0.3), rotation: [1, 0, 0, 0, 1, 0, 0, 0, 1]))
        let p = base.sceneTransform.columns.3
        XCTAssertEqual(p.x, -0.2, accuracy: 1e-6)
        XCTAssertEqual(p.y, 0.3, accuracy: 1e-6)
        XCTAssertEqual(p.z, -0.1, accuracy: 1e-6)
        XCTAssertNil(RobotBasePose(position: SIMD3(0, 0, 0), rotation: [1, 0, 0]))
        XCTAssertNil(RobotBasePose(position: SIMD3(.nan, 0, 0), rotation: [1, 0, 0, 0, 1, 0, 0, 0, 1]))
    }

    func testPitchedForwardBodyPointsItsUpAxisForward() throws {
        // 몸통이 앞으로 90° 넘어짐: 몸통의 위(z)축이 세계의 앞(x)을 가리킨다.
        let base = try XCTUnwrap(RobotBasePose(position: SIMD3(0, 0, 0.05), rotation: [0, 0, 1, 0, 1, 0, -1, 0, 0]))
        let bodyUp = base.sceneTransform.columns.2   // 리그 자식 좌표의 z(위)
        XCTAssertEqual(bodyUp.z, -1, accuracy: 1e-6, "화면에서 앞은 −z")
        XCTAssertEqual(bodyUp.y, 0, accuracy: 1e-6)
    }

    func testPoseFromFrameClampsToRawRange() {
        var joints = [Double](repeating: 2048, count: 20)
        joints[0] = -50
        joints[19] = 9000
        joints[4] = 1000.6
        let pose = RobotPose(simFrame: MotionSimFrame(time: 0, page: 0, joints: joints, position: SIMD3(0, 0, 0.3),
                                                      rotation: [1, 0, 0, 0, 1, 0, 0, 0, 1]))
        XCTAssertEqual(pose.positions[.rShoulderPitch], 0)
        XCTAssertEqual(pose.positions[.headTilt], 4095)
        XCTAssertEqual(pose.positions[.rElbow], 1001)
        XCTAssertEqual(pose.positions.count, 20)
    }

    private func repo(_ path: String) -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<7 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(path)
    }

    /// 실제 시뮬의 선 자세를 리그에 주면 발바닥이 바닥(y=0)에 닿는다 — 좌표 변환과 모델 치수가 맞다는 뜻.
    func testSimulatedStandPutsSolesOnTheFloor() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        let rig: MeshRig
        do { rig = try MeshRig(model: RobotModelRigTests.loaded) } catch {
            throw XCTSkip("MeshRig STL 로드 실패 — 환경 의존: \(error)")
        }
        XCTAssertEqual(rig.buildSource, .urdf)
        let trajectory = try MotionSim.trajectory(
            page: 12, group: .legs, offsetsDeg: nil, model: repo("models/op2/scene.xml"),
            motions: repo("research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin"))
        // 안정화가 끝난 직후(첫 쪽이 시작되는 장)의 선 자세.
        let frame = try XCTUnwrap(trajectory.frames.first { $0.page != 0 })
        rig.apply(pose: RobotPose(simFrame: frame))
        rig.setBasePose(RobotBasePose(frame: frame))
        let clearance = try XCTUnwrap(rig.soleClearance)
        XCTAssertEqual(Double(clearance), 0, accuracy: 0.008, "발바닥이 바닥에서 8 mm 안")

        // 몸통 자세를 거두면 종전처럼 바닥에 세운다.
        rig.setBasePose(nil)
        XCTAssertNil(rig.basePose)
        XCTAssertEqual(Double(try XCTUnwrap(rig.soleClearance)), 0, accuracy: 0.002)
    }

    func testBasePoseDisablesGrounding() throws {
        let rig: MeshRig
        do { rig = try MeshRig(model: RobotModelRigTests.loaded) } catch {
            throw XCTSkip("MeshRig STL 로드 실패 — 환경 의존: \(error)")
        }
        XCTAssertEqual(rig.buildSource, .urdf)
        rig.apply(pose: .walkReady)
        let lifted = try XCTUnwrap(RobotBasePose(position: SIMD3(0, 0, 1.0), rotation: [1, 0, 0, 0, 1, 0, 0, 0, 1]))
        rig.setBasePose(lifted)
        rig.apply(pose: .walkReady)   // 자세를 다시 줘도 바닥으로 끌어내리지 않는다
        XCTAssertGreaterThan(Double(try XCTUnwrap(rig.soleClearance)), 0.5)
    }

    // MARK: 문장·그래프·재생

    func testStatusSentences() {
        let validation = MotionLearningController.Validation(before: Self.evaluation(passed: 44),
                                                             after: Self.evaluation(passed: 58))
        let better = MotionLearningResultPanel.status(phase: .finished(stoppedEarly: false), history: [], validation: validation)
        XCTAssertEqual(better.title, "끝남")
        XCTAssertTrue(better.detail.contains("44 → 58"))

        let worse = MotionLearningResultPanel.status(
            phase: .finished(stoppedEarly: true), history: [],
            validation: .init(before: Self.evaluation(passed: 50), after: Self.evaluation(passed: 41)))
        XCTAssertEqual(worse.title, "멈춤")
        XCTAssertTrue(worse.detail.contains("쓰지 않는 편"))

        let none = MotionLearningResultPanel.status(phase: .finished(stoppedEarly: false), history: [], validation: nil)
        XCTAssertTrue(none.detail.contains("찾지 못했어요"))

        let learning = MotionLearningResultPanel.status(
            phase: .learning, history: [Self.step(1, improved: false, best: 100), Self.step(2, improved: true, best: 40)],
            validation: nil)
        XCTAssertTrue(learning.detail.contains("1번"))
        XCTAssertTrue(MotionLearningResultPanel.caveat.contains("실제 로봇"))
        XCTAssertEqual(MotionLearningResultPanel.contextLabel(Self.task), "선 자세 → 9 → 12번")
    }

    func testChartNormalizationIsLogAndClamped() {
        let ys = MotionLearningCostChart.normalized([10, 100, 1000], low: 10, high: 1000)
        XCTAssertEqual(ys[0], 1, accuracy: 1e-9, "가장 좋은 값이 아래")
        XCTAssertEqual(ys[1], 0.5, accuracy: 1e-9, "로그 눈금의 가운데")
        XCTAssertEqual(ys[2], 0, accuracy: 1e-9)
        XCTAssertEqual(MotionLearningCostChart.normalized([5], low: 5, high: 5), [0.5])
        XCTAssertEqual(MotionLearningCostChart.normalized([0, -3], low: 1, high: 10), [1, 1])
    }

    /// 자세는 SwiftUI 를 거치지 않고 `show` 로 장면에 바로 간다. 타이머는 재생 중이고 창을 쓸 때만 돈다.
    func testPlaybackDrawsFramesDirectlyAndOnlyRunsWhileNeeded() async throws {
        let playback = MotionPlayback()
        let trajectory = Self.trajectory(marker: 3)
        var shown: [Double] = []
        playback.trajectory = { trajectory }
        playback.show = { shown.append($0.time) }

        playback.time = 0
        XCTAssertEqual(shown.count, 1, "위치를 직접 넣으면 그 장을 바로 그린다")
        XCTAssertFalse(playback.timerIsRunning, "멈춰 있으면 타이머가 없다")

        playback.toggle()
        XCTAssertTrue(playback.timerIsRunning)
        playback.isActive = false
        XCTAssertFalse(playback.timerIsRunning, "다른 앱으로 가면 쉰다")
        playback.isActive = true
        XCTAssertTrue(playback.timerIsRunning)

        // 장 수를 정해 두고 기다리지 않는다 — 느린 CI 러너에서는 0.3초에 3장만 그려져 실패했다
        // (2026-12-25). 타이머가 한 장이라도 더 그리면 충분하고, 넉넉히 10초까지 기다린다.
        let before = shown.count
        for _ in 0..<200 where shown.count <= before {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertGreaterThan(shown.count, before, "재생 중에는 타이머가 장을 그린다")

        playback.restart(playing: false)
        XCTAssertFalse(playback.timerIsRunning)
        let settled = shown.count
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(shown.count, settled, "멈춘 뒤에는 그리지 않는다")
    }

    func testPlaybackClockAdvancesLoopsAndIgnoresLongGaps() {
        let playback = MotionPlayback()
        let t0 = Date(timeIntervalSince1970: 1000)
        playback.tick(now: t0, duration: 1)
        XCTAssertEqual(playback.time, 0, "멈춰 있으면 가지 않는다")

        playback.toggle()
        playback.tick(now: t0, duration: 1)
        XCTAssertEqual(playback.time, 0, "첫 장은 기준만 잡는다")
        playback.tick(now: t0.addingTimeInterval(0.05), duration: 1)
        XCTAssertEqual(playback.time, 0.05, accuracy: 1e-6)
        playback.tick(now: t0.addingTimeInterval(5), duration: 1)
        XCTAssertEqual(playback.time, 0.15, accuracy: 1e-6, "가려졌다 돌아와도 0.1초만 간다")
        playback.time = 0.95
        playback.tick(now: t0.addingTimeInterval(5.1), duration: 1)
        XCTAssertEqual(playback.time, 0, "끝에 닿으면 처음으로")

        // 막대용 시계는 0.1초 넘게 움직였을 때만 따라온다. 직접 넣거나 처음으로 돌면 바로 맞춰진다.
        playback.time = 0.5
        XCTAssertEqual(playback.coarse.time, 0.5)
        playback.tick(now: t0.addingTimeInterval(5.14), duration: 1)   // 앞 장(5.1초)에서 0.04초
        XCTAssertEqual(playback.time, 0.54, accuracy: 1e-6)
        XCTAssertEqual(playback.coarse.time, 0.5, "0.1초가 안 됐으면 막대는 그대로")
        playback.tick(now: t0.addingTimeInterval(5.21), duration: 1)
        XCTAssertEqual(playback.coarse.time, 0.61, accuracy: 1e-6)

        playback.restart(playing: false)
        XCTAssertEqual(playback.coarse.time, 0)
        XCTAssertFalse(playback.isPlaying)
        XCTAssertFalse(playback.timerIsRunning)
    }
}
