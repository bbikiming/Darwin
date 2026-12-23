import Foundation
import XCTest
@testable import DarwinForgeUI

/// **A01 (Phase 0)** — 기록기를 **기본 이니셜라이저로**(주입 없이) 돌려도 운영 저장소
/// (`~/Library/Application Support/DarwinForge`)에 아무것도 생기지 않는지 확인한다.
///
/// # 방법
///
/// 1. 이 테스트만의 표식(probe)을 세션 preset·trial id·낙상 sessionId 에 심는다.
/// 2. 기록 전후로 디렉터리 스냅샷(`DirectorySnapshot`)을 뜬다.
/// 3. **양성 대조**: 테스트 기본 루트의 해시는 달라져야 하고 probe 항목이 보여야 한다
///    (스냅샷이 "썼다"를 실제로 잡아내는지 확인 — 아무것도 안 써서 통과하는 것을 막는다).
/// 4. **본 검증**: 운영 저장소 쪽에는 probe 항목이 전후 모두 없어야 한다.
///
/// 운영 저장소는 읽기만 한다(디렉터리 목록·존재 확인). 실행 중인 앱이 같은 저장소에 쓰고
/// 있어도 결과가 흔들리지 않도록, 운영 저장소 비교는 probe 가 들어간 항목으로 한정한다.
@MainActor
final class OperatingStoreIsolationTests: XCTestCase {

    func testDefaultInitialisersNeverWriteIntoTheOperatingStore() async throws {
        let operating = try XCTUnwrap(DarwinForgeDataRoot.operatingRoot())
        let testRoot = DarwinForgeDataRoot.defaultRoot()
        let fm = FileManager.default

        // 하이픈 없는 표식 — 세션 파일 이름 "<stamp>-<preset>.jsonl" 의 preset 자리에 들어간다.
        let probe = "a01probe" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        let isProbe: (String) -> Bool = { $0.contains(probe) }

        // ── 전 스냅샷 ─────────────────────────────────────────────────────────
        let operatingExistedBefore = fm.fileExists(atPath: operating.path)
        let operatingSessionsBefore = DirectorySnapshot.capture(
            root: WalkSessionStore.directory(root: operating), where: isProbe)
        let operatingFallsBefore = DirectorySnapshot.capture(
            root: operating.appendingPathComponent("FallEvents"), where: isProbe)
        let testRootBefore = DirectorySnapshot.capture(root: testRoot)

        // ── 기록기를 기본 이니셜라이저로 사용 ─────────────────────────────────
        // (1) 세션 로거 — 시뮬 + 실기 각각.
        for isReal in [false, true] {
            let logger = try WalkSessionLogger(
                preset: probe, intensityLevel: 1, appVersion: "test", isRealRobot: isReal)
            logger.append(DataProtectionFixtures.makeSample(t: 0))
            try logger.writeSummary(DataProtectionFixtures.makeSummary(id: logger.sessionId, preset: probe))
            logger.close(endReason: "userStop")
        }
        WalkSessionStore.cleanupOldSessions()

        // (2) trial 저장소 — shared 와 새 인스턴스.
        XCTAssertTrue(WalkTrialStore.shared.append(
            DataProtectionFixtures.makeTrial(id: probe + "-shared", isRealRobot: false)))
        XCTAssertTrue(WalkTrialStore().append(
            DataProtectionFixtures.makeTrial(id: probe + "-fresh", isRealRobot: true)))

        // (3) 낙상 기록기.
        let fall = FallTelemetryRecorder()
        fall.startCapture(
            manifest: FallTelemetryManifest(
                sessionId: probe, startedAtISO: "2026-05-30T12:00:00Z", appVersion: "test",
                thresholds: .init(fallenThresholdDeg: 55, settleGyroDps: 30)),
            sessionId: probe)
        fall.finalizeOutcome(FallTelemetryOutcome(
            direction: "forward", getUpPage: 10, settleMs: 1, attempts: 1,
            success: true, recoveryTotalMs: 2))

        // (4) 세션 종료 경로 — 주입하지 않은 WalkLabSession 이 trial 을 쓴다.
        let session = WalkLabSession(harness: RecordingHarness())
        session.captureTrialStart(preset: .march)
        session.finalizeTrialIfPending(endReason: .userStop)
        await session.recorder.lastTrialFinalizeTask?.value
        let sessionTrialId = try XCTUnwrap(session.pendingLabelTrial?.id,
                                           "세션 종료 경로가 trial 을 만들지 않았다")

        // ── 양성 대조: 테스트 루트에는 실제로 쓰였다 ──────────────────────────
        let testRootAfter = DirectorySnapshot.capture(root: testRoot)
        XCTAssertNotEqual(testRootBefore.digest, testRootAfter.digest,
                          "스냅샷이 쓰기를 감지하지 못했다 — 기록기가 아무 데도 안 썼거나 헬퍼가 고장")
        let written = testRootAfter.addedOrModified(since: testRootBefore)
        XCTAssertTrue(written.contains { $0.hasPrefix("sessions/") && !$0.hasPrefix("sessions/real/")
                          && $0.hasSuffix("-\(probe).jsonl") }, "시뮬 세션 jsonl 이 테스트 루트에 없다: \(written)")
        XCTAssertTrue(written.contains { $0.hasPrefix("sessions/real/") && $0.hasSuffix("-\(probe).jsonl") },
                      "실기 세션 jsonl 이 테스트 루트의 sessions/real 에 없다")
        XCTAssertTrue(written.contains("trials/\(probe)-shared.trial.json"))
        XCTAssertTrue(written.contains("trials/\(probe)-fresh.trial.json"))
        XCTAssertTrue(written.contains("trials/\(sessionTrialId).trial.json"),
                      "세션 종료 경로의 trial 이 테스트 루트에 없다")
        XCTAssertTrue(written.contains { $0.hasPrefix("FallEvents/\(probe)/fall-") },
                      "낙상 기록이 테스트 루트에 없다")

        // ── 본 검증: 운영 저장소에는 흔적이 없다 ──────────────────────────────
        let operatingSessionsAfter = DirectorySnapshot.capture(
            root: WalkSessionStore.directory(root: operating), where: isProbe)
        let operatingFallsAfter = DirectorySnapshot.capture(
            root: operating.appendingPathComponent("FallEvents"), where: isProbe)
        XCTAssertTrue(operatingSessionsBefore.entries.isEmpty)
        XCTAssertTrue(operatingSessionsAfter.entries.isEmpty,
                      "운영 저장소 sessions/ 에 테스트 파일이 생겼다: \(operatingSessionsAfter.entries.keys.sorted())")
        XCTAssertTrue(operatingFallsBefore.entries.isEmpty)
        XCTAssertTrue(operatingFallsAfter.entries.isEmpty,
                      "운영 저장소 FallEvents/ 에 테스트 파일이 생겼다: \(operatingFallsAfter.entries.keys.sorted())")
        // trials/ 는 파일이 수만 개일 수 있어 목록을 훑지 않고 이름으로 직접 확인한다.
        let operatingTrials = operating.appendingPathComponent("trials")
        for id in [probe + "-shared", probe + "-fresh", sessionTrialId] {
            XCTAssertFalse(
                fm.fileExists(atPath: operatingTrials.appendingPathComponent("\(id).trial.json").path),
                "운영 저장소 trials/ 에 테스트 trial 이 생겼다: \(id)")
        }
        // 운영 저장소가 없던 환경(CI)에서는 기록기 때문에 생겨나서도 안 된다.
        if !operatingExistedBefore {
            XCTAssertFalse(fm.fileExists(atPath: operating.path),
                           "기록기가 운영 저장소 디렉터리를 만들었다")
        }
    }

    // MARK: - 헬퍼 자체 검증

    /// 스냅샷 헬퍼가 생성·수정·삭제를 구분해 잡는지(위 테스트의 근거가 되는 도구).
    func testDirectorySnapshotDetectsCreateModifyAndRemove() throws {
        let root = try DataProtectionFixtures.makeTempRoot("snapshot")
        defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("a.txt")
        let b = root.appendingPathComponent("sub/b.txt")
        try FileManager.default.createDirectory(at: b.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("one".utf8).write(to: a)
        try Data("two".utf8).write(to: b)

        let first = DirectorySnapshot.capture(root: root)
        XCTAssertEqual(Set(first.entries.keys), ["a.txt", "sub", "sub/b.txt"])
        XCTAssertEqual(first.digest, DirectorySnapshot.capture(root: root).digest,
                       "변화가 없으면 해시가 같아야 한다")

        try Data("one-longer".utf8).write(to: a)                      // 수정
        try FileManager.default.removeItem(at: b)                     // 삭제
        try Data("new".utf8).write(to: root.appendingPathComponent("c.txt"))  // 생성

        let second = DirectorySnapshot.capture(root: root)
        XCTAssertNotEqual(first.digest, second.digest)
        let changed = second.addedOrModified(since: first)
        XCTAssertTrue(changed.contains("a.txt"))
        XCTAssertTrue(changed.contains("c.txt"))
        XCTAssertEqual(second.removed(since: first), ["sub/b.txt"])

        // 필터: 포함 조건에 맞는 항목만.
        let onlyC = DirectorySnapshot.capture(root: root, where: { $0.hasPrefix("c") })
        XCTAssertEqual(Array(onlyC.entries.keys), ["c.txt"])

        // 없는 루트.
        let missing = DirectorySnapshot.capture(root: root.appendingPathComponent("nope"))
        XCTAssertFalse(missing.rootExists)
        XCTAssertTrue(missing.entries.isEmpty)
    }
}
