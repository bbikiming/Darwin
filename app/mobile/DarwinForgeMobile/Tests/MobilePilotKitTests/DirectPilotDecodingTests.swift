import XCTest
@testable import MobilePilotKit

// MARK: - SPEC-P3 §6 그룹 4: 신규 메시지 디코딩 라운드트립

final class DirectPilotDecodingTests: XCTestCase {

    // MARK: - 헬퍼

    private func makeEnvelope<P: Codable & Sendable>(
        type: String, payload: P
    ) throws -> Data {
        let env = RelayEnvelope(
            id: "test_001",
            type: type,
            sentAt: Date(timeIntervalSince1970: 0),
            payload: payload
        )
        return try RelayCodec.encode(env)
    }

    // MARK: - walklab.channel 라운드트립

    func test_walklabChannel_roundtrip() throws {
        let payload = WalklabChannelPayload(
            token: "ABCD1234EFGH5678",
            robotHost: "darwin-m2.local",
            cmdPort: 17374,
            estopPort: 17372,
            seqNamespace: "odd",
            mjpegUrl: "http://darwin-m2.local:8080/mjpeg",
            dialect: "v2"
        )
        let data = try makeEnvelope(type: "walklab.channel", payload: payload)
        let msg = try InboundDecoder.decode(data)

        guard case .walklabChannel(let env) = msg else {
            return XCTFail("walklabChannel 케이스 기대, got \(msg)")
        }
        XCTAssertEqual(env.payload.token, "ABCD1234EFGH5678")
        XCTAssertEqual(env.payload.cmdPort, 17374)
        XCTAssertEqual(env.payload.estopPort, 17372)
        XCTAssertEqual(env.payload.seqNamespace, "odd")
        XCTAssertEqual(env.payload.dialect, "v2")
        XCTAssertEqual(env.payload.mjpegUrl, "http://darwin-m2.local:8080/mjpeg")
    }

    // MARK: - mode.changed 라운드트립

    func test_modeChanged_roundtrip() throws {
        let payload = ModeChangedPayload(
            mode: .manual,
            writer: .phone,
            reason: .userRequest
        )
        let data = try makeEnvelope(type: "mode.changed", payload: payload)
        let msg = try InboundDecoder.decode(data)

        guard case .modeChanged(let env) = msg else {
            return XCTFail("modeChanged 기대")
        }
        XCTAssertEqual(env.payload.mode, .manual)
        XCTAssertEqual(env.payload.writer, .phone)
        XCTAssertEqual(env.payload.reason, .userRequest)
    }

    func test_modeChanged_visionWriter() throws {
        let payload = ModeChangedPayload(mode: .color, writer: .vision, reason: .joystickOverride)
        let data = try makeEnvelope(type: "mode.changed", payload: payload)
        let msg = try InboundDecoder.decode(data)

        guard case .modeChanged(let env) = msg else { return XCTFail() }
        XCTAssertEqual(env.payload.writer, .vision)
        XCTAssertEqual(env.payload.reason, .joystickOverride)
    }

    func test_modeChanged_unknownReason_fallback() throws {
        // 미등록 reason → .unknown fallback
        let json = """
        {"v":1,"id":"t1","type":"mode.changed","sentAt":"1970-01-01T00:00:00.000Z",\
        "payload":{"mode":"manual","writer":"phone","reason":"novelFutureReason"}}
        """.data(using: .utf8)!
        let msg = try InboundDecoder.decode(json)
        guard case .modeChanged(let env) = msg else { return XCTFail() }
        XCTAssertEqual(env.payload.reason, .unknown)
    }

    // MARK: - vision.status 라운드트립

    func test_visionStatus_withBox() throws {
        let box = VisionBox(x: 0.3, y: 0.4, w: 0.2, h: 0.15)
        let payload = VisionStatusPayload(
            mode: .color,
            state: .lock,
            box: box,
            conf: 0.92,
            sizeNorm: 0.04,
            frameAgeMs: 33,
            detFps: 9.8
        )
        let data = try makeEnvelope(type: "vision.status", payload: payload)
        let msg = try InboundDecoder.decode(data)

        guard case .visionStatus(let env) = msg else { return XCTFail() }
        XCTAssertEqual(env.payload.state, .lock)
        XCTAssertEqual(env.payload.box?.x ?? -1, 0.3, accuracy: 1e-9)
        XCTAssertEqual(env.payload.conf ?? -1, 0.92, accuracy: 1e-9)
    }

    func test_visionStatus_noBox() throws {
        let payload = VisionStatusPayload(mode: .manual, state: .search, box: nil)
        let data = try makeEnvelope(type: "vision.status", payload: payload)
        let msg = try InboundDecoder.decode(data)

        guard case .visionStatus(let env) = msg else { return XCTFail() }
        XCTAssertNil(env.payload.box)
        XCTAssertEqual(env.payload.state, .search)
    }

    // MARK: - telemetry.tel2 라운드트립

    func test_telemetryTel2_roundtrip() throws {
        let payload = TelemetryTel2Payload(
            fields: ["pitch": 1.2, "roll": -0.5],
            raw: "raw_line_here",
            ageMs: 10
        )
        let data = try makeEnvelope(type: "telemetry.tel2", payload: payload)
        let msg = try InboundDecoder.decode(data)

        guard case .telemetryTel2(let env) = msg else { return XCTFail() }
        XCTAssertEqual(env.payload.ageMs, 10)
        XCTAssertEqual(env.payload.raw, "raw_line_here")
        XCTAssertEqual(env.payload.fields["pitch"] ?? -1, 1.2, accuracy: 1e-9)
    }

    // MARK: - pilot.mode 인코딩

    func test_pilotMode_encoding() throws {
        let builder = CommandBuilder(
            ids: MonotonicCommandIDGenerator(prefix: "t"),
            clock: DeterministicClock()
        )
        let env = builder.pilotMode(.color)
        let data = try RelayCodec.encode(env)
        let str = String(data: data, encoding: .utf8)!
        XCTAssertTrue(str.contains("\"pilot.mode\""), "type 필드")
        XCTAssertTrue(str.contains("\"color\""), "mode 값")
    }

    // MARK: - 신규 RejectionReason

    func test_rejectionReason_useUdpHotpath() throws {
        let json = """
        {"v":1,"id":"r1","type":"command.rejected","sentAt":"1970-01-01T00:00:00.000Z",\
        "payload":{"reason":"useUdpHotpath","message":null}}
        """.data(using: .utf8)!
        let msg = try InboundDecoder.decode(json)
        guard case .commandRejected(let env) = msg else { return XCTFail() }
        XCTAssertEqual(env.payload.reason, .useUdpHotpath)
    }

    func test_rejectionReason_estopLatched() throws {
        let json = """
        {"v":1,"id":"r2","type":"command.rejected","sentAt":"1970-01-01T00:00:00.000Z",\
        "payload":{"reason":"estopLatched","message":null}}
        """.data(using: .utf8)!
        let msg = try InboundDecoder.decode(json)
        guard case .commandRejected(let env) = msg else { return XCTFail() }
        XCTAssertEqual(env.payload.reason, .estopLatched)
    }
}
