import Foundation
import XCTest
@testable import DarwinForgeUI

/// **A01 (Phase 0)** — trial 저장: 형식 버전, 실기 보존, 세션 종료 경로의 저장소 주입, 출처 판정.
@MainActor
final class WalkTrialDataProtectionTests: XCTestCase {

    private var root: URL!
    private var store: WalkTrialStore!

    override func setUp() async throws {
        try await super.setUp()
        root = try DataProtectionFixtures.makeTempRoot("trials")
        store = WalkTrialStore(testDirectory: root)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        store = nil
        try await super.tearDown()
    }

    // MARK: - 형식 버전

    func testTrialFileOnDiskCarriesSchemaVersionAndRobotLink() throws {
        store.append(DataProtectionFixtures.makeTrial(id: "t1", isRealRobot: true))
        let url = root.appendingPathComponent("trials/t1.trial.json")
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(object["schemaVersion"] as? Int, WalkTrial.currentSchemaVersion)
        let config = try XCTUnwrap(object["config"] as? [String: Any])
        XCTAssertEqual(config["robotLink"] as? String, "directBus")
        XCTAssertEqual(store.load(id: "t1")?.schemaVersion, 2)
    }

    /// **종전 형식 픽스처**: `schemaVersion`·`robotLink`·`operatorNote` 가 없는 trial 파일.
    func testLegacyTrialFixtureStillDecodes() throws {
        let trial = try JSONDecoder().decode(WalkTrial.self, from: Data(Self.legacyTrialJSON.utf8))
        XCTAssertNil(trial.schemaVersion, "버전 필드가 없던 파일은 nil 로 남아야 한다")
        XCTAssertNil(trial.config.robotLink)
        XCTAssertEqual(trial.id, "legacy-1")
        XCTAssertEqual(trial.config.preset, "march")
        XCTAssertFalse(trial.config.isRealRobot)
        XCTAssertFalse(trial.config.wasAdvancedMode)
        XCTAssertEqual(trial.outcome.overallScore, 0.35)
        XCTAssertEqual(trial.timeseries?.jsonlRelativePath, "2026-05-21T10-00-00.000Z-march.jsonl")
        // index entry 도 종전 형식 그대로 만들어진다.
        XCTAssertFalse(TrialIndexEntry.from(trial).isRealRobot)
    }

    /// 모르는 `robotLink` 값(미래 버전)이 trial 전체 디코딩을 깨지 않는다.
    func testUnknownRobotLinkValueDecodesAsNil() throws {
        let json = Self.legacyTrialJSON.replacingOccurrences(
            of: "\"isRealRobot\":false", with: "\"isRealRobot\":false,\"robotLink\":\"teleported\"")
        let trial = try JSONDecoder().decode(WalkTrial.self, from: Data(json.utf8))
        XCTAssertNil(trial.config.robotLink)
    }

    // MARK: - 라벨 갱신이 다른 필드를 지우지 않는다

    func testUpdateLabelPreservesOperatorNoteAndSchemaVersion() {
        store.append(DataProtectionFixtures.makeTrial(
            id: "noted", isRealRobot: true, operatorNote: "왼발 미끄러짐"))
        let label = UserLabel(rating: 4, freeText: "ok", tags: ["stable"],
                              labeledAtIso: "2026-05-21T11:00:00Z")
        XCTAssertTrue(store.updateLabel(id: "noted", label: label))
        let reloaded = store.load(id: "noted")
        XCTAssertEqual(reloaded?.label?.rating, 4)
        XCTAssertEqual(reloaded?.operatorNote, "왼발 미끄러짐", "라벨 저장이 메모를 지웠다")
        XCTAssertEqual(reloaded?.schemaVersion, WalkTrial.currentSchemaVersion)
        XCTAssertEqual(reloaded?.config.robotLink, .directBus)
    }

    // MARK: - 보존: 실기 trial 은 기간 정리 대상이 아니다

    func testPruneKeepsOldRealRobotTrialsAndRemovesOldSimulatedOnes() {
        let old = "2020-01-01T00:00:00.000Z"
        store.append(DataProtectionFixtures.makeTrial(id: "old-real", isRealRobot: true, startedAtIso: old))
        store.append(DataProtectionFixtures.makeTrial(id: "old-sim", isRealRobot: false, startedAtIso: old))

        let pruned = store.pruneOlderThan(days: 90)

        XCTAssertEqual(pruned, 1, "오래된 시뮬 trial 하나만 지워져야 한다")
        XCTAssertNotNil(store.load(id: "old-real"), "실기 trial 이 기간 정리로 지워졌다")
        XCTAssertNil(store.load(id: "old-sim"))
        XCTAssertEqual(store.allIndex().map(\.id), ["old-real"])
    }

    // MARK: - timeseries 참조: 실기 세션은 sessions/real/ 에 있다

    func testTimeseriesRelativePathPointsIntoRealDirectoryForRealSessions() throws {
        let logger = try WalkSessionLogger(preset: "march", intensityLevel: 1, appVersion: "test",
                                           isRealRobot: true, storageRoot: root)
        logger.append(DataProtectionFixtures.makeSample(t: 0))
        logger.append(DataProtectionFixtures.makeSample(t: 100))
        logger.close()

        let relative = WalkTrialStore.timeseriesRelativePath(forSessionFile: logger.filePath)
        XCTAssertEqual(relative, "real/" + logger.filePath.lastPathComponent)
        let ref = TimeseriesRef(jsonlRelativePath: relative, sampleCount: 2, sampleRateHz: 10)
        XCTAssertTrue(store.hasTimeseries(ref))
        XCTAssertEqual(store.loadTimeseriesSamples(ref: ref)?.count, 2,
                       "실기 세션의 timeseries 를 trial 저장소가 찾지 못한다")

        let sim = try WalkSessionLogger(preset: "march", intensityLevel: 1, appVersion: "test",
                                        isRealRobot: false, storageRoot: root)
        sim.close()
        XCTAssertEqual(WalkTrialStore.timeseriesRelativePath(forSessionFile: sim.filePath),
                       sim.filePath.lastPathComponent)
    }

    // MARK: - 세션 종료 경로가 주입된 저장소를 쓴다

    /// 종전에는 종료 경로가 `WalkTrialStore.shared` 를 직접 불렀다 — 주입된 저장소에는
    /// 아무것도 안 생기고 shared 에 쌓였다.
    func testSessionEndPathWritesTrialToInjectedStoreNotShared() async throws {
        let session = WalkLabSession(harness: RecordingHarness())
        session.trialStore = store
        XCTAssertEqual(session.recorder.storageRoot?.standardizedFileURL, root.standardizedFileURL,
                       "trial 저장소를 주입하면 세션 jsonl 루트도 같은 곳이어야 한다")

        session.captureTrialStart(preset: .march)
        session.finalizeTrialIfPending(endReason: .userStop)
        await session.recorder.lastTrialFinalizeTask?.value

        let saved = try XCTUnwrap(session.pendingLabelTrial)
        XCTAssertEqual(store.allIndex().map(\.id), [saved.id], "주입된 저장소에 trial 이 없다")
        XCTAssertNil(WalkTrialStore.shared.load(id: saved.id), "shared 저장소에 trial 이 새었다")
        // 로봇 없이 돈 세션 — 기구학 시뮬로 표시된다.
        XCTAssertEqual(saved.config.isRealRobot, false)
        XCTAssertEqual(saved.config.robotLink, TrialRobotLink.none)
        XCTAssertEqual(saved.schemaVersion, WalkTrial.currentSchemaVersion)
    }

    /// 실기 세션(로거가 `sessions/real/` 에 쓴 것)의 trial 이 자기 timeseries 를 찾아
    /// outcome 을 계산한다 — 경로 변경 뒤에도 jsonl ↔ trial 연결이 살아 있어야 한다.
    func testSessionEndPathLinksRealSessionTimeseries() async throws {
        let session = WalkLabSession(harness: RecordingHarness())
        session.trialStore = store
        session.captureTrialStart(preset: .march)

        let logger = try WalkSessionLogger(preset: "march", intensityLevel: 1, appVersion: "test",
                                           isRealRobot: true, storageRoot: session.recorder.storageRoot)
        session.sessionLogger = logger
        for i in 0..<5 { logger.append(DataProtectionFixtures.makeSample(t: Double(i) * 100)) }

        session.finalizeTrialIfPending(endReason: .userStop)
        await session.recorder.lastTrialFinalizeTask?.value
        logger.close()

        let saved = try XCTUnwrap(session.pendingLabelTrial)
        XCTAssertEqual(saved.timeseries?.jsonlRelativePath, "real/" + logger.filePath.lastPathComponent)
        XCTAssertEqual(saved.outcome.sampleCount, 5, "trial 이 실기 세션의 sample 을 읽지 못했다")
        // 디스크에서 다시 읽어도 같은 참조다(id 에 ':' 가 들어가도 파일로 저장·조회된다).
        let reloaded = try XCTUnwrap(store.load(id: saved.id), "저장된 trial 을 id 로 다시 읽지 못한다")
        XCTAssertEqual(reloaded.timeseries, saved.timeseries)
        XCTAssertEqual(store.loadTimeseriesSamples(ref: try XCTUnwrap(reloaded.timeseries))?.count, 5)
    }

    // MARK: - sim 전용 자동 생성기는 온보드 연결에서도 돌지 않는다

    /// 종전 가드(`bus == nil`)는 온보드(SSH) 연결을 "로봇 없음"으로 봤다 — 자동 생성기가
    /// 실 로봇에 보행을 시작시킬 수 있었다.
    func testAutoGeneratorRefusesToRunWhileRobotIsConnectedOnboard() async throws {
        let session = WalkLabSession(harness: RecordingHarness())
        session.trialStore = store
        let connection = ConnectionStore()
        session.attach(store: connection)
        // 온보드 텔레메트리 라이브(bus 없음): 첫 샘플은 기준점, 둘째부터 라이브.
        for ts in [1_748_736_000_100, 1_748_736_000_300] {
            connection.ingestOnboardTelemetry(try XCTUnwrap(
                OnboardTelemetry.parse("TEL \(ts) 511 530 498 512 489 760 122 0 0")))
        }
        XCTAssertNil(connection.bus, "precondition: 온보드는 bus 가 없다")
        XCTAssertTrue(connection.isRobotConnected, "precondition: 온보드 연결됨")
        XCTAssertFalse(WalkTrialAutoGenerator.isSimulationOnly(session))

        let before = session.correctorIntensityLevel
        let generator = WalkTrialAutoGenerator()
        await generator.generateSingle(session: session, preset: .slowWalk,
                                       intensity: before == 4 ? 3 : 4, durationSec: 0.05)
        await generator.generateBatch(session: session, presetSet: [.march],
                                      intensityRange: 0...0, trialsPerCombo: 1, durationSec: 0.05)

        XCTAssertEqual(session.correctorIntensityLevel, before, "거부됐다면 설정도 건드리지 않는다")
        XCTAssertNil(session.trialStartCapture, "보행 시작(start)이 호출됐다")
        XCTAssertNil(generator.progress, "배치가 진행됐다")
        XCTAssertTrue(store.allIndex().isEmpty, "trial 이 기록됐다")
    }

    /// 로봇이 없으면 종전처럼 돈다(양성 대조).
    func testAutoGeneratorStillRunsWithoutAnyRobotLink() async {
        let session = WalkLabSession(harness: RecordingHarness())
        session.trialStore = store
        XCTAssertTrue(WalkTrialAutoGenerator.isSimulationOnly(session))
        let generator = WalkTrialAutoGenerator()
        await generator.generateBatch(session: session, presetSet: [.march],
                                      intensityRange: 2...2, trialsPerCombo: 1, durationSec: 0.05)
        await session.recorder.lastTrialFinalizeTask?.value
        XCTAssertEqual(generator.progress?.total, 1)
        XCTAssertEqual(store.allIndex().count, 1, "sim trial 하나가 주입된 저장소에 기록돼야 한다")
        XCTAssertEqual(store.allIndex().first?.isRealRobot, false)
    }

    // MARK: - 연결 경로 판정

    func testTrialRobotLinkClassification() {
        // bus 가 있으면 엔진·텔레메트리와 무관하게 직결.
        XCTAssertEqual(WalkLabSession.trialRobotLink(
            busActive: true, walkingEngine: .macSparseKeyframe, telemetryMode: .lan), .directBus)
        // 온보드: bus 없음 + 온보드 엔진 + 온보드 텔레메트리 경로(라이브·stale 모두).
        XCTAssertEqual(WalkLabSession.trialRobotLink(
            busActive: false, walkingEngine: .robotisOnboard, telemetryMode: .onboard), .onboard)
        XCTAssertEqual(WalkLabSession.trialRobotLink(
            busActive: false, walkingEngine: .robotisOnboard, telemetryMode: .onboardStale), .onboard)
        // 로봇 없음: 텔레메트리 경로가 없거나 엔진이 Mac 키프레임인데 bus 가 없다.
        XCTAssertEqual(WalkLabSession.trialRobotLink(
            busActive: false, walkingEngine: .robotisOnboard, telemetryMode: .offline), TrialRobotLink.none)
        XCTAssertEqual(WalkLabSession.trialRobotLink(
            busActive: false, walkingEngine: .macSparseKeyframe, telemetryMode: .onboard), TrialRobotLink.none)
    }

    // MARK: - 종전 형식 픽스처 (A01 이전 인코더 출력 형태)

    static let legacyTrialJSON = """
        {"id":"legacy-1","startedAtIso":"2026-05-21T10:00:00.000Z","endedAtIso":"2026-05-21T10:00:10.000Z",\
        "durationSec":10,"endReason":"userStop",\
        "config":{"preset":"march","presetSafety":"safe","intensityLevel":2,\
        "balanceConfig":\(legacyBalanceConfigJSON),\
        "enableBalanceCorrection":true,\
        "tuning":{"strideMm":0,"sideMm":0,"turnDeg":0,"periodMs":600,"footHeightMm":40,"balanceGain":1},\
        "walkingEngine":"macSparseKeyframe","isRealRobot":false},\
        "outcome":{"stabilityScore":0,"smoothnessScore":1,"energyScore":0.25,"overallScore":0.35,\
        "stateDistribution":{"normal":1},"fallEventCount":0,"peakAbsRollDeg":0,"peakAbsPitchDeg":0,\
        "meanAbsRollDeg":0,"meanAbsPitchDeg":0,"peakMotorTempC":0,"busWriteFailures":0,\
        "stepsExecuted":0,"sampleCount":0},\
        "timeseries":{"jsonlRelativePath":"2026-05-21T10-00-00.000Z-march.jsonl","sampleCount":0,"sampleRateHz":10}}
        """

    /// 현재 인코더가 내는 balanceConfig 를 그대로 쓴다(이 테스트의 관심은 trial 껍데기 필드다).
    private static var legacyBalanceConfigJSON: String {
        let data = (try? JSONEncoder().encode(BalanceExperimentConfig.defaultRobotis)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
