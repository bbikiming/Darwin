import Foundation
import XCTest
@testable import DarwinForgeUI

/// **A01 (Phase 0)** — 세션 저장: 루트 주입, 실기 전용 `sessions/real/`, 보존 정책, 형식 버전.
final class WalkSessionStorageTests: XCTestCase {

    private var root: URL!
    /// 세션마다 1초씩 전진하는 시작 시각 — 파일 이름(ms 해상도)이 겹치지 않게 한다.
    private var clock = Date(timeIntervalSince1970: 1_780_000_000)

    override func setUpWithError() throws {
        root = try DataProtectionFixtures.makeTempRoot("sessions")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func makeLogger(isReal: Bool, preset: String = "march") throws -> WalkSessionLogger {
        clock = clock.addingTimeInterval(1)
        return try WalkSessionLogger(preset: preset, intensityLevel: 1, appVersion: "test",
                                     isRealRobot: isReal, storageRoot: root, now: clock)
    }

    /// 로거 하나를 만들고 닫는다(세션 종료 경로와 같은 순서: summary → close → cleanup).
    @discardableResult
    private func runSession(isReal: Bool, preset: String = "march") throws -> WalkSessionLogger {
        let logger = try makeLogger(isReal: isReal, preset: preset)
        logger.append(DataProtectionFixtures.makeSample(t: 0))
        try logger.writeSummary(DataProtectionFixtures.makeSummary(id: logger.sessionId, preset: preset))
        logger.close(endReason: "userStop")
        WalkSessionStore.cleanupOldSessions(root: root)
        return logger
    }

    // MARK: - 루트 주입 + 배치

    func testInjectedRootReceivesSimSessionInFlatDirectory() throws {
        let logger = try makeLogger(isReal: false)
        defer { logger.close() }
        XCTAssertEqual(logger.filePath.deletingLastPathComponent().standardizedFileURL,
                       WalkSessionStore.directory(root: root).standardizedFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: logger.filePath.path))
    }

    func testRealRobotSessionGoesToRealDirectory() throws {
        let logger = try makeLogger(isReal: true)
        defer { logger.close() }
        XCTAssertEqual(logger.filePath.deletingLastPathComponent().standardizedFileURL,
                       WalkSessionStore.realDirectory(root: root).standardizedFileURL)
        XCTAssertEqual(WalkSessionStore.provenance(ofSessionFile: logger.filePath), .real)
        // 평면 디렉터리에는 jsonl 이 없다.
        XCTAssertEqual(DataProtectionFixtures.fileNames(
            in: WalkSessionStore.directory(root: root), withExtension: "jsonl"), [])
    }

    /// 실기 영역은 추가만 된다 — 이름이 겹치는 실기 세션을 새 로거가 비우지 않는다.
    func testRealSessionFileIsNeverOverwritten() throws {
        let when = Date(timeIntervalSince1970: 1_790_000_000)
        let first = try WalkSessionLogger(preset: "march", intensityLevel: 1, appVersion: "test",
                                          isRealRobot: true, storageRoot: root, now: when)
        first.append(DataProtectionFixtures.makeSample(t: 0))
        first.close()
        let before = try Data(contentsOf: first.filePath)

        XCTAssertThrowsError(try WalkSessionLogger(
            preset: "march", intensityLevel: 1, appVersion: "test",
            isRealRobot: true, storageRoot: root, now: when)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists)
        }
        XCTAssertEqual(try Data(contentsOf: first.filePath), before, "기존 실기 세션 내용이 바뀌었다")
    }

    // MARK: - 보존: 실기는 시뮬 100개를 거쳐도 남는다

    /// **수용 기준**: 실기 세션 하나가 이후 sim 세션 100개를 거쳐도 남는다.
    func testRealSessionSurvivesOneHundredLaterSimulatedSessions() throws {
        let real = try runSession(isReal: true, preset: "slowWalk")
        let realSummary = real.filePath.deletingPathExtension().appendingPathExtension("summary.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: realSummary.path), "precondition")

        for _ in 0..<100 { try runSession(isReal: false) }

        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: real.filePath.path), "실기 세션 jsonl 이 밀려났다")
        XCTAssertTrue(fm.fileExists(atPath: realSummary.path), "실기 세션 summary 가 밀려났다")
        // 실기 jsonl 의 내용도 그대로다(헤더 + sample + footer).
        XCTAssertEqual(try DataProtectionFixtures.lines(of: real.filePath).count, 3)
        // 시뮬 쪽은 한도까지만 남았다 — 보존 정책이 실제로 돌았다는 양성 대조.
        let simLeft = DataProtectionFixtures.fileNames(
            in: WalkSessionStore.directory(root: root), withExtension: "jsonl")
        XCTAssertEqual(simLeft.count, WalkSessionStore.maxRetainedSessions)
        // 남은 것은 가장 최근 것들이다(파일 이름 = 시작 시각이라 정렬 순서가 시간 순서).
        XCTAssertTrue(simLeft.last?.hasPrefix(Self.stamp(clock)) == true, "최신 세션이 남지 않았다")
    }

    private static func stamp(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date).replacingOccurrences(of: ":", with: "-")
    }

    /// `real/` 도입 전에 평면 디렉터리에 쓰인 실기 세션(운영 저장소에 이미 있는 형태)도
    /// 그 자리에서 보호된다 — 옮기지 않아도 밀려나지 않는다.
    func testLegacyFlatRealSessionSurvivesOneHundredSimulatedSessions() throws {
        let flat = WalkSessionStore.directory(root: root)
        try FileManager.default.createDirectory(at: flat, withIntermediateDirectories: true)
        let legacy = flat.appendingPathComponent("2026-05-20T10-00-00.000Z-march.jsonl")
        try Data((Self.legacyHeaderLine(isRealRobot: true) + "\n" + Self.legacySampleLine + "\n").utf8)
            .write(to: legacy)
        // 가장 오래된 파일로 만든다 — 종전 정책이라면 맨 먼저 지워졌을 대상.
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: legacy.path)

        for _ in 0..<100 { try runSession(isReal: false) }

        XCTAssertTrue(FileManager.default.fileExists(atPath: legacy.path),
                      "평면 디렉터리의 legacy 실기 세션이 밀려났다")
        XCTAssertEqual(WalkSessionStore.provenance(ofSessionFile: legacy), .real)
    }

    /// 출처를 알 수 없는(내용은 있는데 헤더가 깨진) 파일은 지우지 않는다. 0바이트는 지운다.
    func testRetentionKeepsUnreadableNonEmptyFilesAndEvictsEmptyOnes() throws {
        let flat = WalkSessionStore.directory(root: root)
        try FileManager.default.createDirectory(at: flat, withIntermediateDirectories: true)
        let garbage = flat.appendingPathComponent("2026-01-01T00-00-00.000Z-garbage.jsonl")
        let empty = flat.appendingPathComponent("2026-01-01T00-00-01.000Z-empty.jsonl")
        try Data("not json at all\n{\"t\":1}\n".utf8).write(to: garbage)
        try Data().write(to: empty)
        let old = Date(timeIntervalSince1970: 1_000_000)
        for url in [garbage, empty] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        XCTAssertEqual(WalkSessionStore.provenance(ofSessionFile: garbage), .unreadable(isEmpty: false))
        XCTAssertEqual(WalkSessionStore.provenance(ofSessionFile: empty), .unreadable(isEmpty: true))

        for _ in 0..<(WalkSessionStore.maxRetainedSessions + 5) { try runSession(isReal: false) }

        XCTAssertTrue(FileManager.default.fileExists(atPath: garbage.path),
                      "출처 불명 파일은 보존돼야 한다")
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.path),
                       "0바이트 파일은 정리 대상이다")
    }

    // MARK: - 조회: 실기만 / 전부

    func testLoadAllSummariesRealOnlyExcludesSimulatedSessions() throws {
        let real = try runSession(isReal: true, preset: "slowWalk")
        let sim = try runSession(isReal: false, preset: "march")

        let all = WalkSessionStore.loadAllSummaries(realRobotOnly: false, root: root).map(\.id)
        XCTAssertEqual(Set(all), [real.sessionId, sim.sessionId])

        let realOnly = WalkSessionStore.loadAllSummaries(realRobotOnly: true, root: root).map(\.id)
        XCTAssertEqual(realOnly, [real.sessionId])
    }

    /// 짝 jsonl 이 없는 summary 는 실기로 치지 않는다(출처를 확인할 수 없다).
    func testLoadAllSummariesRealOnlyRejectsOrphanSummaryInFlatDirectory() throws {
        let flat = WalkSessionStore.directory(root: root)
        try FileManager.default.createDirectory(at: flat, withIntermediateDirectories: true)
        let orphan = flat.appendingPathComponent("2026-05-20T10-00-00.000Z-march.summary.json")
        try JSONEncoder().encode(DataProtectionFixtures.makeSummary(id: "orphan")).write(to: orphan)

        XCTAssertEqual(WalkSessionStore.loadAllSummaries(realRobotOnly: false, root: root).map(\.id), ["orphan"])
        XCTAssertEqual(WalkSessionStore.loadAllSummaries(realRobotOnly: true, root: root).map(\.id), [])
    }

    func testListSessionFilesSpansBothDirectories() throws {
        let real = try runSession(isReal: true)
        let sim = try runSession(isReal: false)
        let names = Set(WalkSessionStore.listSessionFiles(root: root).map(\.lastPathComponent))
        XCTAssertTrue(names.contains(real.filePath.lastPathComponent))
        XCTAssertTrue(names.contains(sim.filePath.lastPathComponent))
        XCTAssertFalse(names.contains(WalkSessionStore.realFolderName), "디렉터리는 목록에 없어야 한다")
    }

    func testAppDoesNotDeleteRealSessions() throws {
        let real = try runSession(isReal: true)
        let sim = try runSession(isReal: false)
        XCTAssertFalse(WalkSessionStore.isAppDeletable(sessionFile: real.filePath))
        XCTAssertTrue(WalkSessionStore.isAppDeletable(sessionFile: sim.filePath))
    }

    // MARK: - 형식 버전

    func testHeaderOnDiskCarriesCurrentSchemaVersion() throws {
        let logger = try makeLogger(isReal: false)
        logger.close()
        let headerLine = try XCTUnwrap(DataProtectionFixtures.lines(of: logger.filePath).first)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(headerLine.utf8)) as? [String: Any])
        XCTAssertEqual(object["schemaVersion"] as? Int, WalkSessionHeader.currentSchemaVersion)
        XCTAssertEqual(WalkSessionStore.readHeader(jsonlURL: logger.filePath)?.schemaVersion, 2)
    }

    /// **종전 형식 픽스처**: 버전 필드·`onboard` 가 없는 파일이 그대로 디코딩된다.
    func testLegacyFormatFixtureStillDecodes() throws {
        let header = try JSONDecoder().decode(
            WalkSessionHeader.self, from: Data(Self.legacyHeaderLine(isRealRobot: true).utf8))
        XCTAssertNil(header.schemaVersion, "버전 필드가 없던 파일은 nil 로 남아야 한다(값을 지어내지 않는다)")
        XCTAssertEqual(header.sessionId, "2026-05-20T10-00-00.000Z")
        XCTAssertEqual(header.preset, "march")
        XCTAssertTrue(header.isRealRobot)
        XCTAssertEqual(header.walkingEngine, "macSparseKeyframe")
        XCTAssertEqual(header.robotModel, "DARwIn-OP2")

        let sample = try JSONDecoder().decode(
            WalkSessionSample.self, from: Data(Self.legacySampleLine.utf8))
        XCTAssertNil(sample.onboard)
        XCTAssertEqual(sample.t, 100.5)
        XCTAssertEqual(sample.imuRollDeg, 1.25)
        XCTAssertEqual(sample.jointStates?["rKnee"]?.a, 2050)

        let footer = try JSONDecoder().decode(
            WalkSessionFooter.self, from: Data(Self.legacyFooterLine.utf8))
        XCTAssertEqual(footer.totalSampleCount, 1)
    }

    // MARK: - TEL2 왕복 (로봇 타임스탬프)

    /// **수용 기준**: 픽스처 TEL2 줄이 로봇 타임스탬프와 함께 디스크를 왕복한다.
    func testTel2FixtureLineRoundTripsThroughDiskWithRobotTimestamp() throws {
        // contract §A.2 TEL2: ts seq phase x y a period gx gy gz ax ay az fsr(-) cop(-) fallen risk vdV src loop
        let line = "TEL2 1748736000123 42 2 12.5 -3.0 4.25 640 511 530 498 512 489 760 - - 0 - 122 udp 18"
        let telemetry = try XCTUnwrap(OnboardTelemetry.parse(line))

        let logger = try makeLogger(isReal: true)
        logger.append(DataProtectionFixtures.makeSample(
            t: 50, onboard: WalkSessionOnboardSnapshot(telemetry)))
        logger.close()

        let lines = try DataProtectionFixtures.lines(of: logger.filePath)
        let decoded = try JSONDecoder().decode(WalkSessionSample.self, from: Data(lines[1].utf8))
        let onboard = try XCTUnwrap(decoded.onboard, "onboard 필드가 디스크에 없다")
        XCTAssertEqual(onboard.tsMs, 1_748_736_000_123, "로봇 시계 ts_ms")
        XCTAssertEqual(onboard.seqApplied, 42)
        XCTAssertEqual(onboard.phase, 2)
        XCTAssertEqual(onboard.latStrideMm, 12.5)
        XCTAssertEqual(onboard.latSideMm, -3.0)
        XCTAssertEqual(onboard.latTurnDeg, 4.25)
        XCTAssertEqual(onboard.latPeriodMs, 640)
        XCTAssertEqual(onboard.activeSource, "udp")
        XCTAssertTrue(onboard.isTel2)
        // Mac 시계 필드는 별개로 유지된다.
        XCTAssertEqual(decoded.t, 50)
    }

    /// v1(`TEL`) 줄은 로봇 시계만 남고 래치 필드는 비어 있다(없는 값을 지어내지 않는다).
    func testTel1LineKeepsRobotTimestampOnly() throws {
        let telemetry = try XCTUnwrap(
            OnboardTelemetry.parse("TEL 1748736000999 511 530 498 512 489 760 122 1 0"))
        let snapshot = WalkSessionOnboardSnapshot(telemetry)
        XCTAssertEqual(snapshot.tsMs, 1_748_736_000_999)
        XCTAssertFalse(snapshot.isTel2)
        XCTAssertNil(snapshot.seqApplied)
        XCTAssertNil(snapshot.phase)
        XCTAssertNil(snapshot.latStrideMm)
        XCTAssertNil(snapshot.latPeriodMs)
    }

    // MARK: - 종전 형식 픽스처 (A01 이전 인코더 출력 형태)

    /// `schemaVersion` 이 없는 헤더 한 줄.
    static func legacyHeaderLine(isRealRobot: Bool) -> String {
        """
        {"sessionId":"2026-05-20T10-00-00.000Z","startTimeIso":"2026-05-20T10:00:00.000Z",\
        "preset":"march","intensityLevelAtStart":2,"appVersion":"1.22.5","isRealRobot":\(isRealRobot),\
        "balanceAlgorithmMode":"robotisPControl","balanceSignConvention":"robotisWalkingCpp",\
        "balanceGainProfile":"robotisOriginal","correctionApplyMode":"robotApplied",\
        "imuSourceAtStart":"real","walkingEngine":"macSparseKeyframe",\
        "pitchInputConvention":"imuRaw","enableBalanceCorrectionAtStart":true,\
        "autoOnboardBrokeringAtStart":false,"hipPitchOffsetTrimDegAtStart":13,\
        "robotModel":"DARwIn-OP2","walkCycleTaskActiveAtStart":false}
        """
    }

    /// `onboard` 가 없는 sample 한 줄(관절 스냅샷 포함).
    static let legacySampleLine = """
        {"t":100.5,"preset":"march","intensityLevel":2,"imuRollDeg":1.25,"imuPitchDeg":-0.75,\
        "correctorRollErrDeg":0.5,"correctorPitchErrDeg":-0.25,"balanceState":"normal",\
        "correctorDeltas":[0,0,0,0,0,0,0,0],"imuSource":"real","batteryVolts":12.1,"motorAvgTemp":41,\
        "walkPhase01":0.25,"imuSequence":17,"busWriteFailureCount":0,"busReadFailureCount":0,\
        "jointStates":{"rKnee":{"g":2048,"a":2050,"sp":0,"l":120,"t":41,"v":121,"te":true}},\
        "rawGyroXDps":1.5,"busRttMs":3.2,"boardButton":0,"fallScore":0.1,\
        "fallRecommendEmergency":false,"autoRecoveryPhase":"idle","recentlyPiloting":false}
        """

    static let legacyFooterLine = """
        {"type":"footer","closedAtIso":"2026-05-20T10:00:05.000Z","totalSampleCount":1,\
        "motorWriteStarted":true,"motorWriteStepCount":12,"endReason":"userStop"}
        """
}
