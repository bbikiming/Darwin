import Foundation

/// 자식 프로세스의 출력 파이프를 **프로세스가 도는 동안** 비운다.
///
/// 왜 필요한가: `waitUntilExit()` 뒤에 `readDataToEndOfFile()` 을 부르는 흔한 순서는 출력이
/// 파이프 버퍼(64 KB)를 넘으면 멈춘다 — 자식은 쓰기에서 막혀 끝나지 못하고, 부모는 끝나기를
/// 기다리느라 읽지 않는다. SSH 원격 명령(`dmesg`, 긴 로그)이 그렇게 "타임아웃"으로 죽었다(2026-12-25).
///
/// 쓰는 순서:
/// ```swift
/// try process.run()
/// let out = PipeDrain(outPipe), err = PipeDrain(errPipe)   // run 직후, stdin 을 쓰기 전에
/// process.waitUntilExit()
/// let data = out.finish()
/// ```
///
/// 읽기는 전용 스레드에서 한다(막히는 read 로 GCD 풀을 굶기지 않으려고).
public final class PipeDrain: @unchecked Sendable {
    /// 이보다 많은 출력은 버린다(계속 읽기는 한다 — 자식이 막히지 않게). `isTruncated` 로 알린다.
    public static let defaultLimit = 8 * 1024 * 1024
    /// 프로세스가 끝난 뒤 파이프가 닫히기를 기다리는 시간. 자식이 남긴 손자 프로세스(ssh 의 연결
    /// 재사용 마스터 등)가 파이프를 쥐고 있으면 EOF 가 오지 않는다 — 그때는 받은 만큼만 돌려준다.
    public static let defaultGrace: TimeInterval = 2

    private let lock = NSLock()
    private var buffer = Data()
    private var truncated = false
    private var sawEOF = false
    private let done = DispatchGroup()

    public init(_ pipe: Pipe, limit: Int = PipeDrain.defaultLimit) {
        let handle = pipe.fileHandleForReading
        done.enter()
        let thread = Thread { [self] in
            // read(2) 를 직접 쓴다: 있는 만큼만 바로 돌려주므로, 기다리다 그만둘 때도 그때까지 온 것이
            // 버퍼에 있다(FileHandle 의 길이 지정 읽기는 그만큼 찰 때까지 붙잡는다).
            let fd = handle.fileDescriptor
            var chunk = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                if n > 0 {
                    append(chunk[0..<n], limit: limit)
                } else if n == 0 {
                    lock.lock(); sawEOF = true; lock.unlock()   // EOF — 쓰는 쪽이 모두 닫혔다.
                    break
                } else if errno != EINTR && errno != EAGAIN {
                    break                              // 읽기 오류(닫힌 fd 등) — EOF 로 치지 않는다.
                }
            }
            _ = handle                                 // 스레드가 끝날 때까지 fd 를 살려 둔다.
            done.leave()
        }
        thread.name = "PipeDrain"
        thread.stackSize = 256 * 1024
        thread.start()
    }

    private func append(_ bytes: ArraySlice<UInt8>, limit: Int) {
        lock.lock(); defer { lock.unlock() }
        let room = limit - buffer.count
        if room >= bytes.count {
            buffer.append(contentsOf: bytes)
        } else {
            if room > 0 { buffer.append(contentsOf: bytes.prefix(room)) }
            truncated = true
        }
    }

    /// 프로세스가 끝난 뒤 부른다. 파이프가 닫힐 때까지 `grace` 초 기다리고, 그때까지 받은 것을 돌려준다.
    /// 여러 번 불러도 된다.
    @discardableResult
    public func finish(grace: TimeInterval = PipeDrain.defaultGrace) -> Data {
        finish(until: .now() + grace)
    }

    /// 마감 시각까지만 기다린다. 파이프 둘을 같은 마감으로 끝낼 때 쓴다 — 각자 `grace` 를 주면
    /// 손자가 둘 다 쥐고 있을 때 기다림이 두 배가 된다.
    @discardableResult
    public func finish(until deadline: DispatchTime) -> Data {
        _ = done.wait(timeout: deadline)
        lock.lock(); defer { lock.unlock() }
        return buffer
    }

    /// 표준 출력·오류를 한 마감으로 함께 끝낸다.
    public static func finish(_ out: PipeDrain, _ err: PipeDrain,
                              grace: TimeInterval = PipeDrain.defaultGrace) -> (out: Data, err: Data) {
        let deadline = DispatchTime.now() + grace
        return (out.finish(until: deadline), err.finish(until: deadline))
    }

    /// 한도를 넘어 뒤쪽을 버렸는가.
    public var isTruncated: Bool { lock.lock(); defer { lock.unlock() }; return truncated }
    /// 파이프가 끝까지 닫혔는가. `finish` 뒤에도 false 면 다른 프로세스가 파이프를 쥐고 있거나
    /// 읽기 오류가 났다.
    public var reachedEOF: Bool { lock.lock(); defer { lock.unlock() }; return sawEOF }
}

public extension FileHandle {
    /// 이 핸들에 쓰다가 읽는 쪽이 사라져도 프로세스가 죽지 않게 한다.
    ///
    /// 자식의 stdin 파이프에 쓰는 도중 자식이 먼저 끝나면 write(2) 가 SIGPIPE 를 올리고, 기본
    /// 처리는 **앱 종료**다 — `try?` 로는 막히지 않는다(실험으로 확인: 종료 코드 141). 이걸 켜 두면
    /// 신호 대신 EPIPE 오류가 돌아와 `try` 가 받는다. 쓰기 전에 한 번 부른다.
    func ignoreSIGPIPE() {
        _ = fcntl(fileDescriptor, F_SETNOSIGPIPE, 1)
    }
}
