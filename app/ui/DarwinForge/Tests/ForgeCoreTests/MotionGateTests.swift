import XCTest
@testable import ForgeCore

/// 앱 안의 모션 게이트 (`fc_motion_validate`) — cargo 서브프로세스 없이 CLI·MCP 와
/// 같은 리포트를 내는지.
final class MotionGateTests: XCTestCase {

    /// `app/core/forge-core/tests/fixtures/<name>` — Rust 세 crate 가 쓰는 것과 같은 파일.
    private func fixture(_ name: String) throws -> String {
        var url = URL(fileURLWithPath: #filePath)   // …/app/ui/DarwinForge/Tests/ForgeCoreTests/X.swift
        for _ in 0..<5 { url.deleteLastPathComponent() }   // → …/app
        url.appendPathComponent("core/forge-core/tests/fixtures/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func trimmed(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 골든 일치 — Swift → FFI 가 CLI(`--json`)·MCP(`format=json`) 와 같은 바이트를 낸다.
    func testFFIReportMatchesGoldenByteForByte() throws {
        let request = try fixture("gate_golden_request.json")
        let golden = try fixture("gate_golden_report.json")
        XCTAssertEqual(try MotionGate.validateJSON(request), trimmed(golden))
    }

    /// 골든 리포트가 Swift 미러로 빠짐없이 읽힌다 — 필드 이름이 어긋나면 여기서 깨진다.
    func testGoldenReportDecodesIntoSwiftMirror() throws {
        let data = try XCTUnwrap(try fixture("gate_golden_report.json").data(using: .utf8))
        let report = try JSONDecoder().decode(MotionGateReport.self, from: data)
        XCTAssertEqual(report.schema, MotionGateReport.supportedSchema)
        XCTAssertEqual(report.verdict, .blocked)
        // 진입 소견은 권고 구간이 없다 — 픽스처의 6.25 raw/ms 진입도 하드 (종전 5 / 3).
        XCTAssertEqual(report.hardCount, 6)
        XCTAssertEqual(report.advisoryCount, 2)
        // 세 페이지 묶음 — 둘째·셋째 페이지의 출발점은 주어진 자세가 아니다.
        XCTAssertFalse(report.entryChecked)
        XCTAssertEqual(report.pages.map(\.pageId), [100, 101, 102])
        XCTAssertEqual(report.pages.map(\.safetyClass), [.caution, .highRisk, .safe])
        XCTAssertEqual(report.hardFindings.count, report.hardCount)
        XCTAssertEqual(report.advisoryFindings.count, report.advisoryCount)
        // 모든 규칙이 한 번씩은 Swift enum 으로 디코딩됐다.
        let rules = Set(report.findings.map(\.rule))
        XCTAssertEqual(rules, [.cautionClass, .entryJump, .velocity, .jointLimit, .zeroMsJump, .highRisk])
        let entry = try XCTUnwrap(report.hardFindings.first { $0.rule == .entryJump })
        XCTAssertEqual(entry.step, 0)
        XCTAssertEqual(entry.joint, 2)
        XCTAssertEqual(entry.value, 15.625)
        XCTAssertEqual(entry.limit, 5.2)
        XCTAssertTrue(report.findings.filter { $0.rule == .entryJump }.allSatisfy(\.isHard))
        XCTAssertFalse(report.isBlockedOnlyByHighRiskConfirmation)
    }

    /// Swift 가 만든 요청(MotionDoc + 옵션)이 손으로 쓴 골든 요청과 같은 판정을 받는다 —
    /// 요청 인코딩(특히 current_pose 슬롯 배치)이 Rust 가 기대하는 모양인지.
    func testSwiftBuiltRequestGetsTheGoldenVerdict() throws {
        let requestData = try XCTUnwrap(try fixture("gate_golden_request.json").data(using: .utf8))
        struct GoldenRequest: Decodable { let motion: MotionDoc }
        let doc = try JSONDecoder().decode(GoldenRequest.self, from: requestData).motion
        XCTAssertEqual(doc.pages.map(\.safetyClass), [.caution, .highRisk, .safe])

        var pose: [JointID: Int] = [:]
        for j in JointID.allCases { pose[j] = 2048 }
        pose[.rShoulderPitch] = 2100
        pose[.lShoulderPitch] = 48
        pose[.rShoulderRoll] = 1248

        let report = try MotionGate.validate(doc, options: MotionGateOptions(currentPose: pose))
        let goldenData = try XCTUnwrap(try fixture("gate_golden_report.json").data(using: .utf8))
        XCTAssertEqual(report, try JSONDecoder().decode(MotionGateReport.self, from: goldenData))
    }

    /// 수용 기준: PATH 에 cargo 가 없어도 앱이 검증한다. FFI 는 프로세스를 띄우지 않는다.
    func testValidatesWithNoCargoOnPath() throws {
        let saved = ProcessInfo.processInfo.environment["PATH"]
        setenv("PATH", "/nonexistent-a02", 1)
        defer {
            if let saved { setenv("PATH", saved, 1) } else { unsetenv("PATH") }
        }
        // 전제: 정말로 cargo 를 찾을 수 없는 환경이다.
        let which = Process()
        which.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        which.arguments = ["cargo", "--version"]
        which.standardOutput = Pipe()
        which.standardError = Pipe()
        try which.run()
        which.waitUntilExit()
        XCTAssertNotEqual(which.terminationStatus, 0, "precondition: cargo must not resolve")

        var page = MotionPage(id: 100, name: "limit")
        page.steps[0].positions[Int(JointID.headTilt.rawValue)] = 3000   // ±45° 밖
        let report = try MotionGate.validate(page: page)
        XCTAssertTrue(report.isBlocked)
        XCTAssertEqual(report.hardFindings.map(\.rule), [.jointLimit])
    }

    func testNeutralPagePassesAndReportsEntryNotChecked() throws {
        let report = try MotionGate.validate(page: MotionPage(id: 1, name: "ok"))
        XCTAssertEqual(report.verdict, .pass)
        XCTAssertFalse(report.isBlocked)
        XCTAssertFalse(report.entryChecked, "현재 자세를 주지 않았으니 진입은 보지 않았다")
    }

    func testHighRiskNeedsConfirmationAndConfirmationOnlyLiftsThat() throws {
        var page = MotionPage(id: 12, name: "kick", safetyClass: .highRisk)
        let unconfirmed = try MotionGate.validate(page: page)
        XCTAssertTrue(unconfirmed.isBlocked)
        XCTAssertTrue(unconfirmed.isBlockedOnlyByHighRiskConfirmation)

        let confirmed = try MotionGate.validate(page: page, options: MotionGateOptions(confirmRisk: true))
        XCTAssertFalse(confirmed.isBlocked)
        XCTAssertEqual(confirmed.advisoryFindings.map(\.rule), [.highRisk])

        // 다른 하드 소견이 섞이면 "확인으로 풀 수 있음" 이 아니다.
        page.steps[0].positions[Int(JointID.headTilt.rawValue)] = 3000
        let mixed = try MotionGate.validate(page: page)
        XCTAssertFalse(mixed.isBlockedOnlyByHighRiskConfirmation)
        let mixedConfirmed = try MotionGate.validate(page: page, options: MotionGateOptions(confirmRisk: true))
        XCTAssertTrue(mixedConfirmed.isBlocked, "확인은 관절 한계를 풀지 못한다")
    }

    func testEmptyMotionAndGarbageAreErrorsNotPasses() {
        XCTAssertThrowsError(try MotionGate.validate(MotionDoc(pages: []))) { error in
            XCTAssertEqual(error as? MotionGateError, .ffi(.invalid))
        }
        XCTAssertThrowsError(try MotionGate.validateJSON("not json")) { error in
            XCTAssertEqual(error as? MotionGateError, .ffi(.codec))
        }
    }

    /// 범위를 벗어난 현재 자세 값은 "모름" 으로 보낸다 (null) — 가짜 값으로 진입 검사를
    /// 통과시키지 않는다.
    func testOutOfRangePoseValuesAreSentAsUnknown() throws {
        let json = try MotionGate.requestJSON(
            MotionDoc(pages: [MotionPage()]),
            options: MotionGateOptions(currentPose: [.rShoulderPitch: 70000, .lShoulderPitch: 2048]))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let options = try XCTUnwrap(obj["options"] as? [String: Any])
        let pose = try XCTUnwrap(options["current_pose"] as? [Any])
        XCTAssertEqual(pose.count, 31)
        XCTAssertTrue(pose[1] is NSNull)
        XCTAssertEqual(pose[2] as? Int, 2048)
        XCTAssertTrue(pose[0] is NSNull)
        XCTAssertNil(options["entry_max_delta_raw"], "nil 옵션은 키를 넣지 않는다")
    }

    // MARK: - safety_class 왕복

    func testSafetyClassRoundTripsThroughJSON() throws {
        let doc = MotionDoc(pages: [
            MotionPage(id: 1, name: "a", safetyClass: .safe),
            MotionPage(id: 2, name: "b", safetyClass: .caution),
            MotionPage(id: 3, name: "c", safetyClass: .highRisk),
        ])
        let json = try doc.toJSON()
        XCTAssertTrue(json.contains("\"safety_class\" : \"HighRisk\""), json)
        XCTAssertEqual(try MotionDoc.from(json: json), doc)
    }

    /// 옛 파일(키 없음)은 Safe 로 읽는다 — Rust 의 `#[serde(default)]` 와 같은 규칙.
    func testMissingSafetyClassDecodesAsSafe() throws {
        let json = try MotionDoc(pages: [MotionPage(id: 1, name: "old", safetyClass: .highRisk)]).toJSON()
        let stripped = json.replacingOccurrences(
            of: #",\s*"safety_class"\s*:\s*"HighRisk""#, with: "", options: .regularExpression)
        XCTAssertFalse(stripped.contains("safety_class"))
        XCTAssertEqual(try MotionDoc.from(json: stripped).pages[0].safetyClass, .safe)
    }

    /// 모르는 분류 값은 Safe 로 낮춰 읽지 않고 실패한다.
    func testUnknownSafetyClassFailsToDecode() throws {
        let json = try MotionDoc(pages: [MotionPage(id: 1, name: "x", safetyClass: .highRisk)]).toJSON()
            .replacingOccurrences(of: "\"HighRisk\"", with: "\"Extreme\"")
        XCTAssertThrowsError(try MotionDoc.from(json: json))
    }

    /// Rust 가 HighRisk 로 내보낸 페이지가 Swift 를 거쳐도 HighRisk 로 게이트에 걸린다 —
    /// 종전에는 Swift 가 필드를 버려서 Rust 가 Safe 로 다시 채웠다.
    func testHighRiskSurvivesASwiftRoundTripIntoTheGate() throws {
        let rustJSON = try fixture("gate_golden_request.json")
        struct GoldenRequest: Decodable { let motion: MotionDoc }
        let doc = try JSONDecoder().decode(GoldenRequest.self, from: Data(rustJSON.utf8)).motion
        let reencoded = try MotionDoc.from(json: try doc.toJSON())
        let highRiskPage = try XCTUnwrap(reencoded.pages.first { $0.id == 101 })
        let report = try MotionGate.validate(page: highRiskPage)
        XCTAssertTrue(report.isBlockedOnlyByHighRiskConfirmation)
    }
}
