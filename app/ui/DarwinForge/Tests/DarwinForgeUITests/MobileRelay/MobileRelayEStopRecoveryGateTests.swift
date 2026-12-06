import XCTest
@testable import DarwinForgeUI

/// E-stop 래치 해제 게이트.
///
/// 불변식:
/// - `pilot.arm` 은 래치가 걸린 동안 절대 성공하지 않는다 (`estopLatched`).
/// - `pilot.recover` 는 **릴레이가 건** E-stop 만 풀 수 있다. Mac 조작자가 누른
///   E-stop 은 `estopLocalRecoveryRequired` 로 거부 — 네트워크 너머에서 풀고 다시
///   토크를 넣을 수 없다.
final class MobileRelayEStopRecoveryGateTests: XCTestCase {

    // MARK: - 서버 + in-memory port

    func testArmIsRejectedWhileLocalEStopIsLatched() async throws {
        let (server, port, channel) = await makePairedServer(code: "111111")
        port.simulateLocalEStop()

        await server.handleClientFrame(armFrame(id: "cmd_arm"), from: channel)
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertNil(frame(channel, id: "cmd_arm", type: "command.ack"),
                     "래치 중 ARM 이 성공하면 안 됨")
        XCTAssertEqual(rejectionReason(channel, id: "cmd_arm"), "estopLatched")
        let snapshot = await port.snapshot()
        XCTAssertEqual(snapshot.robot, .estopped, "E-stop 이 풀리면 안 됨")
        XCTAssertFalse(snapshot.armed)
    }

    func testRecoverIsRejectedForLocalEStop() async throws {
        let (server, port, channel) = await makePairedServer(code: "222222")
        port.simulateLocalEStop()

        await server.handleClientFrame(recoverFrame(id: "cmd_rec"), from: channel)
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertNil(frame(channel, id: "cmd_rec", type: "command.ack"))
        XCTAssertEqual(rejectionReason(channel, id: "cmd_rec"), "estopLocalRecoveryRequired")
        let snapshot = await port.snapshot()
        XCTAssertEqual(snapshot.robot, .estopped, "Mac 에서 건 E-stop 은 원격으로 풀리면 안 됨")
    }

    func testRelayInitiatedEStopCanBeRecoveredByRelay() async throws {
        let (server, port, channel) = await makePairedServer(code: "333333")

        await server.handleClientFrame(estopFrame(id: "cmd_e"), from: channel)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNotNil(frame(channel, id: "cmd_e", type: "command.ack"))

        // 래치 중 ARM 은 여전히 거부 — 복구는 pilot.recover 로만.
        await server.handleClientFrame(armFrame(id: "cmd_arm"), from: channel)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(rejectionReason(channel, id: "cmd_arm"), "estopLatched")

        await server.handleClientFrame(recoverFrame(id: "cmd_rec"), from: channel)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNotNil(frame(channel, id: "cmd_rec", type: "command.ack"),
                        "폰이 건 E-stop 은 폰이 복구할 수 있어야 함")
        let snapshot = await port.snapshot()
        XCTAssertEqual(snapshot.robot, .connected)
    }

    func testRelayEStopOnTopOfLocalLatchDoesNotGainOwnership() async throws {
        let (server, port, channel) = await makePairedServer(code: "444444")
        port.simulateLocalEStop()

        // 이미 걸린 래치에 pilot.estop 을 덧보내도 소유권은 넘어오지 않는다.
        await server.handleClientFrame(estopFrame(id: "cmd_e"), from: channel)
        try await Task.sleep(nanoseconds: 100_000_000)
        await server.handleClientFrame(recoverFrame(id: "cmd_rec"), from: channel)
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(rejectionReason(channel, id: "cmd_rec"), "estopLocalRecoveryRequired")
    }

    func testRecoverWithoutLatchIsRejected() async throws {
        let (server, _, channel) = await makePairedServer(code: "555555")
        await server.handleClientFrame(recoverFrame(id: "cmd_rec"), from: channel)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(rejectionReason(channel, id: "cmd_rec"), "estopNotActive")
    }

    func testRejectionMessagesAreHumanReadable() {
        XCTAssertTrue(MobileRelayServer.rejectionMessage(for: "estopLocalRecoveryRequired")
            .contains("Mac"))
        XCTAssertNotEqual(MobileRelayServer.rejectionMessage(for: "estopLatched"), "estopLatched")
        XCTAssertEqual(MobileRelayServer.rejectionMessage(for: "armFailed"), "armFailed")
    }

    // MARK: - Helpers

    private func makePairedServer(code: String) async
        -> (MobileRelayServer, InMemorySafetyPort, EStopGateChannel) {
        let port = InMemorySafetyPort()
        let server = MobileRelayServer(pairing: MobileRelayPairing(initialCode: code),
                                       port: port,
                                       batteryVoltage: { 11.7 })
        let channel = EStopGateChannel()
        await server.handleClientConnected(
            channel,
            handshake: buildFrame(type: "session.hello", id: "cmd_hello",
                                  payload: ["app": "ios", "appVersion": "0.1.0",
                                            "protocolVersion": 1, "deviceName": "Test",
                                            "deviceId": "phone-A", "pairingCode": code]))
        try? await Task.sleep(nanoseconds: 50_000_000)
        return (server, port, channel)
    }

    private func armFrame(id: String) -> Data {
        buildFrame(type: "pilot.arm", id: id,
                   payload: ["cradleConfirmed": true, "operator": "Tester"])
    }

    private func recoverFrame(id: String) -> Data {
        buildFrame(type: "pilot.recover", id: id,
                   payload: ["cradleConfirmed": true, "operator": "Tester"])
    }

    private func estopFrame(id: String) -> Data {
        buildFrame(type: "pilot.estop", id: id, payload: ["reason": "user"])
    }

    private func buildFrame(type: String, id: String, payload: [String: Any]) -> Data {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let envelope: [String: Any] = [
            "v": 1, "id": id, "type": type, "sentAt": f.string(from: Date()), "payload": payload
        ]
        return try! JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
    }

    /// 서버가 보낸 프레임 중 `type` 이고 해당 명령을 가리키는 것.
    private func frame(_ channel: EStopGateChannel, id: String, type: String) -> [String: Any]? {
        channel.frames
            .compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .first { obj in
                guard (obj["type"] as? String) == type else { return false }
                if (obj["id"] as? String) == id { return true }
                let payload = obj["payload"] as? [String: Any]
                return (payload?["commandId"] as? String) == id
                    || (obj["replyTo"] as? String) == id
            }
    }

    private func rejectionReason(_ channel: EStopGateChannel, id: String) -> String? {
        let payload = frame(channel, id: id, type: "command.rejected")?["payload"] as? [String: Any]
        return payload?["reason"] as? String
    }
}

final class EStopGateChannel: RelayClientChannel, @unchecked Sendable {
    let clientId: String = UUID().uuidString
    private let lock = NSLock()
    private var _frames: [Data] = []
    var frames: [Data] { lock.lock(); defer { lock.unlock() }; return _frames }
    func deliver(_ frame: Data) async throws {
        lock.lock(); _frames.append(frame); lock.unlock()
    }
    func disconnect(reason: String) async { _ = reason }
}
