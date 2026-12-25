import XCTest
@testable import ForgeCore

final class PipeDrainTests: XCTestCase {
    private func shell(_ script: String) throws -> (Process, Pipe, Pipe) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        try p.run()
        // 비우기가 고장 나면 자식이 영영 안 끝난다 — CI 잡이 매달리지 않고 단언이 실패하도록 끊는다.
        DispatchQueue.global().asyncAfter(deadline: .now() + 20) { if p.isRunning { p.terminate() } }
        return (p, out, err)
    }

    /// 버그의 재현: 종전 순서(기다린 뒤 읽기)는 64 KB 를 넘으면 멈췄다.
    func testOutputLargerThanThePipeBufferDoesNotBlockTheChild() throws {
        let (p, out, err) = try shell("dd if=/dev/zero bs=1024 count=500 2>/dev/null")
        let o = PipeDrain(out), e = PipeDrain(err)
        let started = Date()
        p.waitUntilExit()
        XCTAssertEqual(o.finish().count, 500 * 1024)
        XCTAssertEqual(e.finish().count, 0)
        XCTAssertTrue(o.reachedEOF)
        XCTAssertFalse(o.isTruncated)
        XCTAssertEqual(p.terminationStatus, 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    /// 표준 출력과 오류가 둘 다 크고 뒤섞여 나와도 둘 다 온전히 받는다.
    func testBothStreamsLargeAndInterleaved() throws {
        let script = "i=0; while [ $i -lt 40 ]; do "
            + "dd if=/dev/zero bs=1024 count=8 2>/dev/null; "
            + "dd if=/dev/zero bs=1024 count=8 1>&2 2>/dev/null; i=$((i+1)); done"
        let (p, out, err) = try shell(script)
        let o = PipeDrain(out), e = PipeDrain(err)
        p.waitUntilExit()
        XCTAssertEqual(o.finish().count, 320 * 1024)
        XCTAssertEqual(e.finish().count, 320 * 1024)
    }

    func testSmallAndEmptyOutput() throws {
        let (p, out, err) = try shell("printf hello; printf oops 1>&2; exit 3")
        let o = PipeDrain(out), e = PipeDrain(err)
        p.waitUntilExit()
        XCTAssertEqual(String(decoding: o.finish(), as: UTF8.self), "hello")
        XCTAssertEqual(String(decoding: e.finish(), as: UTF8.self), "oops")
        XCTAssertEqual(o.finish().count, 5, "여러 번 불러도 같다")
        XCTAssertEqual(p.terminationStatus, 3)

        let (q, out2, err2) = try shell("true")
        let o2 = PipeDrain(out2), e2 = PipeDrain(err2)
        q.waitUntilExit()
        XCTAssertTrue(o2.finish().isEmpty)
        XCTAssertTrue(e2.finish().isEmpty)
    }

    /// 한도를 넘으면 뒤를 버리되 계속 읽는다 — 자식이 막히지 않고 끝난다.
    func testLimitTruncatesButKeepsDraining() throws {
        let (p, out, err) = try shell("dd if=/dev/zero bs=1024 count=300 2>/dev/null")
        let o = PipeDrain(out, limit: 1000), e = PipeDrain(err)
        p.waitUntilExit()
        XCTAssertEqual(o.finish().count, 1000)
        XCTAssertTrue(o.isTruncated)
        XCTAssertTrue(o.reachedEOF)
        XCTAssertEqual(p.terminationStatus, 0)
        e.finish()
    }

    /// 자식이 남긴 손자가 파이프를 쥐고 있으면 EOF 가 오지 않는다(ssh 연결 재사용 마스터가 그렇다).
    /// 끝없이 기다리지 않고, 그때까지 받은 것을 돌려준다.
    func testInheritedPipeDoesNotHangForever() throws {
        let (p, out, err) = try shell("sleep 6 & printf early")
        let o = PipeDrain(out), e = PipeDrain(err)
        p.waitUntilExit()
        let started = Date()
        let data = o.finish(grace: 0.5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "early")
        XCTAssertFalse(o.reachedEOF)
        e.finish(grace: 0.1)
    }

    /// 둘을 함께 끝내면 기다림이 한 번이다(각자 기다리면 두 배).
    func testFinishingBothSharesOneDeadline() throws {
        let (p, out, err) = try shell("sleep 6 & printf a; printf b 1>&2")
        let o = PipeDrain(out), e = PipeDrain(err)
        p.waitUntilExit()
        let started = Date()
        let both = PipeDrain.finish(o, e, grace: 0.6)
        let waited = Date().timeIntervalSince(started)
        XCTAssertGreaterThan(waited, 0.5)
        XCTAssertLessThan(waited, 1.1, "두 번 기다리면 1.2초가 넘는다")
        XCTAssertEqual(String(decoding: both.out, as: UTF8.self), "a")
        XCTAssertEqual(String(decoding: both.err, as: UTF8.self), "b")
    }

    /// 읽는 쪽이 사라진 파이프에 써도 앱이 SIGPIPE 로 죽지 않고 오류로 받는다.
    func testWritingToADeadChildThrowsInsteadOfKillingTheProcess() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        let input = Pipe()
        p.standardInput = input
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        input.fileHandleForReading.closeFile()        // 부모 쪽 읽기 끝도 닫아야 읽는 쪽이 0 이 된다.
        let writer = input.fileHandleForWriting
        writer.ignoreSIGPIPE()
        XCTAssertThrowsError(try writer.write(contentsOf: Data(repeating: 0x41, count: 200_000)))
    }

    /// 죽인 프로세스도 그때까지 낸 출력은 돌려준다.
    func testTerminatedProcessStillYieldsWhatItWrote() throws {
        let (p, out, err) = try shell("printf partial; exec sleep 30")
        let o = PipeDrain(out), e = PipeDrain(err)
        // 정해진 시간만 재우지 않는다(느린 러너). 출력이 올 때까지 최대 10초 본다.
        for _ in 0..<200 where o.finish(grace: 0).isEmpty { Thread.sleep(forTimeInterval: 0.05) }
        p.terminate()
        p.waitUntilExit()
        XCTAssertEqual(String(decoding: o.finish(), as: UTF8.self), "partial")
        e.finish()
    }
}
