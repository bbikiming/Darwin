import XCTest
@testable import ForgeCore

/// 물리 시뮬레이션 래퍼(`fc_sim_run`). 물리 없이 빌드한 곳(인텔·CI)에서는 "없음"만 확인한다.
final class MotionSimTests: XCTestCase {

    private func repo(_ path: String) -> URL {
        var url = URL(fileURLWithPath: #filePath)   // …/app/ui/DarwinForge/Tests/ForgeCoreTests/X.swift
        for _ in 0..<6 { url.deleteLastPathComponent() }   // → 저장소 루트
        return url.appendingPathComponent(path)
    }

    private var model: URL { repo("models/op2/scene.xml") }
    private var motions: URL {
        repo("research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin")
    }

    /// 어느 빌드에서든 응답은 JSON 이고, 쓰레기 요청에 죽지 않는다.
    func testGarbageRequestReturnsJSONError() throws {
        for request in ["", "not json", "{\"kind\":\"nope\"}"] {
            let data = Data(try MotionSim.runJSON(request).utf8)
            let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(object["ok"] as? Bool, false, request)
        }
    }

    func testUnavailableBuildThrowsUnavailable() throws {
        try XCTSkipIf(MotionSim.isAvailable, "물리 포함 빌드")
        XCTAssertThrowsError(try MotionSim.mujocoVersion()) { error in
            XCTAssertEqual(error as? MotionSimError, .unavailable)
        }
    }

    func testVersion() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        XCTAssertEqual(try MotionSim.mujocoVersion(), "4.2.0")
    }

    /// 오른발 차기(12): 준비 자세(9) 다음에 재생되고 서서 끝난다.
    func testOfficialKickStaysUpright() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        let report = try MotionSim.checkOfficialPage(12, model: model, motions: motions)
        XCTAssertTrue(report.passed)
        XCTAssertTrue(report.trustworthy)
        XCTAssertTrue(report.inReferenceSet)
        XCTAssertEqual(report.start, "stand")
        XCTAssertEqual(report.pages.map(\.page), [9, 12])
        XCTAssertEqual(report.pages.last?.name, "rk")
        let kick = try XCTUnwrap(report.pages.last)
        XCTAssertGreaterThan(kick.seconds, 0.5)
        XCTAssertLessThan(kick.maxTiltDeg, 45)
        XCTAssertGreaterThan(kick.endHeight, 0.25)
    }

    /// 일어서기(10)는 엎드린 자세에서 시작한다.
    func testGetUpStartsProne() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        let report = try MotionSim.checkOfficialPage(10, model: model, motions: motions)
        XCTAssertEqual(report.start, "prone")
        XCTAssertTrue(report.passed)
    }

    /// 넘어짐은 오류가 아니라 결과다 — 눕기(90)는 서서 끝나지 않는다.
    func testLyingDownIsAResultNotAnError() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        let report = try MotionSim.checkOfficialPage(90, model: model, motions: motions)
        XCTAssertFalse(report.passed)
        XCTAssertEqual(report.pages.last?.upright, false)
    }

    func testFailuresCarryTheReason() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        let missing = URL(fileURLWithPath: "/nonexistent/scene.xml")
        XCTAssertThrowsError(try MotionSim.checkOfficialPage(12, model: missing, motions: motions)) { error in
            guard case .failed(let why)? = error as? MotionSimError else { return XCTFail("\(error)") }
            XCTAssertFalse(why.isEmpty)
        }
        // 빈 쪽.
        XCTAssertThrowsError(try MotionSim.checkOfficialPage(200, model: model, motions: motions))
    }

    func testSweepOfReferenceScenarios() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        let sweep = try MotionSim.sweep(model: model, motions: motions)
        XCTAssertEqual(sweep.total, 22)
        XCTAssertEqual(sweep.passed, 22)
        XCTAssertEqual(sweep.errors, 0)
        XCTAssertEqual(sweep.scenarios.count, 22)
    }
}
