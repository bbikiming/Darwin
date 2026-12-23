import Foundation
import XCTest
@testable import DarwinForgeUI

/// **A01 (Phase 0)** — 낙상 기록: 실기/시뮬 출처, 형식 버전, 로봇 타임스탬프, 그리고
/// 온보드 텔레메트리가 세션·낙상 로그의 호출 지점까지 실제로 흘러가는지.
@MainActor
final class FallTelemetryProvenanceTests: XCTestCase {

    private var root: URL!

    override func setUp() async throws {
        try await super.setUp()
        root = try DataProtectionFixtures.makeTempRoot("falls")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    // 로봇 시계가 전진하는 TEL2 두 줄 — 첫 줄은 신선도 기준점만 잡고, 둘째 줄부터 라이브다.
    private static let tel2First =
        "TEL2 1748736000100 41 1 10.0 0.0 0.0 600 511 530 498 512 489 760 - - 0 - 122 udp 18"
    private static let tel2Second =
        "TEL2 1748736000133 42 2 12.5 -3.0 4.25 640 511 530 498 512 489 760 - - 0 - 122 udp 18"

    private func ingestTwoTel2Samples(into store: ConnectionStore) throws {
        store.ingestOnboardTelemetry(try XCTUnwrap(OnboardTelemetry.parse(Self.tel2First)))
        store.ingestOnboardTelemetry(try XCTUnwrap(OnboardTelemetry.parse(Self.tel2Second)))
    }

    private func decodedLines(of sessionId: String, in root: URL) throws -> [String] {
        let dir = root.appendingPathComponent(sessionId)
        let file = try XCTUnwrap(
            try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("fall-") })
        return try DataProtectionFixtures.lines(of: file)
    }

    // MARK: - manifest 출처

    func testManifestProvenanceIsSimWithoutRobot() {
        let session = WalkLabSession(harness: RecordingHarness())
        let manifest = session.makeFallTelemetryManifest(sessionId: "s")
        XCTAssertEqual(manifest.provenance, .sim)
        XCTAssertEqual(manifest.robotLink, "none")
        XCTAssertEqual(manifest.schemaVersion, FallTelemetryManifest.currentSchemaVersion)
    }

    func testManifestProvenanceIsRealOnDirectBus() {
        let session = WalkLabSession(harness: RecordingHarness())
        let store = ConnectionStore()
        store.bus = MockBus()
        session.attach(store: store)
        let manifest = session.makeFallTelemetryManifest(sessionId: "s")
        XCTAssertEqual(manifest.provenance, .real)
        XCTAssertEqual(manifest.robotLink, "directBus")
    }

    func testManifestProvenanceIsRealOnOnboardLink() throws {
        let session = WalkLabSession(harness: RecordingHarness())
        let store = ConnectionStore()
        session.attach(store: store)
        session.walkingEngine = .robotisOnboard
        try ingestTwoTel2Samples(into: store)
        XCTAssertEqual(store.telemetryMode, .onboard, "precondition: 온보드 텔레메트리 라이브")
        let manifest = session.makeFallTelemetryManifest(sessionId: "s")
        XCTAssertEqual(manifest.provenance, .real)
        XCTAssertEqual(manifest.robotLink, "onboard")
    }

    // MARK: - 디스크 왕복

    func testRecorderWritesProvenanceAndRobotTimestampToDisk() throws {
        let recorder = FallTelemetryRecorder(rootOverride: root)
        recorder.pushSample(FallTelemetrySample(
            tMs: 0, imuRollDeg: 1, imuPitchDeg: 60,
            gyroXDps: 0, gyroYDps: 0, gyroZDps: 0, accelXG: 0, accelYG: 0, accelZG: 1,
            balanceState: "emergency", autoRecoveryPhase: "idle",
            robotTsMs: 1_748_736_000_133, macEpochMs: 1_780_000_000_000))
        recorder.startCapture(
            manifest: FallTelemetryManifest(
                sessionId: "s1", startedAtISO: "2026-05-30T12:00:00Z", appVersion: "test",
                thresholds: .init(fallenThresholdDeg: 55, settleGyroDps: 30),
                provenance: .real, robotLink: "onboard"),
            sessionId: "s1")
        recorder.cancel()

        let lines = try decodedLines(of: "s1", in: root)
        let manifest = try JSONDecoder().decode(FallTelemetryManifest.self, from: Data(lines[0].utf8))
        XCTAssertEqual(manifest.provenance, .real)
        XCTAssertEqual(manifest.robotLink, "onboard")
        XCTAssertEqual(manifest.schemaVersion, 2)
        let sample = try JSONDecoder().decode(FallTelemetrySample.self, from: Data(lines[1].utf8))
        XCTAssertEqual(sample.robotTsMs, 1_748_736_000_133)
        XCTAssertEqual(sample.macEpochMs, 1_780_000_000_000)
    }

    /// **종전 형식 픽스처**: 출처·버전·로봇 시계가 없는 낙상 파일 줄이 그대로 디코딩된다.
    func testLegacyFallFixtureStillDecodes() throws {
        let manifestLine = """
            {"appVersion":"1.22.5","robotModel":"darwin-op2","sessionId":"walklab-2026-05-30T12:00:00Z",\
            "startedAtISO":"2026-05-30T12:00:00Z","thresholds":{"fallenThresholdDeg":55,"settleGyroDps":30}}
            """
        let manifest = try JSONDecoder().decode(FallTelemetryManifest.self, from: Data(manifestLine.utf8))
        XCTAssertNil(manifest.schemaVersion)
        XCTAssertNil(manifest.provenance, "출처가 없던 파일에 값을 지어내지 않는다")
        XCTAssertNil(manifest.robotLink)
        XCTAssertEqual(manifest.robotModel, "darwin-op2")
        XCTAssertEqual(manifest.thresholds.fallenThresholdDeg, 55)

        let sampleLine = """
            {"accelXG":0.1,"accelYG":0,"accelZG":1,"autoRecoveryPhase":"fallen(forward)",\
            "balanceState":"emergency","cmdStrideMm":25,"gyroXDps":12,"gyroYDps":-5,"gyroZDps":0.5,\
            "imuPitchDeg":57.1,"imuRollDeg":-3.2,"perJointLoad":{"rKnee":512},"tMs":1234.5}
            """
        let sample = try JSONDecoder().decode(FallTelemetrySample.self, from: Data(sampleLine.utf8))
        XCTAssertNil(sample.robotTsMs)
        XCTAssertNil(sample.macEpochMs)
        XCTAssertEqual(sample.tMs, 1234.5)
        XCTAssertEqual(sample.perJointLoad?["rKnee"], 512)
    }

    /// 모르는 출처 값(미래 버전)이 manifest 디코딩을 깨지 않는다.
    func testUnknownProvenanceValueDecodesAsNil() throws {
        let line = """
            {"appVersion":"9","provenance":"hologram","schemaVersion":9,"sessionId":"s",\
            "startedAtISO":"x","thresholds":{"fallenThresholdDeg":55,"settleGyroDps":30}}
            """
        let manifest = try JSONDecoder().decode(FallTelemetryManifest.self, from: Data(line.utf8))
        XCTAssertNil(manifest.provenance)
        XCTAssertEqual(manifest.schemaVersion, 9)
    }

    // MARK: - 호출 지점 배선: 온보드 텔레메트리 → 세션 sample / 낙상 ring

    /// 신선한 온보드 샘플만 로깅 출처가 된다(첫 샘플은 기준점, 역행 샘플은 버려진다).
    func testStoreKeepsOnlyFreshOnboardSampleForLogging() throws {
        let store = ConnectionStore()
        XCTAssertNil(store.lastOnboardSample)
        store.ingestOnboardTelemetry(try XCTUnwrap(OnboardTelemetry.parse(Self.tel2First)))
        XCTAssertNil(store.lastOnboardSample, "첫 샘플은 신선도 기준점일 뿐 라이브가 아니다")
        store.ingestOnboardTelemetry(try XCTUnwrap(OnboardTelemetry.parse(Self.tel2Second)))
        XCTAssertEqual(store.lastOnboardSample?.tsMs, 1_748_736_000_133)
        // 로봇 시계가 역행한 샘플은 무시된다.
        store.ingestOnboardTelemetry(try XCTUnwrap(OnboardTelemetry.parse(Self.tel2First)))
        XCTAssertEqual(store.lastOnboardSample?.tsMs, 1_748_736_000_133)
        // 경로 종료 후에는 옛 로봇 시계가 남지 않는다.
        store.stopOnboardTelemetry()
        XCTAssertNil(store.lastOnboardSample)
    }

    /// 세션 로깅 호출 지점(`appendSessionSampleIfLogging`)이 로봇 시계·TEL2 래치를 sample 에 싣는다.
    func testSessionSampleCallSiteCarriesOnboardTelemetry() throws {
        let session = WalkLabSession(harness: RecordingHarness())
        let store = ConnectionStore()
        session.attach(store: store)
        let logger = try WalkSessionLogger(preset: "march", intensityLevel: 1, appVersion: "test",
                                           isRealRobot: true, storageRoot: root)
        session.sessionLogger = logger
        session.sessionStartedAt = logger.startedAt

        // 온보드 텔레메트리 없음 → nil.
        session.appendSessionSampleIfLogging()
        XCTAssertNil(logger.samples.last?.onboard)

        try ingestTwoTel2Samples(into: store)
        session.appendSessionSampleIfLogging()
        logger.close()

        // 디스크에서 다시 읽어 확인한다(메모리 버퍼가 아니라 파일이 근거).
        let lines = try DataProtectionFixtures.lines(of: logger.filePath)
        let last = try JSONDecoder().decode(WalkSessionSample.self, from: Data(lines[2].utf8))
        XCTAssertEqual(last.onboard?.tsMs, 1_748_736_000_133)
        XCTAssertEqual(last.onboard?.seqApplied, 42)
        XCTAssertEqual(last.onboard?.phase, 2)
        XCTAssertEqual(last.onboard?.latStrideMm, 12.5)
        XCTAssertEqual(last.onboard?.latPeriodMs, 640)
        XCTAssertEqual(last.onboard?.activeSource, "udp")
    }

    /// tick 의 낙상 ring 피딩 지점이 로봇 시계와 Mac 벽시계를 sample 에 싣는다.
    func testFallRingCallSiteCarriesRobotTimestamp() throws {
        let session = WalkLabSession(harness: RecordingHarness())
        let store = ConnectionStore()
        session.attach(store: store)
        try ingestTwoTel2Samples(into: store)

        let before = Int64(Date().timeIntervalSince1970 * 1000)
        session.tickPollSensorsAndBalanceState()

        // ring 을 디스크로 떨궈 읽는다 — 세션의 기록기는 기본 루트(테스트 임시 루트)를 쓴다.
        let sessionId = "a01ring" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        session.fallTelemetryRecorder.startCapture(
            manifest: session.makeFallTelemetryManifest(sessionId: sessionId), sessionId: sessionId)
        session.fallTelemetryRecorder.cancel()
        let fallRoot = FallTelemetryRecorder.rootDirectory()
        defer { try? FileManager.default.removeItem(at: fallRoot.appendingPathComponent(sessionId)) }

        let lines = try decodedLines(of: sessionId, in: fallRoot)
        XCTAssertGreaterThanOrEqual(lines.count, 2, "manifest + ring sample")
        let sample = try JSONDecoder().decode(FallTelemetrySample.self, from: Data(lines[1].utf8))
        XCTAssertEqual(sample.robotTsMs, 1_748_736_000_133, "로봇 시계가 낙상 sample 에 없다")
        let mac = try XCTUnwrap(sample.macEpochMs)
        XCTAssertGreaterThanOrEqual(mac, before)
    }
}
