import XCTest
@testable import DarwinForgeMobileApp
@testable import MobilePilotKit

// MARK: - DirectPilotViewModel 연결 수정 테스트 (SPEC-P3 §1 수정)
//
// 검증 항목:
//   ① 화면 진입(onAppear) 시 connect 가 정확한 endpoint(host/port)로 호출됨
//   ② connect 실패 시 재시도 스케줄 (ReconnectPolicy 백오프)
//   ③ 호스트 오버라이드가 endpoint 에 반영됨

@MainActor
final class DirectPilotViewModelTests: XCTestCase {

    // MARK: - ① 진입 시 connect 호출 검증

    func test_onAppear_callsConnect_withCorrectEndpoint() async throws {
        let mock = MockRelayClient()
        let endpoint = RelayEndpoint(host: "robot.local", port: 17370, pairingCode: "")
        let vm = DirectPilotViewModel(
            client: mock,
            endpoint: endpoint,
            senderFactory: RecordingUDPSenderFactory()
        )

        vm.onAppear()

        // connect 는 Task 안에서 비동기로 실행 — 짧은 대기 후 확인.
        try await Task.sleep(nanoseconds: 150_000_000)   // 150ms

        let req = mock.lastConnectRequest
        XCTAssertNotNil(req, "onAppear 후 connect 가 호출되어야 함")
        XCTAssertEqual(req?.endpoint.host, "robot.local",
                       "connect 요청의 host 가 robotHost 와 일치해야 함")
        XCTAssertEqual(req?.endpoint.port, 17370,
                       "connect 요청의 port 가 일치해야 함")
        XCTAssertEqual(req?.endpoint.pairingCode, "",
                       "직결 경로는 pairingCode 가 빈 문자열")
    }

    // MARK: - ② connect 실패 → 재시도 스케줄

    func test_connectFailure_schedulesRetry() async throws {
        let mock = MockRelayClient()
        // 첫 번째 connect 는 강제 실패 → .disconnected 방출 → 재연결 예약.
        mock.setConnectWillThrow(times: 1)

        let endpoint = RelayEndpoint(host: "robot.local", port: 17370, pairingCode: "")
        // baseDelayMs: 10ms — 테스트에서 빠르게 재시도.
        let fastPolicy = ReconnectPolicy(baseDelayMs: 10, maxDelayMs: 10, multiplier: 1.0)
        let vm = DirectPilotViewModel(
            client: mock,
            endpoint: endpoint,
            senderFactory: RecordingUDPSenderFactory(),
            reconnectPolicy: fastPolicy
        )

        vm.onAppear()

        // 초기 connect(실패) + 10ms 대기 + 재시도 = 약 100ms 이면 충분.
        try await Task.sleep(nanoseconds: 500_000_000)   // 500ms

        XCTAssertGreaterThanOrEqual(
            mock.connectCallCount, 2,
            "connect 실패 후 적어도 한 번 재시도가 있어야 함 (총 ≥2회)")
    }

    // MARK: - ③ 호스트 오버라이드 → endpoint 반영

    func test_hostOverride_isReflectedInConnectEndpoint() async throws {
        let mock = MockRelayClient()
        let customHost = "192.168.100.50"
        let endpoint = RelayEndpoint(host: customHost, port: 17370, pairingCode: "")
        let vm = DirectPilotViewModel(
            client: mock,
            endpoint: endpoint,
            senderFactory: RecordingUDPSenderFactory()
        )

        vm.onAppear()

        try await Task.sleep(nanoseconds: 150_000_000)   // 150ms

        XCTAssertEqual(mock.lastConnectRequest?.endpoint.host, customHost,
                       "오버라이드된 호스트(\(customHost))가 connect endpoint 에 반영되어야 함")
    }
}

// NullUDPSenderFactory 대신 기존 RecordingUDPSenderFactory 사용 (동일 역할, 실 NW 없음).
