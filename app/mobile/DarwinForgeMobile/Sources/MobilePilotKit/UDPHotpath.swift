import Foundation
import Network

// MARK: - UDP Sender Protocol (테스트 주입성 — SPEC-P3 §3)
//
// 비유: 우체통처럼 — 편지(데이터)를 넣으면 내부 경로(NW/Mock)는 교환 가능.

public protocol UDPSender: Sendable {
    /// 단발 UDP 데이터그램 송신. 실패 시 무시 (UDP 무확인 전송).
    func send(_ data: Data) async
}

// MARK: - Scheduler Protocol (타이밍 주입 — 3연발 테스트)

public protocol UDPScheduler: Sendable {
    /// 지연 후 클로저 실행. 테스트에서 즉시 실행 목으로 교체.
    func schedule(afterMs: Int, action: @Sendable @escaping () -> Void)
}

public struct LiveUDPScheduler: UDPScheduler, Sendable {
    public init() {}
    public func schedule(afterMs: Int, action: @Sendable @escaping () -> Void) {
        let ns = DispatchTimeInterval.milliseconds(afterMs)
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + ns) {
            action()
        }
    }
}

// MARK: - NWConnection 기반 UDP 발신기 (SPEC-P3 §3)

public final class NWUDPSender: UDPSender, @unchecked Sendable {
    private let connection: NWConnection
    private let lock = NSLock()
    private var started = false

    public init(host: String, port: UInt16) {
        let nwHost = NWEndpoint.Host(host)
        let nwPort = NWEndpoint.Port(rawValue: port)!
        let params = NWParameters.udp
        params.prohibitedInterfaceTypes = []
        connection = NWConnection(host: nwHost, port: nwPort, using: params)
    }

    public func send(_ data: Data) async {
        lock.lock()
        if !started {
            connection.start(queue: .global(qos: .userInteractive))
            started = true
        }
        lock.unlock()
        connection.send(content: data, completion: .contentProcessed { _ in })
    }
}

// MARK: - Recording UDP Sender (테스트용 목)

public final class RecordingUDPSender: UDPSender, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [Data] = []

    public init() {}

    public func send(_ data: Data) async {
        lock.lock(); defer { lock.unlock() }
        _sent.append(data)
    }

    public var sent: [Data] {
        lock.lock(); defer { lock.unlock() }
        return _sent
    }

    public var sentStrings: [String] {
        sent.compactMap { String(data: $0, encoding: .utf8) }
    }
}

// MARK: - DFCMD 봉투 빌더 (SPEC-P3 §3)

public enum DFCMDBuilder {
    /// `DFCMD {token} {seq} {line}` ASCII 페이로드.
    public static func build(token: String, seq: UInt64, line: String) -> Data {
        let payload = "DFCMD \(token) \(seq) \(line)"
        return Data(payload.utf8)
    }
}

// MARK: - E-STOP 페이로드 빌더 (SPEC-P3 §3)

public enum EStopUDPBuilder {
    /// `DF-ESTOP v1 {token} {unixMillis}` ASCII 페이로드.
    public static func build(token: String, unixMillis: Int64) -> Data {
        let payload = "DF-ESTOP v1 \(token) \(unixMillis)"
        return Data(payload.utf8)
    }
}

// MARK: - UDPSenderFactory (SPEC-P3 §3, 테스트 주입성)

/// UDP 송신기 팩토리 — 실 배선(NW)과 테스트 목(Recording) 교환 지점.
public protocol UDPSenderFactory: Sendable {
    func make(host: String, port: UInt16) -> UDPSender
}

/// 프로덕션 팩토리: NWConnection 기반 UDP 소켓 생성.
public struct NWUDPSenderFactory: UDPSenderFactory, Sendable {
    public init() {}
    public func make(host: String, port: UInt16) -> UDPSender {
        NWUDPSender(host: host, port: port)
    }
}

/// 테스트 팩토리: RecordingUDPSender 반환. `made` 로 생성된 인스턴스 접근 가능.
public final class RecordingUDPSenderFactory: UDPSenderFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var _made: [RecordingUDPSender] = []

    public init() {}

    public func make(host: String, port: UInt16) -> UDPSender {
        let sender = RecordingUDPSender()
        lock.lock(); defer { lock.unlock() }
        _made.append(sender)
        return sender
    }

    /// 생성 순서대로 반환 (0=cmd, 1=estop).
    public var made: [RecordingUDPSender] {
        lock.lock(); defer { lock.unlock() }
        return _made
    }
}

// MARK: - Recording Scheduler (테스트용)

public final class RecordingScheduler: UDPScheduler, @unchecked Sendable {
    public struct ScheduledItem: Sendable {
        public let afterMs: Int
        public let action: @Sendable () -> Void
    }
    private let lock = NSLock()
    private var _items: [(afterMs: Int, action: @Sendable () -> Void)] = []

    public init() {}

    public func schedule(afterMs: Int, action: @Sendable @escaping () -> Void) {
        lock.lock(); defer { lock.unlock() }
        _items.append((afterMs: afterMs, action: action))
    }

    /// 등록된 모든 액션을 즉시 동기 실행 (테스트에서 타이밍 재현).
    public func flush() {
        lock.lock()
        let items = _items
        _items.removeAll()
        lock.unlock()
        for item in items { item.action() }
    }

    public var scheduledDelays: [Int] {
        lock.lock(); defer { lock.unlock() }
        return _items.map(\.afterMs)
    }
}

// MARK: - UDP Hotpath 컨트롤러 (SPEC-P3 §3)
//
// 역할:
//   - 20Hz DFCMD 루프 (ARM 상태, 수동 모드에서만, 홀수 seq)
//   - E-STOP 3연발 (모드/ARM 무관)
//   - 추종 모드(writer == .vision) 에서 DFCMD 송신 정지

public final class UDPHotpathController: @unchecked Sendable {
    // MARK: - Dependencies (모두 주입 가능)

    private var cmdSender: UDPSender
    private var estopSender: UDPSender
    private let scheduler: UDPScheduler
    private let clock: PilotClock

    // MARK: - Channel 파라미터 (walklab.channel 수신 후 설정)

    private let lock = NSLock()
    private var token: String = ""
    private var cmdPort: Int = 17374
    private var estopPort: Int = 17372

    // MARK: - 상태

    private var armed = false
    /// 추종 모드 활성 여부 (writer == .vision → 송신 정지).
    private var visionActive = false
    private var nextSeq: UInt64 = 1   // 홀수만 (1, 3, 5...)
    private var sendTask: Task<Void, Never>?

    // MARK: - 마지막 입력 (walk input → DFCMD 라인)

    private var lastInput: V2TwistInput = .stop

    // MARK: - Init

    public init(
        cmdSender: UDPSender,
        estopSender: UDPSender,
        scheduler: UDPScheduler = LiveUDPScheduler(),
        clock: PilotClock = LiveClock()
    ) {
        self.cmdSender = cmdSender
        self.estopSender = estopSender
        self.scheduler = scheduler
        self.clock = clock
    }

    // MARK: - 채널 파라미터 설정 (walklab.channel 수신 시)

    public func configure(token: String, cmdPort: Int, estopPort: Int) {
        lock.lock(); defer { lock.unlock() }
        self.token = token
        self.cmdPort = cmdPort
        self.estopPort = estopPort
    }

    /// walklab.channel 수신 시 실 NW 소켓으로 송신기 교체 (SPEC-P3 §3 안전 실배선).
    /// factory 주입으로 테스트에서 Recording 목으로 검증 가능.
    public func replaceSenders(using factory: UDPSenderFactory,
                                host: String, cmdPort: UInt16, estopPort: UInt16) {
        lock.lock(); defer { lock.unlock() }
        self.cmdSender = factory.make(host: host, port: cmdPort)
        self.estopSender = factory.make(host: host, port: estopPort)
    }

    // MARK: - ARM / DISARM

    public func arm() {
        lock.lock(); defer { lock.unlock() }
        armed = true
    }

    public func disarm() {
        lock.lock(); defer { lock.unlock() }
        armed = false
    }

    // MARK: - 비전 모드 전환

    /// `mode.changed.writer == .vision` 이면 true — DFCMD 송신 정지.
    public func setVisionActive(_ active: Bool) {
        lock.lock(); defer { lock.unlock() }
        visionActive = active
    }

    // MARK: - 입력 업데이트 (조이스틱)

    public func updateInput(_ input: V2TwistInput) {
        lock.lock(); defer { lock.unlock() }
        lastInput = input
    }

    // MARK: - 20Hz 루프 시작/중지

    /// 20Hz DFCMD 루프 시작.
    public func startLoop() {
        guard sendTask == nil else { return }
        sendTask = Task { [weak self] in await self?.sendLoop() }
    }

    public func stopLoop() {
        sendTask?.cancel()
        sendTask = nil
    }

    // MARK: - E-STOP 3연발 (SPEC-P3 §3: 0/50/100ms)

    public func sendEstop(unixMillis: Int64) {
        let payload = EStopUDPBuilder.build(token: token, unixMillis: unixMillis)
        // 즉시 첫 발
        Task { [cmdSender = self.estopSender] in await cmdSender.send(payload) }
        // 50ms 후
        scheduler.schedule(afterMs: 50) { [estopSender = self.estopSender, payload] in
            Task { await estopSender.send(payload) }
        }
        // 100ms 후
        scheduler.schedule(afterMs: 100) { [estopSender = self.estopSender, payload] in
            Task { await estopSender.send(payload) }
        }
    }

    // MARK: - 단발 DFCMD 송신 (조이스틱 이벤트)

    public func sendOnce(input: V2TwistInput, tTxMs: Int64) async {
        let (canSend, seq, tok) = lock.withLock { () -> (Bool, UInt64, String) in
            guard armed && !visionActive else { return (false, 0, "") }
            let s = nextSeq
            nextSeq += 2   // 홀수 유지
            return (true, s, token)
        }
        guard canSend else { return }
        let line = V2TwistSerializer.serialize(input, seq: seq, tTxMs: tTxMs)
        let data = DFCMDBuilder.build(token: tok, seq: seq, line: line)
        await cmdSender.send(data)
    }

    // MARK: - Private: 20Hz 루프

    private func sendLoop() async {
        let intervalMs = 50   // 20Hz = 50ms
        while !Task.isCancelled {
            await clock.sleep(milliseconds: intervalMs)
            if Task.isCancelled { return }

            let (canSend, seq, tok, input) = lock.withLock {
                () -> (Bool, UInt64, String, V2TwistInput) in
                guard armed && !visionActive else { return (false, 0, "", .stop) }
                let s = nextSeq
                nextSeq += 2
                return (true, s, token, lastInput)
            }
            guard canSend else { continue }

            let tTxMs = Int64(clock.now().timeIntervalSince1970 * 1000)
            let line = V2TwistSerializer.serialize(input, seq: seq, tTxMs: tTxMs)
            let data = DFCMDBuilder.build(token: tok, seq: seq, line: line)
            await cmdSender.send(data)
        }
    }
}

private extension NSLock {
    @discardableResult
    func withLock<T>(_ body: () -> T) -> T {
        lock(); defer { unlock() }
        return body()
    }
}
