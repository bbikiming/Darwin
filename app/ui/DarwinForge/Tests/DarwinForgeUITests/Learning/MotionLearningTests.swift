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

    private nonisolated static func evaluation(passed: Int, total: Int = 100, tilt: Double = 30) -> MotionLearnEvaluation {
        MotionLearnEvaluation(cost: 50, total: total, passed: passed, meanSaturatedSeconds: 0.5,
                              meanMaxTiltDeg: tilt, meanMaxTorque: 2)
    }

    /// 전후 통과 수에 맞춘 짝 표. `improved`·`worsened` 를 주지 않으면 한쪽으로만 갈린 것으로 본다.
    private nonisolated static func paired(before: Int, after: Int, total: Int = 100, improved: Int? = nil,
                                           worsened: Int? = nil, verdict: MotionLearnPaired.Verdict,
                                           pText: String = "p=0.02") -> MotionLearnPaired {
        let improved = improved ?? max(after - before, 0)
        let worsened = worsened ?? max(before - after, 0)
        return MotionLearnPaired(total: total, bothPassed: before - worsened, improved: improved,
                                 worsened: worsened, bothFailed: total - before - improved,
                                 pValue: 0.02, pText: pText, verdict: verdict)
    }

    private nonisolated static func validation(before: Int, after: Int, improved: Int, worsened: Int,
                                               verdict: MotionLearnPaired.Verdict)
        -> MotionLearningController.Validation {
        .init(before: evaluation(passed: before), after: evaluation(passed: after),
              paired: paired(before: before, after: after, improved: improved, worsened: worsened,
                             verdict: verdict))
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
            compare: { _, offsets, seeds, _ in
                XCTAssertEqual(seeds, MotionLearningController.validationSeeds)
                XCTAssertEqual(offsets, [1, -2, 3, 0.5], "원본은 엔진이 같이 굴린다 — 보정만 넘긴다")
                return MotionLearnComparison(before: Self.evaluation(passed: 44),
                                             after: Self.evaluation(passed: after, tilt: 20),
                                             paired: Self.paired(before: 44, after: after, verdict: .better))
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
        XCTAssertEqual(controller.validation?.paired, Self.paired(before: 44, after: 58, verdict: .better))
        XCTAssertEqual(controller.progress, 1)
    }

    /// 검증은 흩은 씨앗 100벌이다 — 명령줄의 기본과 같다. 연속 번호 60벌은 격자 위의 표본이었다.
    /// 여기서는 상수만 고정한다. `scattered` 가 요청의 `seed_scheme` 까지 가서 다른 모델을 고르는 것은
    /// ForgeCoreTests 의 `learnCompare` 시험이 실제 엔진으로 확인한다. `MotionLearningBackend.live` 의
    /// `compare` 가 이 상수를 넘기는 한 줄은 어느 시험도 타지 않는다(이 묶음은 가짜 백엔드만 쓴다).
    func testValidationUsesAHundredScatteredModels() {
        XCTAssertEqual(MotionLearningController.validationSeeds, 100)
        XCTAssertTrue(MotionLearningController.validationScattered)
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
                                                    compare: { _, _, _, _ in throw MotionSimError.failed("안 씀") },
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
            compare: { _, _, _, _ in throw MotionSimError.failed("안 씀") },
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
                                                    compare: { _, _, _, _ in throw MotionSimError.failed("안 씀") },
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
        // 문장은 통과 수의 대소가 아니라 같은 모델끼리 짝지은 판정으로 갈린다.
        func finished(_ validation: MotionLearningController.Validation, stoppedEarly: Bool = false)
            -> (title: String, detail: String) {
            MotionLearningResultPanel.status(phase: .finished(stoppedEarly: stoppedEarly), history: [],
                                             validation: validation)
        }
        let better = finished(Self.validation(before: 44, after: 58, improved: 16, worsened: 2, verdict: .better))
        XCTAssertEqual(better.title, "끝남")
        XCTAssertTrue(better.detail.contains("44 → 58"))
        XCTAssertTrue(better.detail.contains("늘었어요"))
        XCTAssertTrue(better.detail.contains("나아진 것 16벌"))
        XCTAssertTrue(better.detail.contains("나빠진 것 2벌"))

        let worse = finished(Self.validation(before: 50, after: 41, improved: 1, worsened: 10, verdict: .worse),
                             stoppedEarly: true)
        XCTAssertEqual(worse.title, "멈춤")
        XCTAssertTrue(worse.detail.contains("50 → 41"))
        XCTAssertTrue(worse.detail.contains("쓰지 않는 편"))

        // 통과 수가 늘었어도 우연과 구분되지 않으면 늘었다고 하지 않는다.
        let unclearUp = finished(Self.validation(before: 53, after: 56, improved: 7, worsened: 4, verdict: .unclear))
        XCTAssertTrue(unclearUp.detail.contains("53 → 56"))
        XCTAssertTrue(unclearUp.detail.contains("우연과 구분되지 않아요"))
        XCTAssertTrue(unclearUp.detail.contains("나아진 것 7벌, 나빠진 것 4벌"))
        XCTAssertFalse(unclearUp.detail.contains("늘었어요"))
        XCTAssertFalse(unclearUp.detail.contains("쓰지 않는 편"))

        // 줄었으면 구분되지 않아도 권하지 않는다 — 나아졌다는 근거가 없다.
        let unclearDown = finished(Self.validation(before: 53, after: 49, improved: 3, worsened: 7, verdict: .unclear))
        XCTAssertTrue(unclearDown.detail.contains("53 → 49"))
        XCTAssertTrue(unclearDown.detail.contains("우연과 구분되지 않지만"))
        XCTAssertTrue(unclearDown.detail.contains("쓰지 않는 편"))

        let same = finished(Self.validation(before: 50, after: 50, improved: 4, worsened: 4, verdict: .unclear))
        XCTAssertEqual(same.detail, "서서 끝난 수는 50/100 로 같아요. 아래 지표에서 차이를 확인하세요.")

        XCTAssertEqual(MotionLearningResultPanel.percentRange(0.813687035...0.937458036), "81~94%")
        XCTAssertEqual(MotionLearningResultPanel.percentRange(0.8388...1), "84~100%")
        XCTAssertEqual(
            MotionLearningResultPanel.pairedLine(
                MotionLearnPaired(total: 100, bothPassed: 75, improved: 6, worsened: 14, bothFailed: 5,
                                  pValue: 0.11531829833984375, pText: "p=0.12", verdict: .unclear)),
            "같은 모델끼리: 나아짐 6 · 나빠짐 14 · 그대로 80 (p=0.12)")

        let none = MotionLearningResultPanel.status(phase: .finished(stoppedEarly: false), history: [], validation: nil)
        XCTAssertTrue(none.detail.contains("찾지 못했어요"))

        let learning = MotionLearningResultPanel.status(
            phase: .learning, history: [Self.step(1, improved: false, best: 100), Self.step(2, improved: true, best: 40)],
            validation: nil)
        XCTAssertTrue(learning.detail.contains("1번"))
        XCTAssertTrue(MotionLearningResultPanel.caveat.contains("실제 로봇"))
        XCTAssertEqual(MotionLearningResultPanel.contextLabel(Self.task), "선 자세 → 9 → 12번")
    }

    /// 확인 세트의 진행 줄: 확인을 켜지 않았으면 없고, 켰으면 다시 겨룬 횟수와 마지막 결과를 적는다.
    func testConfirmLine() {
        func step(_ generation: Int, confirm: MotionLearnConfirm?) -> MotionLearnStep {
            MotionLearnStep(generation: generation, centerCost: 50, bestCost: 40, baselineCost: 100,
                            improved: confirm?.accepted == true, sigma: 2, passRate: 0.8,
                            bestOffsetsDeg: [], state: "s", confirm: confirm)
        }
        let plain = [Self.step(1, improved: false, best: 100), Self.step(2, improved: true, best: 40)]
        XCTAssertNil(MotionLearningResultPanel.confirmLine(baseline: nil, history: plain))

        let baseline = MotionLearnConfirm(cost: 250, passed: 86, total: 100)
        XCTAssertEqual(MotionLearningResultPanel.confirmLine(baseline: baseline, history: []),
                       "확인 세트 100벌: 원본 86벌 통과 · 아직 다시 겨룬 결과가 없어요")
        XCTAssertEqual(MotionLearningResultPanel.confirmLine(baseline: baseline, history: plain),
                       "확인 세트 100벌: 원본 86벌 통과 · 아직 다시 겨룬 결과가 없어요")
        let history = [
            step(1, confirm: nil),
            step(2, confirm: MotionLearnConfirm(cost: 200, passed: 91, total: 100, accepted: true)),
            step(3, confirm: MotionLearnConfirm(cost: 400, passed: 81, total: 100, accepted: false)),
        ]
        XCTAssertEqual(MotionLearningResultPanel.confirmLine(baseline: baseline, history: history),
                       "확인 세트 100벌: 원본 86벌 통과 · 다시 겨룬 2번 중 1번 채택(마지막 81/100 기각)")
        XCTAssertEqual(MotionLearningResultPanel.confirmLine(baseline: baseline, history: Array(history.prefix(2))),
                       "확인 세트 100벌: 원본 86벌 통과 · 다시 겨룬 1번 중 1번 채택(마지막 91/100 채택)")
    }

    /// 화면의 학습은 확인 세트 100벌을 켠다(기본). 엔진이 준 기준 점수는 그대로 실어 둔다.
    func testScreenConfirmsByDefaultAndCarriesTheScore() async throws {
        let confirm = MotionLearnConfirm(cost: 250, passed: 86, total: 100)
        var fake = backend()
        fake.start = { config, _ in
            XCTAssertEqual(config.confirmSeeds, 100)
            return MotionLearnStart(task: Self.task, baseline: Self.evaluation(passed: 10, total: 13),
                                    bestCost: 100, state: "s0", confirm: confirm)
        }
        let assets = self.assets
        let controller = MotionLearningController(available: true, assets: { assets }, backend: fake)
        XCTAssertEqual(controller.config.confirmSeeds, 100)
        controller.generations = 2
        controller.start()
        try await wait(controller, until: finished)
        XCTAssertEqual(controller.baselineConfirm, confirm)
        controller.select(MotionLearningTarget.all[1])
        XCTAssertNil(controller.baselineConfirm, "동작을 바꾸면 지난 결과와 함께 지운다")
    }

    // MARK: 거울 전이

    /// 여러 스레드에서 부르는 가짜 엔진이 받은 것을 적어 두는 상자.
    private final class Calls<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [Value] = []
        func add(_ value: Value) { lock.lock(); stored.append(value); lock.unlock() }
        var values: [Value] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private nonisolated static func mirror(from: Int = 12, to: Int = 13, exact: Bool = true,
                                           before: Int = 60, after: Int = 80,
                                           verdict: MotionLearnPaired.Verdict = .better) -> MotionLearnMirror {
        let residual = MotionMirrorResidual(cells: 84, maxRaw: exact ? 6 : 75, rmsDeg: exact ? 0.48 : 1.51,
                                            otherMaxRaw: 76, exact: exact)
        let partner = MotionLearnTask(page: to, start: "stand", pages: [9, to], steps: 2, joints: [7, 8],
                                      dims: 4, inReferenceSet: true)
        guard exact else {
            return MotionLearnMirror(fromPage: from, page: to, task: partner, residual: residual,
                                     before: evaluation(passed: before))
        }
        return MotionLearnMirror(fromPage: from, page: to, task: partner, residual: residual,
                                 offsetsDeg: [2, -1, -0.5, -3], before: evaluation(passed: before),
                                 after: evaluation(passed: after),
                                 paired: paired(before: before, after: after, verdict: verdict))
    }

    /// 가짜 엔진이 받은 짝 쪽 요청 하나: 설정과 벌 수(0 이면 거울상인지만 묻는 요청).
    private struct MirrorCall: Sendable {
        let config: MotionLearnConfig
        let seeds: Int
    }

    /// 짝 쪽 비교를 세는 가짜 엔진. 고른 동작은 `page`, 자기 쪽 판정은 `own` 이다.
    /// 벌 수 0 으로 물으면 실제 엔진처럼 `result` 에서 전후 비교를 뺀 것(차이와 옮긴 보정)만 돌려준다.
    private func mirrorBackend(page: Int = 12, own: MotionLearnPaired.Verdict = .better,
                               calls: Calls<MirrorCall>,
                               result: @escaping @Sendable () throws -> MotionLearnMirror = { mirror() })
        -> MotionLearningBackend {
        var fake = backend()
        fake.start = { _, _ in
            MotionLearnStart(task: Self.task, baseline: Self.evaluation(passed: 10, total: 13),
                             bestCost: 100, state: "s0")
        }
        fake.compare = { _, _, _, _ in
            let after = own == .worse ? 30 : 58
            return MotionLearnComparison(before: Self.evaluation(passed: 44), after: Self.evaluation(passed: after),
                                         paired: Self.paired(before: 44, after: after, verdict: own))
        }
        fake.mirror = { config, offsets, seeds, _ in
            XCTAssertEqual(config.page, page)
            XCTAssertEqual(offsets, [1, -2, 3, 0.5], "학습한 쪽의 보정을 그대로 넘긴다 — 옮기는 것은 엔진이다")
            XCTAssertTrue([0, MotionLearningController.validationSeeds].contains(seeds), "\(seeds)")
            calls.add(MirrorCall(config: config, seeds: seeds))
            let full = try result()
            guard seeds == 0 else { return full }
            return MotionLearnMirror(fromPage: full.fromPage, page: full.page, task: full.task,
                                     residual: full.residual, offsetsDeg: full.offsetsDeg)
        }
        return fake
    }

    private func learned(_ target: MotionLearningTarget, backend: MotionLearningBackend) async throws
        -> MotionLearningController {
        let assets = self.assets
        let controller = MotionLearningController(available: true, assets: { assets }, backend: backend)
        controller.target = target
        controller.generations = 3
        controller.start()
        try await wait(controller, until: finished)
        return controller
    }

    func testMirrorPagesAreTheLegPairs() {
        let pairs = MotionLearningTarget.all.map { [$0.page, $0.mirrorPage ?? 0] }
        XCTAssertEqual(pairs, [[12, 13], [13, 12], [70, 71], [71, 70], [15, 0], [16, 0], [10, 0], [11, 0]])
        XCTAssertNil(MotionLearningTarget(page: 70, title: "", detail: "", group: .all).mirrorPage,
                     "다리만 바꾸는 과제에서만 옮긴다")
        XCTAssertTrue(MotionLearningController.Phase.mirrorValidating.isBusy)
    }

    /// 짝이 있는 동작은 자기 쪽 전후 비교 뒤에 짝 쪽 비교를 한 번 한다: 먼저 굴리지 않고 거울상인지 묻고(벌 수 0),
    /// 거울상이면 굴린다. 고른 배율도 같이 넘긴다.
    func testMirrorRunsOnceAfterValidation() async throws {
        let calls = Calls<MirrorCall>()
        let controller = try await learned(MotionLearningTarget.all[0], backend: mirrorBackend(calls: calls))
        XCTAssertEqual(controller.phase, .finished(stoppedEarly: false))
        XCTAssertEqual(calls.values.map(\.seeds), [0, MotionLearningController.validationSeeds])
        XCTAssertEqual(calls.values.map(\.config.timePct), [100, 100])
        XCTAssertEqual(controller.mirrorValidation, Self.mirror())
        XCTAssertNil(controller.mirrorError)
        XCTAssertFalse(controller.mirrorSkippedAsWorse)
        XCTAssertEqual(controller.validation?.after.passed, 58)
        controller.select(MotionLearningTarget.all[2])
        XCTAssertNil(controller.mirrorValidation, "동작을 바꾸면 지난 결과와 함께 지운다")

        // 학습이 재생 시간 배율을 골랐으면 짝 쪽도 그 배율로 잰다.
        let timedCalls = Calls<MirrorCall>()
        var timed = mirrorBackend(calls: timedCalls)
        timed.start = { _, _ in
            MotionLearnStart(task: Self.task, baseline: Self.evaluation(passed: 10, total: 13),
                             bestCost: 100, state: "s0", time: Self.time(pct: 70))
        }
        _ = try await learned(MotionLearningTarget.all[0], backend: timed)
        XCTAssertEqual(timedCalls.values.map(\.config.timePct), [70, 70])
    }

    /// 거울상이 아닌 쌍(킥)에서는 차이만 묻고 짝 동작을 굴리지 않는다 — 쓰지 않을 원본 100벌을 돌리지 않는다.
    func testMirrorDoesNotRollAnInexactPair() async throws {
        let calls = Calls<MirrorCall>()
        let kick = mirrorBackend(calls: calls) { Self.mirror(exact: false) }
        let controller = try await learned(MotionLearningTarget.all[0], backend: kick)
        XCTAssertEqual(controller.phase, .finished(stoppedEarly: false))
        XCTAssertEqual(calls.values.map(\.seeds), [0])
        let mirror = try XCTUnwrap(controller.mirrorValidation)
        XCTAssertFalse(mirror.residual.exact)
        XCTAssertNil(mirror.before)
        XCTAssertNil(mirror.comparison)
        XCTAssertNil(controller.mirrorError)
        XCTAssertFalse(controller.mirrorSkippedAsWorse)
    }

    /// 자기 쪽에서 나빠진 보정은 옮기지 않고, 옮기지 않았다는 것을 알린다. 구분되지 않는 보정은 옮겨서 잰다.
    func testMirrorIsSkippedWhenTheOwnResultIsWorse() async throws {
        let worse = Calls<MirrorCall>()
        let rejected = try await learned(MotionLearningTarget.all[0], backend: mirrorBackend(own: .worse, calls: worse))
        XCTAssertEqual(rejected.phase, .finished(stoppedEarly: false))
        XCTAssertEqual(rejected.validation?.paired.verdict, .worse)
        XCTAssertTrue(worse.values.isEmpty)
        XCTAssertNil(rejected.mirrorValidation)
        XCTAssertNil(rejected.mirrorError)
        XCTAssertTrue(rejected.mirrorSkippedAsWorse)
        rejected.select(MotionLearningTarget.all[2])
        XCTAssertFalse(rejected.mirrorSkippedAsWorse, "동작을 바꾸면 지난 결과와 함께 지운다")

        let unclear = Calls<MirrorCall>()
        let moved = try await learned(MotionLearningTarget.all[0],
                                      backend: mirrorBackend(own: .unclear, calls: unclear))
        XCTAssertEqual(unclear.values.map(\.seeds), [0, MotionLearningController.validationSeeds])
        XCTAssertFalse(moved.mirrorSkippedAsWorse)
    }

    /// 짝이 없는 동작(앉기 15번)에서는 부르지 않는다.
    func testMirrorIsSkippedWithoutAPartner() async throws {
        let calls = Calls<MirrorCall>()
        let sit = try XCTUnwrap(MotionLearningTarget.all.first { $0.page == 15 })
        let controller = try await learned(sit, backend: mirrorBackend(page: 15, calls: calls))
        XCTAssertEqual(controller.phase, .finished(stoppedEarly: false))
        XCTAssertNotNil(controller.validation)
        XCTAssertTrue(calls.values.isEmpty)
        XCTAssertNil(controller.mirrorValidation)
        XCTAssertNil(controller.mirrorError)
        XCTAssertFalse(controller.mirrorSkippedAsWorse)

        // 짝이 없는 동작은 자기 쪽에서 나빠져도 짝 이야기를 꺼내지 않는다.
        let worse = try await learned(sit, backend: mirrorBackend(page: 15, own: .worse, calls: calls))
        XCTAssertEqual(worse.validation?.paired.verdict, .worse)
        XCTAssertFalse(worse.mirrorSkippedAsWorse)
        XCTAssertTrue(calls.values.isEmpty)
    }

    /// 짝 쪽에서 재지 못해도 이미 나온 자기 쪽 결과는 그대로다 — 실패는 문장으로만 남는다.
    /// 연결하지 않은 백엔드(기본값)도 같은 길로 간다.
    func testMirrorFailureKeepsTheOwnResult() async throws {
        let calls = Calls<MirrorCall>()
        let failing = mirrorBackend(calls: calls) { throw MotionSimError.failed("짝 쪽을 읽지 못했다") }
        let controller = try await learned(MotionLearningTarget.all[0], backend: failing)
        XCTAssertEqual(controller.phase, .finished(stoppedEarly: false))
        XCTAssertEqual(controller.validation?.after.passed, 58)
        XCTAssertNil(controller.mirrorValidation)
        XCTAssertTrue(try XCTUnwrap(controller.mirrorError).contains("짝 쪽을 읽지 못했다"))

        let unconnected = try await learned(MotionLearningTarget.all[0], backend: backend())
        XCTAssertEqual(unconnected.phase, .finished(stoppedEarly: false))
        XCTAssertEqual(unconnected.validation?.after.passed, 58)
        XCTAssertTrue(try XCTUnwrap(unconnected.mirrorError).contains("연결되지 않았다"))
    }

    /// 짝 쪽을 재는 동안 화면을 떠나면 늦게 온 결과는 버린다.
    func testCancelDropsALateMirrorResult() async throws {
        let calls = Calls<MirrorCall>()
        let slow = mirrorBackend(calls: calls) {
            Thread.sleep(forTimeInterval: 0.15)
            return Self.mirror()
        }
        let assets = self.assets
        let controller = MotionLearningController(available: true, assets: { assets }, backend: slow)
        controller.generations = 3
        controller.start()
        try await wait(controller) { $0.phase == .mirrorValidating }
        XCTAssertNotNil(controller.validation, "자기 쪽 결과는 짝 쪽을 재는 동안 이미 보인다")
        controller.cancel()
        XCTAssertEqual(controller.phase, .finished(stoppedEarly: true))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(calls.values.map(\.seeds), [0], "떠난 뒤에는 짝 동작을 굴리지 않는다")
        XCTAssertNil(controller.mirrorValidation)
        XCTAssertNil(controller.mirrorError)
        XCTAssertNotNil(controller.validation)
    }

    func testMirrorSentences() {
        typealias Panel = MotionLearningResultPanel
        XCTAssertEqual(Panel.mirrorTitle(page: 71), "좌우 짝 동작에 옮기면 — 왼발 패스(71번)")
        XCTAssertEqual(Panel.mirrorTitle(page: 12), "좌우 짝 동작에 옮기면 — 오른발 킥(12번)")
        XCTAssertEqual(Panel.mirrorTitle(page: nil), "좌우 짝 동작에 옮기면")

        XCTAssertEqual(Panel.mirrorSentence(Self.mirror(exact: false)),
                       "두 동작이 거울상이 아니에요(다리 차이 최대 6.6°). 보정을 옮기지 않았어요.")
        let better = Panel.mirrorSentence(Self.mirror(before: 60, after: 80, verdict: .better))
        XCTAssertTrue(better.contains("60 → 80"))
        XCTAssertTrue(better.contains("늘었어요"))
        XCTAssertTrue(better.contains("나아진 것 20벌, 나빠진 것 0벌"))
        let worse = Panel.mirrorSentence(Self.mirror(before: 60, after: 40, verdict: .worse))
        XCTAssertTrue(worse.contains("60 → 40"))
        XCTAssertTrue(worse.contains("쓰지 않는 편"))
        let unclearUp = Panel.mirrorSentence(Self.mirror(before: 60, after: 63, verdict: .unclear))
        XCTAssertTrue(unclearUp.contains("우연과 구분되지 않아요"))
        XCTAssertFalse(unclearUp.contains("늘었어요"))
        let unclearDown = Panel.mirrorSentence(Self.mirror(before: 60, after: 57, verdict: .unclear))
        XCTAssertTrue(unclearDown.contains("쓰지 않는 편"))
        XCTAssertTrue(Panel.mirrorSentence(Self.mirror(before: 60, after: 60, verdict: .unclear))
            .hasSuffix("서서 끝난 수는 60/100 로 같아요."))
        // 굴리지 않은 응답(seeds 0).
        let idle = MotionLearnMirror(fromPage: 70, page: 71, task: Self.task,
                                     residual: MotionMirrorResidual(cells: 84, maxRaw: 6, rmsDeg: 0.48,
                                                                    otherMaxRaw: 76, exact: true),
                                     offsetsDeg: [0])
        XCTAssertTrue(Panel.mirrorSentence(idle).contains("아직 재지 않았어요"))

        // 학습이 재생 시간 배율을 골랐으면 짝 동작의 "후"는 배율 + 옮긴 보정이다 — 문장이 둘을 같이 적는다.
        XCTAssertTrue(better.hasPrefix("좌우를 뒤집어 옮긴 보정으로 "))
        XCTAssertEqual(Panel.mirrorSentence(Self.mirror(), timePct: 100), Panel.mirrorSentence(Self.mirror()))
        for verdict in [MotionLearnPaired.Verdict.better, .worse, .unclear] {
            let timed = Panel.mirrorSentence(Self.mirror(before: 60, after: 70, verdict: verdict), timePct: 70)
            XCTAssertTrue(timed.hasPrefix("재생 시간 배율과 옮긴 보정으로 "), timed)
            XCTAssertFalse(timed.contains("좌우를 뒤집어 옮긴 보정으로"), timed)
        }
        // 거울상이 아니면 배율과 무관하게 같은 문장이다.
        XCTAssertEqual(Panel.mirrorSentence(Self.mirror(exact: false), timePct: 70),
                       Panel.mirrorSentence(Self.mirror(exact: false)))
        XCTAssertEqual(Panel.mirrorSkippedSentence, "이 동작에서 나빠진 보정이라 좌우 짝 동작에 옮기지 않았어요.")

        // 짝 쪽을 재는 동안에도 자기 쪽 판정 문장이 보인다.
        let own = Self.validation(before: 44, after: 58, improved: 16, worsened: 2, verdict: .better)
        let busy = Panel.status(phase: .mirrorValidating, history: [], validation: own)
        XCTAssertEqual(busy.title, "좌우 짝 동작 비교 중")
        XCTAssertEqual(busy.detail, Panel.verdictSentence(own))
    }

    // MARK: 재생 시간 배율

    private nonisolated static func time(pct: Int) -> MotionLearnTime {
        MotionLearnTime(pct: pct, timesBefore: [25, 9, 9], timesAfter: pct == 100 ? [25, 9, 9] : [18, 6, 6],
                        scan: [
                            .init(pct: 70, passed: 91, total: 100, improved: 27, worsened: 0, pValue: 1e-8,
                                  clamped: false),
                            .init(pct: 100, passed: 64, total: 100, improved: 0, worsened: 0, pValue: 1,
                                  clamped: false),
                            .init(pct: 300, passed: 0, total: 0, improved: 0, worsened: 0, pValue: 1,
                                  clamped: true),
                        ])
    }

    func testTimeLabelAndDetail() {
        XCTAssertEqual(MotionLearningResultPanel.timeLabel(Self.time(pct: 70)), "×0.70 (원본보다 빠르게)")
        XCTAssertEqual(MotionLearningResultPanel.timeLabel(Self.time(pct: 150)), "×1.50 (원본보다 느리게)")
        XCTAssertEqual(MotionLearningResultPanel.timeLabel(Self.time(pct: 100)), "그대로")
        XCTAssertEqual(MotionLearningResultPanel.timeDetail(Self.time(pct: 70)),
                       "스텝 시간 25,9,9 → 18,6,6. 흔든 모델 100벌에서 서서 끝난 수가 64 → 91."
                        + " 시뮬 안의 값이에요 — 서보가 못 따라가는 구간의 거동은 모델에 없어요.")
        XCTAssertEqual(MotionLearningResultPanel.timeDetail(Self.time(pct: 100)),
                       "배율 1개를 재 봤지만 원본보다 뚜렷이 많이 서는 것이 없어 시간은 바꾸지 않았어요.")
    }

    /// 재생 기록의 표지에 재생한 배율을 싣는 가짜 엔진: 관절값 = 2048 + 배율(%) (+ 0.5 면 보정도 넣은 것).
    private func timedBackend(pct: Int?, improveAt: Set<Int>) -> MotionLearningBackend {
        var fake = backend(improveAt: improveAt)
        fake.start = { config, _ in
            XCTAssertEqual(config.timeMode, .off, "화면의 설정은 시간 배율을 켜지 않는다")
            XCTAssertEqual(config.timePct, 100)
            return MotionLearnStart(task: Self.task, baseline: Self.evaluation(passed: 10, total: 13),
                                    bestCost: 100, state: "s0", time: pct.map(Self.time(pct:)))
        }
        fake.trajectory = { config, offsets, _ in
            Self.trajectory(marker: Double(config.timePct) + (offsets == nil ? 0 : 0.5))
        }
        fake.compare = { config, offsets, _, _ in
            // 통과 수에 비교가 받은 배율을, 기울기에 보정 수를 실어 돌려준다.
            MotionLearnComparison(before: Self.evaluation(passed: 44),
                                  after: Self.evaluation(passed: config.timePct, tilt: Double(offsets.count)),
                                  paired: Self.paired(before: 44, after: config.timePct, verdict: .better))
        }
        return fake
    }

    /// 학습이 재생 시간 배율을 골랐으면, 학습 결과의 재생과 전후 비교가 그 배율로 돈다. 원본 재생은 그대로다.
    func testAdoptedTimeScaleIsPlayedAndCompared() async throws {
        let assets = self.assets
        let controller = MotionLearningController(available: true, assets: { assets },
                                                  backend: timedBackend(pct: 70, improveAt: [2]))
        controller.generations = 3
        controller.start()
        try await wait(controller, until: finished)
        XCTAssertEqual(controller.phase, .finished(stoppedEarly: false))
        XCTAssertEqual(controller.learnedTime, Self.time(pct: 70))
        XCTAssertEqual(controller.referenceTrajectory?.frames.first?.joints.first, 2048 + 100)
        XCTAssertEqual(controller.learnedTrajectory?.frames.first?.joints.first, 2048 + 70.5)
        XCTAssertEqual(controller.bestOffsets, [1, -2, 3, 0.5])
        XCTAssertEqual(controller.validation?.after.passed, 70, "비교도 고른 배율로 한다")
        controller.select(MotionLearningTarget.all[1])
        XCTAssertNil(controller.learnedTime, "동작을 바꾸면 지난 결과와 함께 지운다")
    }

    /// 보정을 하나도 못 찾아도, 시간만 바꾼 동작을 보여 주고 원본과 견준다(보정 0).
    func testAdoptedTimeScaleAloneIsStillValidated() async throws {
        let assets = self.assets
        let controller = MotionLearningController(available: true, assets: { assets },
                                                  backend: timedBackend(pct: 70, improveAt: []))
        controller.generations = 2
        controller.start()
        try await wait(controller, until: finished)
        XCTAssertEqual(controller.phase, .finished(stoppedEarly: false))
        XCTAssertEqual(controller.bestOffsets, [0, 0, 0, 0])
        XCTAssertEqual(controller.learnedTrajectory?.frames.first?.joints.first, 2048 + 70)
        XCTAssertEqual(controller.track, .learned)
        XCTAssertEqual(controller.validation?.after.passed, 70)
        XCTAssertEqual(controller.validation?.after.meanMaxTiltDeg, 4, "보정 0 을 과제의 변수 수만큼 넘긴다")
    }

    /// 배율을 훑었지만 원본을 그대로 둔 학습과, 시간 배율을 끈 학습은 예전과 똑같이 돈다.
    func testKeptOrDisabledTimeScaleChangesNothing() async throws {
        let assets = self.assets
        for pct in [Int?.none, 100] {
            let controller = MotionLearningController(available: true, assets: { assets },
                                                      backend: timedBackend(pct: pct, improveAt: []))
            XCTAssertEqual(controller.config.timeMode, .off)
            controller.generations = 2
            controller.start()
            try await wait(controller, until: finished)
            XCTAssertEqual(controller.learnedTime?.pct, pct)
            XCTAssertEqual(controller.bestOffsets, [])
            XCTAssertNil(controller.learnedTrajectory)
            XCTAssertNil(controller.validation, "나아진 것이 없으면 비교하지 않는다")
            XCTAssertEqual(controller.track, .reference)
        }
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
