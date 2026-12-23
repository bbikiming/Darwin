import Foundation
import XCTest
@testable import DarwinForgeUI

/// **A01 리뷰 수정** — 데이터 뷰가 세션 파일을 다루는 두 경로.
///
/// 1. 헤더 로드: 실기 세션은 보존 한도가 없어 계속 쌓인다. 헤더를 얻자고 파일을 통째로
///    읽지 않는다(첫 줄만).
/// 2. 삭제: 실기 세션은 앱이 지우지 않는다 — 그리고 지우지 않았으면 "삭제됨" 감사 기록도
///    남기지 않는다.
@MainActor
final class WalkSessionBrowsingTests: XCTestCase {

    private var root: URL!

    override func setUp() async throws {
        try await super.setUp()
        root = try DataProtectionFixtures.makeTempRoot("browse")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    @discardableResult
    private func writeSession(preset: String, isReal: Bool, samples: Int = 2) throws -> WalkSessionLogger {
        let logger = try WalkSessionLogger(preset: preset, intensityLevel: 1, appVersion: "test",
                                           isRealRobot: isReal, storageRoot: root)
        for i in 0..<samples { logger.append(DataProtectionFixtures.makeSample(t: Double(i) * 100)) }
        try logger.writeSummary(DataProtectionFixtures.makeSummary(id: logger.sessionId, preset: preset))
        logger.close(endReason: "userStop")
        return logger
    }

    // MARK: - 헤더 로드

    func testLoadHeadersByIdCoversRealAndFlatDirectories() throws {
        let real = try writeSession(preset: "slowWalk", isReal: true)
        let sim = try writeSession(preset: "march", isReal: false)
        // 헤더가 아닌 파일·빈 파일은 건너뛴다(전체 로드를 깨지 않는다).
        let dir = WalkSessionStore.directory(root: root)
        try Data().write(to: dir.appendingPathComponent("empty.jsonl"))
        try Data("not json\n".utf8).write(to: dir.appendingPathComponent("garbage.jsonl"))

        let headers = WalkSessionStore.loadHeadersById(root: root)

        XCTAssertEqual(Set(headers.keys), [real.sessionId, sim.sessionId])
        XCTAssertEqual(headers[real.sessionId]?.isRealRobot, true)
        XCTAssertEqual(headers[real.sessionId]?.preset, "slowWalk")
        XCTAssertEqual(headers[sim.sessionId]?.isRealRobot, false)
        XCTAssertEqual(WalkSessionStore.loadHeader(forSessionId: real.sessionId, root: root)?.preset,
                       "slowWalk")
        XCTAssertNil(WalkSessionStore.loadHeader(forSessionId: "no-such-session", root: root))
    }

    /// 헤더는 **첫 줄만** 읽어 얻는다: 첫 줄 뒤가 줄바꿈 없는 거대한 덩어리여도 헤더가 나온다.
    /// 256MB 를 sparse 로 늘려(디스크를 실제로 쓰지 않는다) 본문 크기와 무관함을 확인한다.
    func testHeaderLoadDoesNotDependOnBodySize() throws {
        let logger = try writeSession(preset: "march", isReal: true, samples: 1)
        let handle = try FileHandle(forWritingTo: logger.filePath)
        try handle.truncate(atOffset: 256 * 1024 * 1024)
        try handle.close()

        let started = Date()
        let header = WalkSessionStore.loadHeadersById(root: root)[logger.sessionId]
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(header?.preset, "march")
        // 넉넉한 상한 — 첫 줄(수백 바이트)만 읽으면 ms 단위다. 256MB 를 올려 쪼개면 초 단위.
        XCTAssertLessThan(elapsed, 1.0, "헤더 로드가 파일 본문 크기에 비례한다 (\(elapsed)s)")
    }

    // MARK: - 삭제

    /// 실기 세션 삭제 요청: 파일은 그대로, **삭제 이벤트도 남지 않는다**.
    func testRefusedRealSessionDeleteLeavesNoDeletedAuditEvent() throws {
        let real = try writeSession(preset: "march", isReal: true)
        let harness = RecordingHarness()

        let result = WalkDataView.performDelete(sessionId: real.sessionId, harness: harness, root: root)

        // 경로는 심볼릭 링크(`/var` ↔ `/private/var`) 표기가 달라질 수 있어 풀어서 비교한다.
        guard case .refusedRealRobot(let kept) = result else {
            return XCTFail("실기 세션 삭제가 거부되지 않았다: \(result)")
        }
        XCTAssertEqual(kept.resolvingSymlinksInPath().path, real.filePath.resolvingSymlinksInPath().path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: real.filePath.path), "실기 세션이 지워졌다")
        XCTAssertFalse(harness.events.contains { $0.kind == .walklabDataSessionDeleted },
                       "지우지 않은 세션에 '삭제됨' 감사 기록이 남았다")
    }

    /// 시뮬 세션은 지워지고, 그때만 삭제 이벤트가 남는다(양성 대조).
    func testSimulatedSessionDeleteRemovesFilesAndRecordsEvent() throws {
        let sim = try writeSession(preset: "march", isReal: false)
        let summary = sim.filePath.deletingPathExtension().appendingPathExtension("summary.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: summary.path), "precondition")
        let harness = RecordingHarness()

        let result = WalkDataView.performDelete(sessionId: sim.sessionId, harness: harness, root: root)

        XCTAssertEqual(result, .deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sim.filePath.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: summary.path))
        XCTAssertEqual(harness.events.filter { $0.kind == .walklabDataSessionDeleted }.count, 1)
    }

    func testDeleteOfUnknownSessionRecordsNothing() {
        let harness = RecordingHarness()
        XCTAssertEqual(
            WalkDataView.performDelete(sessionId: "1999-01-01T00-00-00.000Z-none",
                                       harness: harness, root: root),
            .notFound)
        XCTAssertTrue(harness.events.isEmpty)
    }

    /// legacy: 평면 디렉터리에 남은 실기 세션(헤더로 판정)도 거부된다.
    func testLegacyFlatRealSessionDeleteIsRefused() throws {
        let sim = try writeSession(preset: "march", isReal: false)
        // 시뮬 세션 파일의 헤더를 실기로 바꿔 "real/ 도입 전 실기 세션"을 만든다.
        let text = try String(contentsOf: sim.filePath, encoding: .utf8)
            .replacingOccurrences(of: "\"isRealRobot\":false", with: "\"isRealRobot\":true")
        try text.write(to: sim.filePath, atomically: true, encoding: .utf8)
        XCTAssertEqual(WalkSessionStore.provenance(ofSessionFile: sim.filePath), .real, "precondition")

        XCTAssertEqual(WalkSessionStore.deleteSessionIfAllowed(jsonlURL: sim.filePath),
                       .refusedRealRobot(sim.filePath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sim.filePath.path))
    }
}
