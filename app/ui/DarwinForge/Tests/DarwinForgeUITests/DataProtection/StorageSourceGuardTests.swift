import Foundation
import XCTest
@testable import DarwinForgeUI

/// **A01 리뷰 수정** — 소스 수준 가드.
///
/// 실행 중인 앱이 같은 운영 저장소에 계속 쓰므로 "테스트 전후 운영 저장소가 같다"를 해시로
/// 단정할 수 없다(무관한 변화에 깨진다). 대신 격리의 **전제**를 소스에서 직접 확인한다:
///
/// 1. Application Support 경로를 계산하는 코드는 `DarwinForgeDataRoot` 한 곳뿐이다.
///    (`testEveryDefaultStorageLocationIsUnderTheTestRoot` 는 누군가 목록에 추가해 준
///    위치만 본다 — 새 기록기가 경로를 직접 계산하면 그 테스트는 모른다.)
/// 2. 앱 진입점은 어떤 저장소보다 먼저 운영 루트를 고정한다.
final class StorageSourceGuardTests: XCTestCase {

    /// `<package>/Sources` — 이 테스트 파일 위치에서 거슬러 올라가 찾는다.
    private func sourcesDirectory() throws -> URL {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("Sources", isDirectory: true)
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("Package.swift").path),
               FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            dir = dir.deletingLastPathComponent()
        }
        throw XCTSkip("패키지 Sources 디렉터리를 찾지 못했다(소스 없이 테스트 번들만 실행 중)")
    }

    private func swiftFiles(under dir: URL) -> [URL] {
        let enumerator = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)
        return (enumerator?.compactMap { $0 as? URL } ?? []).filter { $0.pathExtension == "swift" }
    }

    /// 주석을 뺀 코드 줄(줄 주석만 걸러도 충분하다 — 이 리포는 블록 주석을 쓰지 않는다).
    private func codeLines(of url: URL) throws -> [(number: Int, text: String)] {
        try String(contentsOf: url, encoding: .utf8)
            .components(separatedBy: "\n").enumerated()
            .map { (number: $0.offset + 1, text: $0.element) }
            .filter { !$0.text.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
    }

    /// 운영 저장소 경로를 **직접 계산하는** 코드는 `DarwinForgeDataRoot.swift` 밖에 없어야 한다.
    func testOnlyDataRootComputesTheApplicationSupportPath() throws {
        let sources = try sourcesDirectory()
        let forbidden = [".applicationSupportDirectory", "NSSearchPathForDirectoriesInDomains",
                         "NSApplicationSupportDirectory", "\"Library/Application Support"]
        var offenders: [String] = []
        var sawTheAllowedFile = false
        for file in swiftFiles(under: sources) {
            if file.lastPathComponent == "DarwinForgeDataRoot.swift" {
                // 양성 대조: 금지어가 실제로 검출되는 형태인지(스캔이 공허하지 않은지).
                sawTheAllowedFile = try codeLines(of: file)
                    .contains { $0.text.contains(".applicationSupportDirectory") }
                continue
            }
            for line in try codeLines(of: file) where forbidden.contains(where: line.text.contains) {
                offenders.append("\(file.lastPathComponent):\(line.number): "
                                 + line.text.trimmingCharacters(in: .whitespaces))
            }
        }
        XCTAssertTrue(sawTheAllowedFile, "스캔이 DarwinForgeDataRoot.swift 의 경로 계산을 찾지 못했다")
        XCTAssertEqual(offenders, [],
                       "저장 경로는 DarwinForgeDataRoot.defaultRoot() 를 거쳐야 한다 — 직접 계산하면 "
                       + "테스트가 운영 저장소에 쓴다")
    }

    /// 앱 진입점이 첫 저장소 접근(`WalkTrialStore.shared`)보다 **먼저** 운영 루트를 고정한다.
    /// 순서가 뒤집히면 고정은 이미 결정된 루트를 바꾸지 못한다.
    func testAppEntryPointPinsOperatingRootBeforeTouchingAnyStore() throws {
        let appFile = try sourcesDirectory()
            .appendingPathComponent("DarwinForgeApp/DarwinForgeApp.swift")
        let code = try codeLines(of: appFile).map(\.text).joined(separator: "\n")
        let pin = try XCTUnwrap(code.range(of: "DarwinForgeDataRoot.pinOperatingRoot()"),
                                "앱 진입점이 운영 루트를 고정하지 않는다")
        let firstStore = try XCTUnwrap(code.range(of: "WalkTrialStore.shared"))
        XCTAssertLessThan(pin.lowerBound, firstStore.lowerBound,
                          "운영 루트 고정이 첫 저장소 접근보다 뒤에 있다")
    }
}
