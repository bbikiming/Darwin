import ForgeCore
import XCTest
@testable import DarwinForgeUI

/// 앱 번들에 든 시뮬레이션 자료가 원본과 같은지, 그리고 그 자료로 실제로 돌아가는지.
/// 자료는 scripts/build-mac.sh 가 복사하는 산출물이라, 없으면(스크립트를 안 거친 빌드) 건너뛴다.
final class MotionSimBundleTests: XCTestCase {

    private var repoRoot: URL {
        var url = URL(fileURLWithPath: #filePath)   // …/app/ui/DarwinForge/Tests/DarwinForgeUITests/Motion/X.swift
        for _ in 0..<7 { url.deleteLastPathComponent() }
        return url
    }

    private func bundledAssets() throws -> MotionSimAssets {
        if let assets = MotionSimAssets.bundled() { return assets }
        // `swift test` 에서는 앱의 번들 탐색이 리소스 번들을 못 찾는다. 시험 번들 옆에 빌드된 것을 직접 본다.
        let built = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("DarwinForge_DarwinForgeUI.bundle/Simulation")
        let assets = MotionSimAssets(model: built.appendingPathComponent("scene.xml"),
                                     motions: built.appendingPathComponent("motion_4096.bin"))
        try XCTSkipUnless(FileManager.default.fileExists(atPath: assets.model.path),
                          "번들에 시뮬레이션 자료 없음 (build-mac.sh 를 거치지 않은 빌드)")
        return assets
    }

    func testBundledMotionFileMatchesOfficialByteForByte() throws {
        let assets = try bundledAssets()
        let official = repoRoot.appendingPathComponent(
            "research/robotis-official/ROBOTIS-OP2/op2_manager/config/motion_4096.bin")
        XCTAssertEqual(try Data(contentsOf: assets.motions), try Data(contentsOf: official))
    }

    /// 번들의 모델은 메시 폴더를 가리키는 한 줄만 원본과 다르다.
    func testBundledModelDiffersFromSourceOnlyInMeshDirectory() throws {
        let assets = try bundledAssets()
        let dir = assets.model.deletingLastPathComponent()
        let source = repoRoot.appendingPathComponent("models/op2")
        XCTAssertEqual(try Data(contentsOf: assets.model),
                       try Data(contentsOf: source.appendingPathComponent("scene.xml")))
        let bundled = try String(contentsOf: dir.appendingPathComponent("op2.xml"), encoding: .utf8)
            .components(separatedBy: "\n")
        let original = try String(contentsOf: source.appendingPathComponent("op2.xml"), encoding: .utf8)
            .components(separatedBy: "\n")
        XCTAssertEqual(bundled.count, original.count)
        let differing = zip(bundled, original).filter { $0 != $1 }
        XCTAssertEqual(differing.count, 1)
        XCTAssertTrue(differing.first?.0.contains("meshdir=\"../Meshes\"") ?? false)
    }

    /// 모델이 부르는 메시가 모두 옆 폴더(Meshes)에 있다.
    func testEveryMeshTheModelNeedsIsBundled() throws {
        let assets = try bundledAssets()
        let dir = assets.model.deletingLastPathComponent()
        let xml = try String(contentsOf: dir.appendingPathComponent("op2.xml"), encoding: .utf8)
        let regex = try NSRegularExpression(pattern: "file=\"([^\"]+\\.stl)\"")
        let names = regex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)).compactMap {
            Range($0.range(at: 1), in: xml).map { String(xml[$0]) }
        }
        XCTAssertGreaterThan(names.count, 10)
        let meshes = dir.deletingLastPathComponent().appendingPathComponent("Meshes")
        for name in Set(names) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: meshes.appendingPathComponent(name).path), name)
        }
    }

    func testLicensesShipWithTheBundle() throws {
        let dir = try bundledAssets().model.deletingLastPathComponent()
        for name in ["LICENSE-MuJoCo.txt", "THIRD_PARTY_NOTICES-MuJoCo.md", "LICENSE-ROBOTIS-OP2.txt"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path), name)
        }
    }

    /// 끝에서 끝까지: 번들의 자료만으로 공식 12번(오른발 차기)을 돌린다.
    func testBundledAssetsActuallyRunASimulation() throws {
        try XCTSkipUnless(MotionSim.isAvailable, "물리 없는 빌드")
        let assets = try bundledAssets()
        let report = try MotionSim.checkOfficialPage(12, model: assets.model, motions: assets.motions)
        XCTAssertTrue(report.passed)
        XCTAssertTrue(report.trustworthy)
        // 저장소의 원본 모델로 돌린 것과 숫자가 같다 — 메시 경로만 다르고 물리는 같다.
        let source = try MotionSim.checkOfficialPage(
            12, model: repoRoot.appendingPathComponent("models/op2/scene.xml"), motions: assets.motions)
        XCTAssertEqual(report, source)
    }
}
