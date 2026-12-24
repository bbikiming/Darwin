import XCTest
@testable import ForgeCore

/// 마크다운 동작 대본의 래퍼. 물리 없는 빌드에서는 해석(디코딩)만 확인한다.
final class MotionScriptTests: XCTestCase {

    private func repo(_ path: String) -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url.appendingPathComponent(path)
    }

    private var model: URL { repo("models/op2/scene.xml") }
    private var motions: URL {
        repo("research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin")
    }

    private let wave = """
        # 오른손 인사

        영상 설명은 무시된다.

        ## 0.8초
        - 오른팔 앞으로: 150
        - 오른 팔꿈치: 40

        ## 1.2초
        - 오른팔 옆으로: 30

        ## 3.0초
        - 선 자세로
        """

    func testResultDecodesReportAndTrajectoryFromOneObject() throws {
        let json = Data("""
        {"ok":true,"kind":"script","passed":true,"pages":[],"frame_seconds":0.032,"frames":[],
         "script":{"name":"인사","keyframes":3,"steps":4,"pages":1,"seconds":3.0,"peak_speed_dps":188.5,
                   "joints":[1,5],"warnings":["3초 · 고개 들기: 80° 는 가동 범위 밖이라 45° 로 줄였다"]}}
        """.utf8)
        let result = try JSONDecoder().decode(MotionScriptResult.self, from: json)
        XCTAssertEqual(result.report.name, "인사")
        XCTAssertEqual(result.report.steps, 4)
        XCTAssertEqual(result.report.peakSpeedDps, 188.5)
        XCTAssertEqual(result.report.joints, [1, 5])
        XCTAssertEqual(result.report.warnings.count, 1)
        XCTAssertTrue(result.trajectory.passed)
        XCTAssertNil(result.trajectory.task, "대본 재생에는 학습 과제가 없다")
    }

    func testUnavailableBuildThrows() throws {
        try XCTSkipIf(MotionSim.isAvailable, "물리 포함 빌드")
        XCTAssertThrowsError(try MotionSim.playScript(wave, model: model, motions: motions))
        XCTAssertThrowsError(try MotionSim.scriptTemplate())
    }

    func testWavePlaysAndStandsInTheRealEngine() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        let result = try MotionSim.playScript(wave, model: model, motions: motions)
        XCTAssertEqual(result.report.name, "오른손 인사")
        XCTAssertEqual(result.report.keyframes, 3)
        XCTAssertEqual(result.report.seconds, 3.0)
        XCTAssertEqual(result.report.joints, [1, 3, 5])
        XCTAssertTrue(result.report.warnings.isEmpty)
        XCTAssertTrue(result.trajectory.passed)
        XCTAssertEqual(result.trajectory.pages.map(\.page), [1, 100])
        XCTAssertGreaterThan(result.trajectory.duration, 3.0)
        // 오른 어깨(ID 1)가 실제로 올라갔다 내려온다.
        let shoulder = result.trajectory.frames.map { $0.joints[0] }
        XCTAssertGreaterThan((shoulder.max() ?? 0) - 1480, 1200)
        XCTAssertEqual(shoulder.last ?? 0, 1480, accuracy: 60)
    }

    func testScriptMistakeNamesTheLine() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        XCTAssertThrowsError(try MotionSim.playScript("## 1초\n- 허리 돌리기: 30\n", model: model, motions: motions)) { error in
            guard case MotionSimError.failed(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("2번째 줄"), why)
            XCTAssertTrue(why.contains("오른팔 앞으로"), "쓸 수 있는 이름을 알려 준다")
        }
    }

    func testTemplateIsItselfALoadableScript() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        let template = try MotionSim.scriptTemplate()
        XCTAssertTrue(template.contains("왼 무릎"))
        XCTAssertLessThan(template.utf8.count, MotionSim.scriptMaxBytes)
        let result = try MotionSim.playScript(template, model: model, motions: motions)
        XCTAssertTrue(result.trajectory.passed)
    }
}
