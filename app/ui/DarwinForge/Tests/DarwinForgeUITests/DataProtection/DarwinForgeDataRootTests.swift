import Foundation
import XCTest
@testable import DarwinForgeUI

/// **A01 (Phase 0)** — 저장 루트 결정 규칙.
///
/// 핵심 보장: XCTest 프로세스에서 "기본 루트"는 운영 저장소
/// (`~/Library/Application Support/DarwinForge`) 밖이다. 이 보장이 깨지면 테스트가
/// 실기 기록을 오염시키고 보존 정리가 실기 세션을 지운다.
final class DarwinForgeDataRootTests: XCTestCase {

    // MARK: - 가드 (실제 프로세스 상태)

    /// 이 프로세스는 XCTest 로 인식돼야 한다 — 인식이 빠지면 아래 보장이 전부 무너진다.
    func testThisProcessIsDetectedAsXCTest() {
        XCTAssertTrue(DarwinForgeDataRoot.isRunningUnderXCTest)
    }

    /// **가드 테스트**: 기본 루트가 운영 저장소 안이면 실패한다.
    func testDefaultRootUnderXCTestIsOutsideOperatingStore() throws {
        let operating = try XCTUnwrap(DarwinForgeDataRoot.operatingRoot())
        let root = DarwinForgeDataRoot.defaultRoot()
        XCTAssertFalse(
            DarwinForgeDataRoot.isInside(root, root: operating),
            "테스트의 기본 저장 루트(\(root.path))가 운영 저장소(\(operating.path)) 안에 있다"
        )
        // Application Support 전체 밖이어야 한다(형제 폴더로 새는 것도 막는다).
        let appSupport = operating.deletingLastPathComponent()
        XCTAssertFalse(DarwinForgeDataRoot.isInside(root, root: appSupport))
        // 임시 디렉터리 아래여야 한다.
        XCTAssertTrue(DarwinForgeDataRoot.isInside(root, root: FileManager.default.temporaryDirectory))
    }

    /// 기본 루트는 프로세스 수명 동안 고정이다(기록기들이 서로 다른 루트를 보면 trial 이
    /// 자기 timeseries 를 못 찾는다).
    func testDefaultRootIsStableWithinProcess() {
        XCTAssertEqual(DarwinForgeDataRoot.defaultRoot(), DarwinForgeDataRoot.defaultRoot())
    }

    /// **기본 경로 전수 점검**: Application Support 를 직접 계산하던 기록기들의 기본 위치가
    /// 전부 테스트 루트 아래로 풀려야 한다. 새 기록기가 직접 경로를 계산하면 여기 추가해 잡는다.
    @MainActor
    func testEveryDefaultStorageLocationIsUnderTheTestRoot() throws {
        let root = DarwinForgeDataRoot.defaultRoot()
        let operating = try XCTUnwrap(DarwinForgeDataRoot.operatingRoot())
        let locations: [(String, URL?)] = [
            ("WalkSessionStore.sessionsDir", WalkSessionStore.sessionsDir),
            ("WalkSessionStore.realSessionsDir", WalkSessionStore.realSessionsDir),
            ("WalkTrialStore.shared", WalkTrialStore.shared.storageRoot),
            ("WalkTrialStore()", WalkTrialStore().storageRoot),
            ("FallTelemetryRecorder.rootDirectory", FallTelemetryRecorder.rootDirectory()),
            ("TelemetryStore.rootDirectory", TelemetryStore.rootDirectory()),
            ("TelemetryStore.archivedSessionsDirectory", TelemetryStore.archivedSessionsDirectory()),
            ("CockpitPilotRecorder.rootDirectory", CockpitPilotRecorder.rootDirectory()),
            ("PilotLatencyJSONSink.defaultDirectory", PilotLatencyJSONSink.defaultDirectory()),
            ("WalkSessionClaudeCritic.analysesDir", WalkSessionClaudeCritic.analysesDir),
            ("WalkLabExperimentLoop.resolveHistoryFileURL", WalkLabExperimentLoop.resolveHistoryFileURL()),
        ]
        for (name, location) in locations {
            let url = try XCTUnwrap(location, name)
            XCTAssertTrue(DarwinForgeDataRoot.isInside(url, root: root),
                          "\(name) 가 테스트 루트 밖이다: \(url.path)")
            XCTAssertFalse(DarwinForgeDataRoot.isInside(url, root: operating),
                           "\(name) 가 운영 저장소 안이다: \(url.path)")
        }
    }

    // MARK: - 순수 함수

    func testResolveUsesOperatingRootWhenNotUnderTest() {
        let operating = URL(fileURLWithPath: "/Users/x/Library/Application Support/DarwinForge")
        let resolved = DarwinForgeDataRoot.resolve(
            isUnderTest: false, operatingRoot: operating,
            temporaryDirectory: URL(fileURLWithPath: "/tmp/t"), processToken: "1-abc")
        XCTAssertEqual(resolved, operating, "앱 실행에서는 종전 경로 그대로여야 한다")
    }

    func testResolveUsesPerProcessTempDirUnderTest() {
        let operating = URL(fileURLWithPath: "/Users/x/Library/Application Support/DarwinForge")
        let tmp = URL(fileURLWithPath: "/tmp/t", isDirectory: true)
        let a = DarwinForgeDataRoot.resolve(isUnderTest: true, operatingRoot: operating,
                                            temporaryDirectory: tmp, processToken: "1-abc")
        let b = DarwinForgeDataRoot.resolve(isUnderTest: true, operatingRoot: operating,
                                            temporaryDirectory: tmp, processToken: "2-def")
        XCTAssertTrue(DarwinForgeDataRoot.isInside(a, root: tmp))
        XCTAssertFalse(DarwinForgeDataRoot.isInside(a, root: operating))
        XCTAssertNotEqual(a, b, "프로세스마다 다른 루트 — 이전 실행의 잔여를 읽지 않는다")
    }

    /// 임시 디렉터리가 운영 저장소 안쪽으로 잡히는 비정상 환경에서도 테스트 루트는 그 밖이다.
    func testResolveNeverPlacesTestRootInsideOperatingStore() {
        let operating = URL(fileURLWithPath: "/Users/x/Library/Application Support/DarwinForge")
        let badTmp = operating.appendingPathComponent("tmp", isDirectory: true)
        let resolved = DarwinForgeDataRoot.resolve(isUnderTest: true, operatingRoot: operating,
                                                   temporaryDirectory: badTmp, processToken: "1-abc")
        XCTAssertFalse(DarwinForgeDataRoot.isInside(resolved, root: operating))
    }

    func testResolveFallsBackToTempWhenOperatingRootUnavailable() {
        let tmp = URL(fileURLWithPath: "/tmp/t", isDirectory: true)
        let resolved = DarwinForgeDataRoot.resolve(isUnderTest: false, operatingRoot: nil,
                                                   temporaryDirectory: tmp, processToken: "1-abc")
        XCTAssertTrue(DarwinForgeDataRoot.isInside(resolved, root: tmp))
    }

    func testDetectXCTestSignals() {
        // 신호 없음 = 앱 실행.
        XCTAssertFalse(DarwinForgeDataRoot.detectXCTest(
            environment: ["HOME": "/Users/x"], processName: "DarwinForgeApp", xctestClassLoaded: false))
        // 신호 하나씩.
        XCTAssertTrue(DarwinForgeDataRoot.detectXCTest(
            environment: [:], processName: "DarwinForgeApp", xctestClassLoaded: true))
        XCTAssertTrue(DarwinForgeDataRoot.detectXCTest(
            environment: ["XCTestConfigurationFilePath": "/x"], processName: "DarwinForgeApp",
            xctestClassLoaded: false))
        XCTAssertTrue(DarwinForgeDataRoot.detectXCTest(
            environment: ["XCTestBundlePath": "/x"], processName: "app", xctestClassLoaded: false))
        XCTAssertTrue(DarwinForgeDataRoot.detectXCTest(
            environment: [:], processName: "xctest", xctestClassLoaded: false))
        XCTAssertTrue(DarwinForgeDataRoot.detectXCTest(
            environment: [:], processName: "swiftpm-testing-helper", xctestClassLoaded: false))
    }

    // MARK: - 앱의 명시적 고정 (A01 리뷰 수정)

    /// 루트 선택 진리표. 핵심 두 줄:
    /// - 앱이 고정하면 약한 신호(XCTest 클래스 로드·환경 변수)로는 임시 디렉터리로 가지 않는다
    ///   — 실기 기록이 경고 없이 사라지는 경로를 막는다.
    /// - 러너 프로세스는 고정으로도 운영 저장소에 닿지 못한다.
    func testShouldUseTestRootTruthTable() {
        typealias R = DarwinForgeDataRoot
        // 신호 없음 = 앱: 고정 여부와 무관하게 운영 저장소.
        XCTAssertFalse(R.shouldUseTestRoot(anyXCTestSignal: false, isTestRunnerProcess: false, pinnedByApp: false))
        XCTAssertFalse(R.shouldUseTestRoot(anyXCTestSignal: false, isTestRunnerProcess: false, pinnedByApp: true))
        // 약한 신호만 있음: 고정이 없으면 테스트 루트(닫힌 쪽), 앱이 고정했으면 운영 저장소.
        XCTAssertTrue(R.shouldUseTestRoot(anyXCTestSignal: true, isTestRunnerProcess: false, pinnedByApp: false))
        XCTAssertFalse(R.shouldUseTestRoot(anyXCTestSignal: true, isTestRunnerProcess: false, pinnedByApp: true),
                       "앱이 고정했는데도 XCTest 신호 때문에 임시 디렉터리로 갔다")
        // 러너 프로세스: 무엇으로도 뒤집히지 않는다.
        XCTAssertTrue(R.shouldUseTestRoot(anyXCTestSignal: true, isTestRunnerProcess: true, pinnedByApp: true),
                      "테스트 러너가 고정을 통해 운영 저장소에 닿았다")
        XCTAssertTrue(R.shouldUseTestRoot(anyXCTestSignal: false, isTestRunnerProcess: true, pinnedByApp: true))
    }

    func testTestRunnerProcessNames() {
        XCTAssertTrue(DarwinForgeDataRoot.isTestRunnerProcessName("xctest"))
        XCTAssertTrue(DarwinForgeDataRoot.isTestRunnerProcessName("DarwinForgePackageTests.xctest"))
        XCTAssertTrue(DarwinForgeDataRoot.isTestRunnerProcessName("swiftpm-testing-helper"))
        XCTAssertFalse(DarwinForgeDataRoot.isTestRunnerProcessName("DarwinForgeApp"))
        XCTAssertFalse(DarwinForgeDataRoot.isTestRunnerProcessName("DarwinForge"))
    }

    /// **가드 테스트**: 테스트 코드가 (실수로) 고정을 불러도 거부되고, 기본 루트는 운영
    /// 저장소 밖에 남는다. 이 테스트가 프로세스에서 가장 먼저 돌아도(= 루트가 아직 결정되지
    /// 않았어도) 성립해야 하므로 `defaultRoot()` 보다 고정을 먼저 부른다.
    func testPinIsRefusedInsideTheTestRunner() throws {
        XCTAssertTrue(DarwinForgeDataRoot.isTestRunnerProcess,
                      "이 프로세스가 테스트 러너로 인식되지 않는다 — 고정 거부의 근거가 없다")

        XCTAssertFalse(DarwinForgeDataRoot.pinOperatingRoot(), "테스트 러너에서 고정이 받아들여졌다")

        let operating = try XCTUnwrap(DarwinForgeDataRoot.operatingRoot())
        XCTAssertFalse(DarwinForgeDataRoot.isInside(DarwinForgeDataRoot.defaultRoot(), root: operating),
                       "고정 호출 뒤 테스트의 기본 루트가 운영 저장소 안으로 들어갔다")
    }

    func testIsInsideComparesPathComponentsNotStringPrefix() {
        let root = URL(fileURLWithPath: "/a/DarwinForge")
        XCTAssertTrue(DarwinForgeDataRoot.isInside(URL(fileURLWithPath: "/a/DarwinForge"), root: root))
        XCTAssertTrue(DarwinForgeDataRoot.isInside(URL(fileURLWithPath: "/a/DarwinForge/sessions/x"), root: root))
        // 이름이 접두사로 겹치는 형제는 하위가 아니다.
        XCTAssertFalse(DarwinForgeDataRoot.isInside(URL(fileURLWithPath: "/a/DarwinForge-xctest-1"), root: root))
        XCTAssertFalse(DarwinForgeDataRoot.isInside(URL(fileURLWithPath: "/a"), root: root))
    }
}
