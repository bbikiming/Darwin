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

    func testIsInsideComparesPathComponentsNotStringPrefix() {
        let root = URL(fileURLWithPath: "/a/DarwinForge")
        XCTAssertTrue(DarwinForgeDataRoot.isInside(URL(fileURLWithPath: "/a/DarwinForge"), root: root))
        XCTAssertTrue(DarwinForgeDataRoot.isInside(URL(fileURLWithPath: "/a/DarwinForge/sessions/x"), root: root))
        // 이름이 접두사로 겹치는 형제는 하위가 아니다.
        XCTAssertFalse(DarwinForgeDataRoot.isInside(URL(fileURLWithPath: "/a/DarwinForge-xctest-1"), root: root))
        XCTAssertFalse(DarwinForgeDataRoot.isInside(URL(fileURLWithPath: "/a"), root: root))
    }
}
