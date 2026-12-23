import Foundation
import XCTest
@testable import DarwinForgeUI

/// **A01 리뷰 수정** — "시뮬 전용" 자동 trial 생성기는 실 로봇에 명령이 나갈 **길이 열려
/// 있으면** 돌지 않는다. "연결돼 보이는가"(텔레메트리 라이브)로 판정하면 부족하다:
/// 온보드 브리지는 엔진·브로커링·SSH host 만 보고 명령을 보내므로, 텔레메트리가 offline 인
/// 동안(연결 직후 첫 샘플 2개 전, 업링크만 끊긴 상태)에도 로봇은 걷는다.
@MainActor
final class AutoGeneratorCommandPathTests: XCTestCase {

    private var root: URL!
    private var store: WalkTrialStore!

    override func setUp() async throws {
        try await super.setUp()
        root = try DataProtectionFixtures.makeTempRoot("autogen")
        store = WalkTrialStore(testDirectory: root)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        store = nil
        try await super.tearDown()
    }

    /// 온보드 연결 시퀀스가 남기는 상태: 엔진 = 온보드, 브로커링 ON, 텔레메트리는 아직 offline.
    private func makeOnboardSessionWithTelemetryOffline() -> (WalkLabSession, ConnectionStore) {
        let session = WalkLabSession(harness: RecordingHarness())
        session.trialStore = store
        let connection = ConnectionStore()
        session.attach(store: connection)
        session.walkingEngine = .robotisOnboard
        session.autoOnboardBrokering = true
        return (session, connection)
    }

    func testCommandPathPredicate() {
        typealias S = WalkLabSession
        XCTAssertFalse(S.mayCommandRealRobot(robotConnected: false, walkingEngine: .macSparseKeyframe))
        XCTAssertTrue(S.mayCommandRealRobot(robotConnected: true, walkingEngine: .macSparseKeyframe))
        // 온보드 엔진이면 "미연결"로 보여도 명령 경로는 열려 있을 수 있다.
        XCTAssertTrue(S.mayCommandRealRobot(robotConnected: false, walkingEngine: .robotisOnboard))
    }

    /// 리뷰가 짚은 구멍: 온보드 엔진 + 브로커링 ON + 텔레메트리 offline.
    func testGeneratorRefusesOnboardEngineEvenWhileTelemetryIsOffline() async {
        let (session, connection) = makeOnboardSessionWithTelemetryOffline()
        XCTAssertNil(connection.bus)
        XCTAssertEqual(connection.telemetryMode, .offline)
        XCTAssertFalse(connection.isRobotConnected,
                       "precondition: 종전 가드(isRobotConnected)는 이 상태를 '로봇 없음'으로 본다")

        XCTAssertFalse(WalkTrialAutoGenerator.isSimulationOnly(session))

        let before = session.correctorIntensityLevel
        let generator = WalkTrialAutoGenerator()
        await generator.generateSingle(session: session, preset: .slowWalk,
                                       intensity: before == 4 ? 3 : 4, durationSec: 0.05)
        await generator.generateBatch(session: session, presetSet: [.march],
                                      intensityRange: 0...0, trialsPerCombo: 1, durationSec: 0.05)
        await session.recorder.lastTrialFinalizeTask?.value

        XCTAssertEqual(session.current, .idle, "start() 가 호출됐다 — 브리지가 보행 명령을 보낸다")
        XCTAssertNil(session.trialStartCapture)
        XCTAssertEqual(session.correctorIntensityLevel, before)
        XCTAssertNil(generator.progress, "배치가 진행됐다")
        XCTAssertTrue(store.allIndex().isEmpty, "trial 이 기록됐다")
    }

    /// 브로커링이 꺼져 있어도 온보드 엔진이면 거부한다 — 브로커링은 배치 도중 켜질 수 있다.
    func testGeneratorRefusesOnboardEngineRegardlessOfBrokering() {
        let (session, _) = makeOnboardSessionWithTelemetryOffline()
        session.autoOnboardBrokering = false
        XCTAssertFalse(WalkTrialAutoGenerator.isSimulationOnly(session))
    }

    /// 로봇 없이 시작한 배치라도, 도중에 명령 경로가 열리면 남은 조합에서 start 를 부르지 않는다.
    func testBatchStopsWhenRobotCommandPathOpensMidBatch() async {
        let session = WalkLabSession(harness: RecordingHarness())
        session.trialStore = store
        XCTAssertTrue(WalkTrialAutoGenerator.isSimulationOnly(session))

        let generator = WalkTrialAutoGenerator()
        var seen: [WalkTrialAutoGenerator.Progress] = []
        await generator.generateBatch(
            session: session, presetSet: [.march], intensityRange: 0...3,
            trialsPerCombo: 1, durationSec: 0.05,
            onProgress: { p in
                seen.append(p)
                // 첫 조합이 시작될 때 연결 시퀀스가 엔진을 온보드로 바꾼 것을 흉내 낸다.
                if p.current == 1 { session.walkingEngine = .robotisOnboard }
            })
        await session.recorder.lastTrialFinalizeTask?.value

        XCTAssertEqual(generator.progress?.current, 1, "두 번째 조합 이후는 시작되지 않아야 한다")
        XCTAssertEqual(generator.progress?.total, 4)
        XCTAssertEqual(generator.progress?.lastTrial?.contains("중단"), true)
        XCTAssertEqual(session.current, .idle)
        XCTAssertLessThanOrEqual(store.allIndex().count, 1, "중단 뒤에도 trial 이 계속 기록됐다")
        XCTAssertFalse(seen.contains { $0.current >= 2 })
    }

    /// 텔레메트리 offline 인 온보드 상태에서 (사람이 직접) 걸은 trial 은 기구학 시뮬로 적히지 않는다.
    func testTrialStartedWithOnboardCommandPathIsNotRecordedAsKinematicSim() async throws {
        let (session, _) = makeOnboardSessionWithTelemetryOffline()

        session.captureTrialStart(preset: .march)
        session.finalizeTrialIfPending(endReason: .userStop)
        await session.recorder.lastTrialFinalizeTask?.value

        let trial = try XCTUnwrap(session.pendingLabelTrial)
        XCTAssertEqual(trial.config.robotLink, .onboardUnconfirmed)
        XCTAssertEqual(trial.config.isRealRobot, false, "측정 timeseries 가 없으므로 추천 근거는 아니다")
        XCTAssertEqual(store.allIndex().first?.isOnboardLinked, true)
    }
}
