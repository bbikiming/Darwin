import XCTest
@testable import DarwinForgeUI

/// ssh·scp 공통 실행기(`SSHShell.execute`) — 로봇 없이 로컬 명령으로 같은 코드 경로를 돌린다.
final class SSHShellExecuteTests: XCTestCase {
    /// 회귀: 출력이 파이프 버퍼(64 KB)를 넘으면 프로세스가 끝나지 못해 "타임아웃"으로 죽었다.
    func testLargeOutputCompletesInsteadOfTimingOut() async throws {
        let result = try await SSHShell.execute(
            launchPath: "/bin/sh",
            arguments: ["-c", "dd if=/dev/zero bs=1024 count=500 2>/dev/null | tr '\\0' 'x'"],
            stdin: nil, timeoutSeconds: 10)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout.utf8.count, 500 * 1024)
        XCTAssertLessThan(result.elapsedMs, 5000)
    }

    func testLargeStderrAlsoCompletes() async throws {
        let result = try await SSHShell.execute(
            launchPath: "/bin/sh",
            arguments: ["-c", "dd if=/dev/zero bs=1024 count=200 2>/dev/null | tr '\\0' 'e' 1>&2; exit 7"],
            stdin: nil, timeoutSeconds: 10)
        XCTAssertEqual(result.exitCode, 7)
        XCTAssertEqual(result.stderr.utf8.count, 200 * 1024)
        XCTAssertTrue(result.stdout.isEmpty)
    }

    func testStdinReachesTheChildAndSmallOutputIsExact() async throws {
        let result = try await SSHShell.execute(
            launchPath: "/bin/cat", arguments: [], stdin: "secret-line\n", timeoutSeconds: 5)
        XCTAssertEqual(result.stdout, "secret-line\n")
        XCTAssertTrue(result.ok)
    }

    func testTimeoutStillThrowsTimeout() async {
        do {
            _ = try await SSHShell.execute(
                launchPath: "/bin/sleep", arguments: ["20"], stdin: nil, timeoutSeconds: 0.3)
            XCTFail("제한 시간을 넘겼는데 결과가 나왔다")
        } catch SSHShell.SSHError.timeout {
            // 기대한 결과
        } catch {
            XCTFail("다른 오류: \(error)")
        }
    }

    func testMissingBinaryIsSpawnFailed() async {
        do {
            _ = try await SSHShell.execute(
                launchPath: "/nonexistent/df-no-such-binary", arguments: [], stdin: nil, timeoutSeconds: 2)
            XCTFail("없는 실행 파일인데 결과가 나왔다")
        } catch SSHShell.SSHError.spawnFailed {
            // 기대한 결과
        } catch {
            XCTFail("다른 오류: \(error)")
        }
    }

    /// 인증 실패 판정(종료 코드 255 + stderr 문구)은 그대로다.
    func testExit255WithPermissionDeniedIsKeyAuthRequired() async {
        do {
            _ = try await SSHShell.execute(
                launchPath: "/bin/sh",
                arguments: ["-c", "echo 'Permission denied (publickey).' 1>&2; exit 255"],
                stdin: nil, timeoutSeconds: 5)
            XCTFail("인증 실패인데 결과가 나왔다")
        } catch SSHShell.SSHError.keyAuthRequired {
            // 기대한 결과
        } catch {
            XCTFail("다른 오류: \(error)")
        }
    }

    /// 깨진 UTF-8 이 섞여도 출력 전체를 버리지 않는다(종전에는 빈 문자열이 됐다).
    func testInvalidUTF8DoesNotDropTheWholeOutput() async throws {
        let result = try await SSHShell.execute(
            launchPath: "/bin/sh", arguments: ["-c", "printf 'ok\\377end'"], stdin: nil, timeoutSeconds: 5)
        XCTAssertTrue(result.stdout.hasPrefix("ok"))
        XCTAssertTrue(result.stdout.hasSuffix("end"))
    }

    /// 보통 출력에는 잘림 표시가 없고, 표시는 사람이 보는 `combined` 에만 붙는다.
    func testTruncationIsAFlagNotInBandText() async throws {
        let result = try await SSHShell.execute(
            launchPath: "/bin/sh", arguments: ["-c", "printf data"], stdin: nil, timeoutSeconds: 5)
        XCTAssertFalse(result.outputTruncated)
        XCTAssertEqual(result.stdout, "data")
        XCTAssertFalse(result.combined.contains(SSHShell.truncationNotice))

        var cut = result
        cut.outputTruncated = true
        XCTAssertEqual(cut.stdout, "data", "기계가 읽는 출력은 그대로")
        XCTAssertTrue(cut.combined.contains(SSHShell.truncationNotice))
    }

    func testConnectTimeoutNeverBecomesUnlimited() {
        XCTAssertEqual(SSHShell.connectTimeout(for: 0.4), 1, "0 은 ssh 에서 제한 없음이다")
        XCTAssertEqual(SSHShell.connectTimeout(for: 2), 2)
        XCTAssertEqual(SSHShell.connectTimeout(for: 30), 10)
    }
}
