import XCTest
@testable import MobilePilotKit

// MARK: - SPEC-P3 §6 그룹 2+3: DFCMD/E-STOP 봉투 + seq 규율

final class UDPHotpathTests: XCTestCase {

    // MARK: - 그룹 2: DFCMD 봉투·E-STOP 페이로드 골든

    func test_dfcmd_payload_format() {
        let input = V2TwistInput(enabled: true, xMm: 28, yMm: 0, aDeg: 0,
                                 periodMs: 600, footHeightMm: 40)
        let line = V2TwistSerializer.serialize(input, seq: 1, tTxMs: 1000)
        let data = DFCMDBuilder.build(token: "ABCDEF1234567890", seq: 1, line: line)
        let str = String(data: data, encoding: .utf8)!

        XCTAssertTrue(str.hasPrefix("DFCMD "), "DFCMD 접두어")
        XCTAssertTrue(str.contains("ABCDEF1234567890"), "토큰 포함")
        XCTAssertTrue(str.contains(" 1 "), "seq 포함")
        XCTAssertTrue(str.contains("V2 "), "v2 라인 포함")
    }

    func test_estop_payload_format() {
        let data = EStopUDPBuilder.build(token: "ABCDEF1234567890", unixMillis: 1_700_000_000_000)
        let str = String(data: data, encoding: .utf8)!
        XCTAssertEqual(str, "DF-ESTOP v1 ABCDEF1234567890 1700000000000")
    }

    func test_estop_injected_clock() {
        let fixedMs: Int64 = 9_999_000
        let data = EStopUDPBuilder.build(token: "TOKEN0000000001", unixMillis: fixedMs)
        let str = String(data: data, encoding: .utf8)!
        XCTAssertTrue(str.contains("9999000"), "주입 클록 ms 포함")
    }

    // MARK: - 그룹 2: E-STOP 3연발 타이밍 (주입 스케줄러)

    func test_estop_triple_burst_delays() async {
        let estopSender = RecordingUDPSender()
        let scheduler = RecordingScheduler()
        let ctrl = UDPHotpathController(
            cmdSender: RecordingUDPSender(),
            estopSender: estopSender,
            scheduler: scheduler
        )
        ctrl.configure(token: "TOK1234567890ABC", cmdPort: 17374, estopPort: 17372)

        ctrl.sendEstop(unixMillis: 1000)

        // 즉시 1발
        try? await Task.sleep(nanoseconds: 10_000_000)  // give Task a tick
        XCTAssertEqual(estopSender.sent.count, 1, "즉시 1발")

        // scheduler 에 50/100ms 가 등록됐는지
        XCTAssertEqual(scheduler.scheduledDelays.sorted(), [50, 100], "3연발 지연 등록")

        // flush 로 나머지 2발 즉시 실행
        scheduler.flush()
        try? await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertEqual(estopSender.sent.count, 3, "3연발 완료")

        // 전부 동일 페이로드
        let payloads = Set(estopSender.sentStrings)
        XCTAssertEqual(payloads.count, 1, "3연발 동일 페이로드")
    }

    // MARK: - 그룹 3: seq 홀수 규율

    func test_seq_odd_only() async {
        let sender = RecordingUDPSender()
        let ctrl = UDPHotpathController(
            cmdSender: sender,
            estopSender: RecordingUDPSender()
        )
        ctrl.configure(token: "TOKSEQ000000001A", cmdPort: 17374, estopPort: 17372)
        ctrl.arm()

        let input = V2TwistInput(enabled: true, xMm: 10, yMm: 0, aDeg: 0,
                                 periodMs: 600, footHeightMm: 40)
        for _ in 0..<5 {
            await ctrl.sendOnce(input: input, tTxMs: 0)
        }

        // 전송된 패킷에서 seq 추출
        let seqs = sender.sentStrings.compactMap { str -> UInt64? in
            let parts = str.split(separator: " ")
            // "DFCMD {token} {seq} ..."
            guard parts.count >= 3 else { return nil }
            return UInt64(parts[2])
        }
        XCTAssertEqual(seqs.count, 5, "5회 전송")
        for seq in seqs {
            XCTAssertTrue(seq % 2 == 1, "홀수 seq 규율: \(seq)")
        }
        // 단조 증가
        XCTAssertEqual(seqs, seqs.sorted(), "단조 증가")
    }

    // MARK: - 그룹 3: 추종 모드 에서 UDP 송신 정지

    func test_vision_active_stops_udp() async {
        let sender = RecordingUDPSender()
        let ctrl = UDPHotpathController(
            cmdSender: sender,
            estopSender: RecordingUDPSender()
        )
        ctrl.configure(token: "TOKVISION00000001", cmdPort: 17374, estopPort: 17372)
        ctrl.arm()
        ctrl.setVisionActive(true)   // writer == .vision

        let input = V2TwistInput(enabled: true, xMm: 10, yMm: 0, aDeg: 0,
                                 periodMs: 600, footHeightMm: 40)
        await ctrl.sendOnce(input: input, tTxMs: 0)
        await ctrl.sendOnce(input: input, tTxMs: 0)

        XCTAssertEqual(sender.sent.count, 0, "추종 중 DFCMD 송신 정지")
    }

    // MARK: - 그룹 3: 조이스틱 터치 → manual 재개

    func test_joystick_touch_resumes_after_vision() async {
        let sender = RecordingUDPSender()
        let ctrl = UDPHotpathController(
            cmdSender: sender,
            estopSender: RecordingUDPSender()
        )
        ctrl.configure(token: "TOKRESUME0000001", cmdPort: 17374, estopPort: 17372)
        ctrl.arm()
        ctrl.setVisionActive(true)   // 추종 중

        let input = V2TwistInput(enabled: true, xMm: 10, yMm: 0, aDeg: 0,
                                 periodMs: 600, footHeightMm: 40)
        await ctrl.sendOnce(input: input, tTxMs: 0)
        XCTAssertEqual(sender.sent.count, 0, "추종 중 정지")

        // 조이스틱 터치 → mode.changed 수신 후 manual 복귀
        ctrl.setVisionActive(false)
        await ctrl.sendOnce(input: input, tTxMs: 0)
        XCTAssertEqual(sender.sent.count, 1, "수동 복귀 후 재개")
    }

    // MARK: - 그룹 3: ARM 해제 시 송신 정지

    func test_disarmed_stops_udp() async {
        let sender = RecordingUDPSender()
        let ctrl = UDPHotpathController(
            cmdSender: sender,
            estopSender: RecordingUDPSender()
        )
        ctrl.configure(token: "TOKDISARM0000001", cmdPort: 17374, estopPort: 17372)
        // arm 하지 않음

        let input = V2TwistInput(enabled: true, xMm: 10, yMm: 0, aDeg: 0,
                                 periodMs: 600, footHeightMm: 40)
        await ctrl.sendOnce(input: input, tTxMs: 0)
        XCTAssertEqual(sender.sent.count, 0, "비무장 시 DFCMD 없음")
    }

    // MARK: - Fix 1: UDPSenderFactory 교체 (walklab.channel 수신 시 실배선)

    func test_replaceSenders_uses_factory() async {
        let factory = RecordingUDPSenderFactory()
        let ctrl = UDPHotpathController(
            cmdSender: RecordingUDPSender(),
            estopSender: RecordingUDPSender()
        )
        ctrl.configure(token: "TOKFACTORY000001", cmdPort: 17374, estopPort: 17372)
        ctrl.replaceSenders(using: factory, host: "darwin-m2.local", cmdPort: 17374, estopPort: 17372)

        // factory.make 가 cmd 와 estop 각 1회씩 호출됐는지 확인
        XCTAssertEqual(factory.made.count, 2, "factory.make 2회 (cmd+estop)")

        // 교체된 송신기로 실제 전달되는지 확인
        ctrl.arm()
        let input = V2TwistInput(enabled: true, xMm: 10, yMm: 0, aDeg: 0,
                                 periodMs: 600, footHeightMm: 40)
        await ctrl.sendOnce(input: input, tTxMs: 0)
        XCTAssertEqual(factory.made[0].sent.count, 1, "교체된 cmdSender 로 전달")
    }

    // MARK: - 그룹 2: E-STOP 은 ARM 무관 상시 발사

    func test_estop_works_regardless_of_arm() async {
        let estopSender = RecordingUDPSender()
        let scheduler = RecordingScheduler()
        let ctrl = UDPHotpathController(
            cmdSender: RecordingUDPSender(),
            estopSender: estopSender,
            scheduler: scheduler
        )
        ctrl.configure(token: "TOKESTOPUNARM001", cmdPort: 17374, estopPort: 17372)
        // arm 안 함, vision 무관

        ctrl.sendEstop(unixMillis: 42_000)
        try? await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertEqual(estopSender.sent.count, 1, "E-STOP 비무장 시도 발사")
    }
}
