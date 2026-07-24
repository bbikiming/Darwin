import XCTest
@testable import MobilePilotKit

// MARK: - SPEC-P3 §6 그룹 1: v2 직렬화 골든벡터
//
// Mac 원본 WalkLabO2TwistSerializerTests.swift 의 벡터와 바이트 동일 검증.
// 입력 파라미터 및 기대값은 Mac 테스트에서 직접 발췌 — 폰 포팅 일치 고정.

final class V2TwistSerializerTests: XCTestCase {

    // MARK: - 헬퍼

    private func tokens(_ input: V2TwistInput, seq: UInt64 = 1, tTxMs: Int64 = 0) -> [Substring] {
        V2TwistSerializer.serialize(input, seq: seq, tTxMs: tTxMs).split(separator: " ")
    }

    // MARK: - 형식 검증

    /// V2 라인 = "V2" + 12 필드 (총 13 토큰). Mac 테스트 testV2LineTokenCount.
    func test_tokenCount_is_13() {
        let input = V2TwistInput(enabled: true, xMm: 28, yMm: 0, aDeg: 0,
                                 periodMs: 600, footHeightMm: 40, hipPitchOffsetDeg: 13)
        let t = tokens(input, seq: 7, tTxMs: 1000)
        XCTAssertEqual(t.count, 13, "V2 + 12 필드: \(t)")
        XCTAssertEqual(String(t[0]), "V2")
        XCTAssertEqual(String(t[1]), "7", "seq")
        XCTAssertEqual(String(t[2]), "1000", "t_tx_ms")
    }

    /// 전 필드 정수 ('.' 미포함). Mac 테스트 testV2AllIntegerFields.
    func test_allFieldsAreIntegers() {
        let input = V2TwistInput(enabled: true, xMm: 28, yMm: -5, aDeg: 5,
                                 periodMs: 600, footHeightMm: 40, hipPitchOffsetDeg: 13)
        let line = V2TwistSerializer.serialize(input, seq: 1, tTxMs: 0)
        XCTAssertFalse(line.contains("."), "V2 는 정수 전용: \(line)")
    }

    // MARK: - 골든벡터 1: 전진 속도 변환

    /// 골든벡터 1 — vx = 2·X/T = 2·28/0.6 = 93.33 → 93 mm/s.
    /// Mac 테스트 testV2ForwardVelocity.
    func test_golden1_forwardVelocity() {
        let input = V2TwistInput(enabled: true, xMm: 28, yMm: 0, aDeg: 0,
                                 periodMs: 600, footHeightMm: 40, hipPitchOffsetDeg: 13)
        let t = tokens(input)
        XCTAssertEqual(String(t[4]), "93",  "vx_mms = round(2·28/0.6)")
        XCTAssertEqual(String(t[5]), "0",   "vy_mms")
        XCTAssertEqual(String(t[6]), "0",   "wz_mrad_s")
    }

    /// 골든벡터 1 왕복 정합: vx → X≈vx·T/2 오차 ≤1mm.
    /// Mac 테스트 testV2RoundTripForward.
    func test_golden1_roundTrip() {
        let xMm = 28.0, periodMs = 600.0
        let input = V2TwistInput(enabled: true, xMm: xMm, yMm: 0, aDeg: 0,
                                 periodMs: periodMs, footHeightMm: 40)
        let t = tokens(input)
        let vx = Double(t[4])!
        let T = periodMs / 1000.0
        let xBack = vx * T / 2.0
        XCTAssertEqual(xBack, xMm, accuracy: 1.0, "왕복 X 오차 ≤1mm")
    }

    // MARK: - 골든벡터 2: 요 변환

    /// 골든벡터 2 — A=5°, T=0.6 → wz ≈ 291 mrad/s, 왕복 ≤0.5°.
    /// Mac 테스트 testV2YawRoundTrip.
    func test_golden2_yawRoundTrip() {
        let aDeg = 5.0, periodMs = 600.0
        let input = V2TwistInput(enabled: true, xMm: 0, yMm: 0, aDeg: aDeg,
                                 periodMs: periodMs, footHeightMm: 40)
        let t = tokens(input)
        let wz = Double(t[6])!
        XCTAssertEqual(wz, 291, accuracy: 1.0, "wz_mrad_s ≈ 291")
        let T = periodMs / 1000.0
        let aBack = (wz / 1000.0) * T / 2.0 * (180.0 / Double.pi)
        XCTAssertEqual(aBack, aDeg, accuracy: 0.5, "왕복 A 오차 ≤0.5°")
    }

    // MARK: - 골든벡터 3: flags 합성

    /// 골든벡터 3a — enabled only → flags = 1.
    /// Mac 테스트 testV2FlagsEnabledOnly.
    func test_golden3a_flagsEnabledOnly() {
        let input = V2TwistInput(enabled: true, xMm: 10, yMm: 0, aDeg: 0,
                                 periodMs: 600, footHeightMm: 40,
                                 balanceEnable: false, ballTrackingEnabled: false)
        let t = tokens(input)
        XCTAssertEqual(String(t[3]), "1", "flags = ENABLED(1)")
    }

    /// 골든벡터 3b — enabled|balance → flags = 3.
    /// Mac 테스트 testV2FlagsBalanceEnable.
    func test_golden3b_flagsBalance() {
        let input = V2TwistInput(enabled: true, xMm: 10, yMm: 0, aDeg: 0,
                                 periodMs: 600, footHeightMm: 40,
                                 balanceEnable: true, ballTrackingEnabled: false)
        let t = tokens(input)
        XCTAssertEqual(String(t[3]), "3", "flags = ENABLED|BALANCE = 3")
    }

    /// 골든벡터 3c — ballTrack 비트 포함.
    /// Mac 테스트 testV2FlagsBallTrack.
    func test_golden3c_flagsBallTrack() {
        let input = V2TwistInput(enabled: true, xMm: 0, yMm: 0, aDeg: 0,
                                 periodMs: 600, footHeightMm: 40,
                                 ballTrackingEnabled: true)
        let t = tokens(input)
        let flags = Int(t[3])!
        XCTAssertEqual(flags & V2Flag.ballTrack, V2Flag.ballTrack, "BALLTRACK 비트")
    }

    // MARK: - 골든벡터 4: 정지 (period 0 분모 안전)

    /// 골든벡터 4 — period=0 → 분모 0 안전 처리, flags=0, 속도 0, inf/nan 없음.
    /// Mac 테스트 testV2StopZeroVelocities.
    func test_golden4_stopZeroVelocities() {
        let line = V2TwistSerializer.serialize(.stop, seq: 9, tTxMs: 0)
        let t = line.split(separator: " ")
        XCTAssertEqual(String(t[3]), "0",  "정지 flags = 0")
        XCTAssertEqual(String(t[4]), "0",  "정지 vx 0")
        XCTAssertEqual(String(t[5]), "0",  "정지 vy 0")
        XCTAssertEqual(String(t[6]), "0",  "정지 wz 0")
        XCTAssertFalse(line.contains("inf"), "inf 없음")
        XCTAssertFalse(line.contains("nan"), "NaN 없음")
    }

    // MARK: - 골든벡터 5: centidegree 인코딩

    /// 골든벡터 5 — hip 13.0°→1300, pan 20.0→2000, tilt -10.0→-1000.
    /// Mac 테스트 testV2CentidegreeEncoding.
    func test_golden5_centidegreeEncoding() {
        let input = V2TwistInput(enabled: true, xMm: 0, yMm: 0, aDeg: 0,
                                 periodMs: 600, footHeightMm: 40,
                                 hipPitchOffsetDeg: 13.0,
                                 headPanDeg: 20.0, headTiltDeg: -10.0)
        // 토큰: 0=V2 1=seq 2=t_tx 3=flags 4=vx 5=vy 6=wz 7=period 8=foot
        //       9=hip_cdeg 10=blevel 11=pan_cdeg 12=tilt_cdeg
        let t = tokens(input)
        XCTAssertEqual(String(t[7]),  "600",   "period_ms")
        XCTAssertEqual(String(t[8]),  "40",    "foot_mm")
        XCTAssertEqual(String(t[9]),  "1300",  "hip_cdeg = 13.0·100")
        XCTAssertEqual(String(t[10]), "2",     "blevel default")
        XCTAssertEqual(String(t[11]), "2000",  "pan_cdeg = 20.0·100")
        XCTAssertEqual(String(t[12]), "-1000", "tilt_cdeg = -10.0·100")
    }

    // MARK: - 골든벡터 6: shell 안전 (추가 케이스)

    /// 골든벡터 6 — 메타문자 없음 (음수 진폭 포함).
    /// Mac 테스트 testV2NoShellMetacharacters.
    func test_golden6_noShellMetacharacters() {
        let input = V2TwistInput(enabled: true, xMm: 28, yMm: -5, aDeg: -25,
                                 periodMs: 700, footHeightMm: 40)
        let line = V2TwistSerializer.serialize(input, seq: 1, tTxMs: 0)
        for c in line {
            XCTAssertFalse("`$;&|\"'\\<>(){}".contains(c),
                           "shell metachar \(c): \(line)")
        }
    }
}
