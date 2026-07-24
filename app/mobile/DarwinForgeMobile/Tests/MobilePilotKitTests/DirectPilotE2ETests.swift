#if os(macOS)
// DirectPilotE2ETests.swift — SPEC-P4 통합 E2E 하네스 (macOS 전용)
//
// 실 df-station ↔ 실 MobilePilotKit 컴포넌트를 맞붙여 6개 시나리오를 검증한다.
// station venv 부재 시 XCTSkip.
//
// P4.1: WebSocketRelayClient.connect() 를 사용하여 v1 계약 경로를 증명한다.
//   ① session.hello  (client → station)
//   ② session.welcome (station → client; awaitWelcome() 에서 소비)
//   ③ walklab.channel (station → client; receiveLoop → eventStream)

import XCTest
import Foundation
@testable import MobilePilotKit

final class DirectPilotE2ETests: XCTestCase {

    // MARK: - Station discovery

    static var stationDir: String {
        ProcessInfo.processInfo.environment["DF_STATION_DIR"]
            ?? "/Users/bbikiming/Documents/Darwin_op_gen2/station"
    }

    static var pythonPath: String {
        "\(stationDir)/.venv/bin/python"
    }

    // MARK: - State

    private var stationProc: Process?
    private var mockrobotProc: Process?
    private var tmpDir: URL!
    private var wsPort = 0
    private var cmdPort = 0
    private var estopPort = 0
    private var tel2Port = 0
    private var mjpegPort = 0
    private var jsonlURL: URL!
    private var relayClient: WebSocketRelayClient?
    private var eventBuffer: EventBuffer?
    private var eventForwardTask: Task<Void, Never>?

    // MARK: - Setup / teardown

    override func setUpWithError() throws {
        guard FileManager.default.fileExists(atPath: Self.pythonPath) else {
            throw XCTSkip("df-station venv not found at \(Self.pythonPath) — set DF_STATION_DIR")
        }

        // Allocate ephemeral ports
        wsPort    = Self.freePort()
        cmdPort   = Self.freePort()
        estopPort = Self.freePort()
        tel2Port  = Self.freePort()
        mjpegPort = Self.freePort()

        // Temp directory
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("df_e2e_\(ProcessInfo.processInfo.processIdentifier)_\(arc4random())")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        jsonlURL = tmpDir.appendingPathComponent("mockrobot.jsonl")

        // --- Start mockrobot ---
        let portsJson = """
        {"cmd":\(cmdPort),"estop":\(estopPort),"mjpeg":\(mjpegPort),\
        "tel2":\(tel2Port),"tel2_host":"127.0.0.1"}
        """
        mockrobotProc = try spawnAndWait(
            args: ["-m", "df_station.mockrobot",
                   "--out", jsonlURL.path,
                   "--ports", portsJson,
                   "--log-level", "WARNING"],
            readyMarker: "MOCKROBOT READY",
            timeout: 10
        )

        // --- Write e2e-config for station ---
        let configPath = tmpDir.appendingPathComponent("e2e-config.json")
        let cfg: [String: Any] = [
            "ws_host": "127.0.0.1",
            "ws_port": wsPort,
            "cmd_port": cmdPort,
            "estop_port": estopPort,
            "tel2_port": tel2Port,
            "robot_host": "127.0.0.1",
            "pilot_mode_file":       tmpDir.appendingPathComponent("df-pilot-mode").path,
            "walklab_channel_file":  tmpDir.appendingPathComponent("df-walklab-channel").path,
            "walklab_uplink_file":   tmpDir.appendingPathComponent("df-walklab-uplink").path,
            "mjpeg_url":  "http://127.0.0.1:\(mjpegPort)/?action=stream"
        ]
        let cfgData = try JSONSerialization.data(withJSONObject: cfg)
        try cfgData.write(to: configPath)

        // --- Start station ---
        stationProc = try spawnAndWait(
            args: ["-m", "df_station",
                   "--e2e-config", configPath.path,
                   "--log-level", "WARNING"],
            readyMarker: "STATION READY",
            timeout: 15
        )
    }

    override func tearDown() async throws {
        eventForwardTask?.cancel()
        eventForwardTask = nil
        eventBuffer = nil
        await relayClient?.close(reason: "tearDown")
        relayClient = nil

        stationProc?.terminate()
        stationProc?.waitUntilExit()
        stationProc = nil

        mockrobotProc?.terminate()
        mockrobotProc?.waitUntilExit()
        mockrobotProc = nil

        if let d = tmpDir {
            try? FileManager.default.removeItem(at: d)
            tmpDir = nil
        }
    }

    // MARK: - Scenario 1: 세션 확립

    func testScenario1_SessionEstablishment() async throws {
        let (_, token, rxCmdPort, rxEstopPort) = try await connectAndHandshake()

        // token: 16 alphanumeric chars
        XCTAssertEqual(token.count, 16, "token should be 16 chars")
        XCTAssertTrue(token.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0)
        }, "token should be alphanumeric")

        XCTAssertEqual(rxCmdPort,   cmdPort,   "cmdPort mismatch")
        XCTAssertEqual(rxEstopPort, estopPort, "estopPort mismatch")

        // walklab_channel_file: "{token} {estop} {cmd}"
        let channelFile = tmpDir.appendingPathComponent("df-walklab-channel")
        var content: String?
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            content = try? String(contentsOf: channelFile, encoding: .utf8)
            if content != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let c = content else {
            XCTFail("walklab_channel_file was not written")
            return
        }
        let parts = c.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        XCTAssertEqual(parts.count, 3, "channel file should have 3 space-separated fields")
        if parts.count >= 1 { XCTAssertEqual(String(parts[0]), token) }
    }

    // MARK: - Scenario 2: 핫패스 왕복

    func testScenario2_HotpathRoundtrip() async throws {
        let (_, token, _, _) = try await connectAndHandshake()

        let cmdSender   = NWUDPSender(host: "127.0.0.1", port: UInt16(cmdPort))
        let estopSender = NWUDPSender(host: "127.0.0.1", port: UInt16(estopPort))
        let hotpath     = UDPHotpathController(cmdSender: cmdSender, estopSender: estopSender)
        hotpath.configure(token: token, cmdPort: cmdPort, estopPort: estopPort)
        hotpath.arm()
        hotpath.startLoop()

        // 20Hz × 2s ≈ 40 packets
        try await Task.sleep(nanoseconds: 2_100_000_000)
        hotpath.stopLoop()
        try await Task.sleep(nanoseconds: 300_000_000)   // flush

        let dfcmd = readJSONL().filter { $0["type"] as? String == "DFCMD" }
        let seqs  = dfcmd.compactMap { $0["seq"] as? Int }

        XCTAssertGreaterThanOrEqual(dfcmd.count, 35,
            "Expected ≥35 DFCMD packets in 2s at 20Hz (got \(dfcmd.count))")

        // All seqs must be odd (phone namespace)
        let nonOdd = seqs.filter { $0 % 2 != 1 }
        XCTAssertTrue(nonOdd.isEmpty, "All seqs must be odd; found even: \(nonOdd)")

        // Seqs must be strictly increasing
        for i in 1 ..< seqs.count {
            XCTAssertGreaterThan(seqs[i], seqs[i - 1],
                "seq not monotonically increasing at index \(i): \(seqs[i-1]) → \(seqs[i])")
        }

        // 100% parse success
        let parseErrors = readJSONL().filter { $0["type"] as? String == "DFCMD_PARSE_ERROR" }
        XCTAssertEqual(parseErrors.count, 0, "No parse errors expected")
    }

    // MARK: - Scenario 3: E-STOP

    func testScenario3_EStop() async throws {
        let (client, token, _, _) = try await connectAndHandshake()

        let cmdSender   = NWUDPSender(host: "127.0.0.1", port: UInt16(cmdPort))
        let estopSender = NWUDPSender(host: "127.0.0.1", port: UInt16(estopPort))
        let hotpath     = UDPHotpathController(cmdSender: cmdSender, estopSender: estopSender)
        hotpath.configure(token: token, cmdPort: cmdPort, estopPort: estopPort)

        // --- UDP hot-path E-STOP (3 datagrams from phone at 0/50/100ms) ---
        let t0 = Int64(Date().timeIntervalSince1970 * 1000)
        hotpath.sendEstop(unixMillis: t0)

        // --- WS pilot.estop (station relays another 3 datagrams) ---
        let builder = CommandBuilder()
        try await client.sendFireAndForget(builder.estop())

        // Wait: 150ms (UDP burst) + WS roundtrip + 150ms (station burst) + margin
        try await Task.sleep(nanoseconds: 600_000_000)

        let estopRecs = readJSONL().filter { $0["type"] as? String == "DF-ESTOP" }

        // UDP path: first 3 packets
        XCTAssertGreaterThanOrEqual(estopRecs.count, 3,
            "Expected ≥3 DF-ESTOP records (phone UDP path)")

        // Interval check: t_rx[1]-t_rx[0] ≈ 50ms, t_rx[2]-t_rx[0] ≈ 100ms (±40ms)
        let ts = estopRecs.prefix(3).compactMap { $0["t_rx"] as? Int }
        if ts.count >= 3 {
            let gap1 = ts[1] - ts[0]
            let gap2 = ts[2] - ts[0]
            XCTAssertLessThan(abs(gap1 - 50),  80, "First gap should be ~50ms, got \(gap1)ms")
            XCTAssertLessThan(abs(gap2 - 100), 80, "Second gap should be ~100ms, got \(gap2)ms")
        }

        // WS path: drain until command.accepted (vision.status events may interleave)
        let wsReply = await receiveUntilInbound(
            match: { if case .commandAccepted = $0 { return true }; return false },
            timeoutSec: 4
        )
        if wsReply == nil {
            XCTFail("No command.accepted received for pilot.estop within 4s")
        }

        // Total records ≥ 6 (3 UDP + 3 WS-relayed)
        XCTAssertGreaterThanOrEqual(estopRecs.count, 6,
            "Expected ≥6 DF-ESTOP (3 phone UDP + 3 WS relay); got \(estopRecs.count)")
    }

    // MARK: - Scenario 4: 모드 전이 + 단일 작성자

    func testScenario4_ModeTransitionAndSingleWriter() async throws {
        let (client, token, _, _) = try await connectAndHandshake()

        let cmdSender   = NWUDPSender(host: "127.0.0.1", port: UInt16(cmdPort))
        let estopSender = NWUDPSender(host: "127.0.0.1", port: UInt16(estopPort))
        let hotpath     = UDPHotpathController(cmdSender: cmdSender, estopSender: estopSender)
        hotpath.configure(token: token, cmdPort: cmdPort, estopPort: estopPort)
        hotpath.arm()
        hotpath.startLoop()

        // Collect some phone (odd) seqs
        try await Task.sleep(nanoseconds: 400_000_000)
        let beforeCount = readJSONL().filter { $0["type"] as? String == "DFCMD" }.count

        // --- Switch to face mode ---
        let builder = CommandBuilder()
        try await client.sendFireAndForget(builder.pilotMode(.face))

        // Drain: command.accepted + mode.changed (vision.status events may interleave)
        var modeChangedWriter: String?
        if let modeEvt = await receiveUntilInbound(
            match: { if case .modeChanged = $0 { return true }; return false },
            timeoutSec: 4
        ), case .modeChanged(let env) = modeEvt {
            modeChangedWriter = env.payload.writer.rawValue
        }
        XCTAssertEqual(modeChangedWriter, "vision",
            "face mode → writer should be 'vision'")

        // Stop phone from sending (vision is active writer)
        hotpath.setVisionActive(true)
        try await Task.sleep(nanoseconds: 400_000_000)
        let afterFace = readJSONL().filter { $0["type"] as? String == "DFCMD" }.count

        // In face mode phone should have stopped → no new DFCMD
        // (allowance: loop may have fired 1-2 more before setVisionActive takes effect)
        XCTAssertLessThanOrEqual(afterFace - beforeCount, 4,
            "Phone should stop sending DFCMD in face mode (visionActive=true)")

        // Collect vision.status at 10Hz
        var visionStatusCount = 0
        let vsDeadline = Date().addingTimeInterval(1.5)
        while Date() < vsDeadline {
            guard let msg = await receiveInbound(timeoutSec: 0.5) else { continue }
            if case .visionStatus = msg { visionStatusCount += 1 }
        }
        XCTAssertGreaterThanOrEqual(visionStatusCount, 8,
            "Expected ≥8 vision.status in 1.5s at 10Hz (got \(visionStatusCount))")

        // --- Switch back to manual ---
        try await client.sendFireAndForget(builder.pilotMode(.manual))
        var manualWriter: String?
        if let modeEvt = await receiveUntilInbound(
            match: { if case .modeChanged = $0 { return true }; return false },
            timeoutSec: 4
        ), case .modeChanged(let env) = modeEvt {
            manualWriter = env.payload.writer.rawValue
        }
        XCTAssertEqual(manualWriter, "phone",
            "manual mode → writer should be 'phone'")

        hotpath.stopLoop()
    }

    // MARK: - Scenario 5: 텔레메트리 미러

    func testScenario5_TelemetryMirror() async throws {
        let (client, _, _, _) = try await connectAndHandshake()

        var tel2Count = 0
        var hasSeqApplied = false
        let start = Date()
        let deadline = start.addingTimeInterval(3.0)

        while Date() < deadline {
            guard let msg = await receiveInbound(timeoutSec: 0.5) else { continue }
            guard case .telemetryTel2(let env) = msg else { continue }
            tel2Count += 1
            if env.payload.fields["seq_applied"] != nil {
                hasSeqApplied = true
            }
        }

        let elapsed = Date().timeIntervalSince(start)
        let hz = Double(tel2Count) / elapsed

        XCTAssertGreaterThanOrEqual(tel2Count, 1,
            "Expected ≥1 telemetry.tel2 messages in \(elapsed)s")
        XCTAssertLessThanOrEqual(hz, 17.0,
            "tel2 mirror should be ≤15Hz (±2 tolerance); got \(String(format:"%.1f",hz))Hz")
        XCTAssertTrue(hasSeqApplied,
            "telemetry.tel2 fields should include 'seq_applied'")
    }

    // MARK: - Scenario 6: FPV

    // @MainActor: URLSession의 CFNetwork stack (CFSocket) attaches to the calling
    // thread's RunLoop. On cooperative Swift concurrency threads the RunLoop is idle,
    // so dataTask delegates never fire. Running on the main actor (main RunLoop active)
    // ensures delegate callbacks reach MJPEGStreamAdapter.
    @MainActor
    func testScenario6_FPV() async throws {
        let _ = try await connectAndHandshake()

        let mjpegURL = URL(string: "http://127.0.0.1:\(mjpegPort)/?action=stream")!

        // MJPEGStreamAdapter uses URLSessionDataDelegate.
        // waitForExpectations spins the RunLoop so URLSession delegates fire.
        let exp = expectation(description: "MJPEG ≥3 frames")
        exp.expectedFulfillmentCount = 3
        exp.assertForOverFulfill = false

        let adapter = MJPEGStreamAdapter { _ in exp.fulfill() }
        adapter.start(url: mjpegURL)
        defer { adapter.stop() }

        // Server sends 10 frames at 10fps (~1s); wait up to 8s.
        waitForExpectations(timeout: 8)

        let frameAge = adapter.lastFrameDate.map { Date().timeIntervalSince($0) }
        let healthy  = isCamHealthy(frameAgeSec: frameAge, tel2AgeMs: nil)
        XCTAssertTrue(healthy,
            "isCamHealthy should be true after receiving frames (frameAge=\(String(describing: frameAge))s)")
    }

    // MARK: - Helpers

    /// WS handshake using production WebSocketRelayClient (v1 contract):
    ///   ① sends session.hello via connect()
    ///   ② awaitWelcome() consumes session.welcome internally
    ///   ③ walklab.channel arrives via receiveLoop → eventStream
    /// Returns (client, token, cmdPort, estopPort).
    private func connectAndHandshake() async throws
        -> (WebSocketRelayClient, String, Int, Int)
    {
        let client = WebSocketRelayClient(
            session: URLSession(configuration: .default),
            pingIntervalMs: 0   // disable keepalive pings in E2E tests
        )
        relayClient = client

        let hello = HelloPayload(
            appVersion: "e2e-test",
            deviceName: "XCTest",
            deviceId: "test-e2e",
            pairingCode: ""
        )
        let endpoint = RelayEndpoint(host: "127.0.0.1", port: wsPort, pairingCode: "")
        let request  = RelayConnectRequest(endpoint: endpoint, hello: hello)

        // connect() sends session.hello and awaits session.welcome internally.
        try await client.connect(request)

        // Start a persistent forwarder: a SINGLE consumer of eventStream → EventBuffer.
        // AsyncStream is single-consumer; this ensures no duplicate iterators.
        let buffer = EventBuffer()
        eventBuffer = buffer
        eventForwardTask = Task {
            for await msg in client.eventStream {
                buffer.push(msg)
            }
        }

        // walklab.channel is the first event yielded by receiveLoop after welcome.
        let channelTimeout = 5.0
        if let msg = await receiveInbound(timeoutSec: channelTimeout),
           case .walklabChannel(let env) = msg {
            return (client, env.payload.token, env.payload.cmdPort, env.payload.estopPort)
        }

        throw NSError(domain: "E2E", code: 2,
                      userInfo: [NSLocalizedDescriptionKey:
                        "Timed out waiting for walklab.channel (\(channelTimeout)s)"])
    }

    /// Poll EventBuffer with 10ms granularity until a message arrives or timeout.
    /// EventBuffer is populated by the persistent forwarder task in connectAndHandshake().
    private func receiveInbound(timeoutSec: Double) async -> InboundMessage? {
        guard let buffer = eventBuffer else { return nil }
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if let msg = buffer.tryPop() { return msg }
            try? await Task.sleep(nanoseconds: 10_000_000)   // 10ms poll
        }
        return nil
    }

    /// Drain EventBuffer until a message matches `match`, within timeoutSec. Returns nil on timeout.
    private func receiveUntilInbound(match: (InboundMessage) -> Bool,
                                      timeoutSec: Double) async -> InboundMessage? {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            guard let msg = await receiveInbound(timeoutSec: min(0.5, remaining))
            else { continue }
            if match(msg) { return msg }
        }
        return nil
    }

    /// Read all JSONL records from mockrobot log.
    private func readJSONL() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: jsonlURL),
              let text = String(data: data, encoding: .utf8)
        else { return [] }
        return text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line -> [String: Any]? in
                guard let d = line.data(using: .utf8) else { return nil }
                return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
            }
    }

    /// Build a JSON WS message string (kept for backward compat; no longer used in scenarios).
    private func jsonMsg(type: String, id: String,
                         payload: [String: Any] = [:]) -> String {
        let obj: [String: Any] = [
            "v": 1,
            "id": id,
            "type": type,
            "sentAt": "2026-01-01T00:00:00.000Z",
            "payload": payload
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8)
        else { return "{}" }
        return s
    }

    // MARK: - Port allocation

    static func freePort() -> Int {
        var addr = sockaddr_in()
        addr.sin_family  = sa_family_t(AF_INET)
        addr.sin_port    = 0
        addr.sin_addr    = in_addr(s_addr: INADDR_ANY)
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        defer { Darwin.close(fd) }
        withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                var reuse: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var outLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &outLen)
            }
        }
        return Int(addr.sin_port.bigEndian)
    }

    // MARK: - Process management

    /// Spawn python process, wait for readyMarker on stdout, then return.
    private func spawnAndWait(args: [String], readyMarker: String,
                              timeout: Double) throws -> Process
    {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Self.pythonPath)
        proc.arguments     = args
        proc.currentDirectoryURL = URL(fileURLWithPath: Self.stationDir)
        // Keep stdout open so marker can be read; stderr discarded
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError  = errPipe
        try proc.run()

        // Keep reading stdout to avoid blocking the child process write buffer
        let sem = DispatchSemaphore(value: 0)
        var signalled = false
        outPipe.fileHandleForReading.readabilityHandler = { fh in
            let chunk = fh.availableData
            if !signalled,
               let s = String(data: chunk, encoding: .utf8),
               s.contains(readyMarker) {
                signalled = true
                sem.signal()
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { fh in
            _ = fh.availableData   // drain stderr
        }

        let result = sem.wait(timeout: .now() + timeout)
        if result == .timedOut || !signalled {
            proc.terminate()
            throw NSError(domain: "E2E", code: 10,
                          userInfo: [NSLocalizedDescriptionKey:
                            "Process with args \(args) never printed '\(readyMarker)' within \(timeout)s"])
        }
        return proc
    }
}

// MARK: - EventBuffer: thread-safe FIFO for InboundMessage events

/// Single-consumer event buffer. A persistent Task forwards AsyncStream<InboundMessage>
/// into this buffer so test helpers can poll without creating multiple stream iterators.
private final class EventBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [InboundMessage] = []

    func push(_ msg: InboundMessage) {
        lock.lock(); defer { lock.unlock() }
        events.append(msg)
    }

    func tryPop() -> InboundMessage? {
        lock.lock(); defer { lock.unlock() }
        guard !events.isEmpty else { return nil }
        return events.removeFirst()
    }
}

// MARK: - Thread-safe counter (for frame counting in async context)

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return _value
    }
    func increment() {
        lock.lock(); defer { lock.unlock() }
        _value += 1
    }
}

#endif
