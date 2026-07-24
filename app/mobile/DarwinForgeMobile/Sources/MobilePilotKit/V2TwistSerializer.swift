import Foundation

// MARK: - V2 Twist Serializer (SPEC-P3 §3)
//
// 비유: 피아노 악보를 MIDI 숫자 메시지로 변환하는 것처럼, 조이스틱 진폭(mm/deg) 값을
// 로봇이 이해하는 twist 속도 정수 라인으로 변환한다.
//
// Mac 원본: app/ui/DarwinForge/Sources/DarwinForgeUI/WalkLab/WalkingEngine.swift:183
// serializedLineV2(seq:tTxMs:) 와 동일 로직 — 골든벡터로 바이트 일치 고정.
//
// 형식: `V2 {seq} {t_tx_ms} {flags} {vx_mms} {vy_mms} {wz_mrad_s} {period_ms}
//         {foot_mm} {hip_cdeg} {blevel} {pan_cdeg} {tilt_cdeg}` (13 토큰, 전 정수)

/// 진폭 기반 보행 파라미터를 v2 twist SI 라인으로 직렬화.
/// 모든 필드는 정수 (부동소수 파싱 배제 — 로봇 sscanf 안전).
public struct V2TwistInput: Sendable, Equatable {
    /// 보행 활성 여부.
    public let enabled: Bool
    /// 전진 진폭 (mm/step). 로봇 정변환 X≈vx·T/2 의 역: vx = 2·X/T.
    public let xMm: Double
    /// 측방 진폭 (mm/step).
    public let yMm: Double
    /// 요 진폭 (deg/step). 변환: wz_mrad_s = 1000·2·(A·π/180)/T.
    public let aDeg: Double
    /// 보행 주기 (ms). 0 이면 정지 — 분모 0 안전 처리.
    public let periodMs: Double
    /// 발 높이 (mm).
    public let footHeightMm: Double
    /// 힙 피치 오프셋 (deg). 센티도 인코딩: ×100 반올림.
    public let hipPitchOffsetDeg: Double
    /// 자이로 보정 on/off.
    public let balanceEnable: Bool
    /// 보정 강도 레벨 (정수, 기본 2).
    public let correctorIntensityLevel: Int
    /// 헤드 팬 (deg). 센티도 인코딩.
    public let headPanDeg: Double
    /// 헤드 틸트 (deg). 센티도 인코딩.
    public let headTiltDeg: Double
    /// 온보드 볼 트래킹 on/off.
    public let ballTrackingEnabled: Bool

    public init(
        enabled: Bool,
        xMm: Double,
        yMm: Double,
        aDeg: Double,
        periodMs: Double,
        footHeightMm: Double,
        hipPitchOffsetDeg: Double = 13.0,
        balanceEnable: Bool = false,
        correctorIntensityLevel: Int = 2,
        headPanDeg: Double = 0,
        headTiltDeg: Double = 0,
        ballTrackingEnabled: Bool = false
    ) {
        self.enabled = enabled
        self.xMm = xMm
        self.yMm = yMm
        self.aDeg = aDeg
        self.periodMs = periodMs
        self.footHeightMm = footHeightMm
        self.hipPitchOffsetDeg = hipPitchOffsetDeg
        self.balanceEnable = balanceEnable
        self.correctorIntensityLevel = correctorIntensityLevel
        self.headPanDeg = headPanDeg
        self.headTiltDeg = headTiltDeg
        self.ballTrackingEnabled = ballTrackingEnabled
    }

    /// 정지 명령 — enabled=0, 나머지 0, hipPitchOffsetDeg=13, balance default, head 0,0.
    public static let stop = V2TwistInput(
        enabled: false, xMm: 0, yMm: 0, aDeg: 0,
        periodMs: 0, footHeightMm: 0,
        hipPitchOffsetDeg: 13.0,
        balanceEnable: false, correctorIntensityLevel: 2,
        headPanDeg: 0, headTiltDeg: 0,
        ballTrackingEnabled: false
    )
}

// MARK: - V2 Flag bits (WalkLabTransport.h FLAG_* 와 동일 정의)

public enum V2Flag {
    public static let enabled: Int       = 0x01
    public static let balanceEnable: Int = 0x02
    public static let ballTrack: Int     = 0x04
}

// MARK: - Serializer

public enum V2TwistSerializer {
    /// v2 트위스트 라인 직렬화.
    /// - Parameters:
    ///   - input: 보행 파라미터.
    ///   - seq: 봉투 seq (홀수 규율은 호출자 책임).
    ///   - tTxMs: 송신 타임스탬프 (ms, 주입 클록 기반).
    /// - Returns: `V2 {seq} {tTxMs} {flags} {vx} {vy} {wz} {period} {foot} {hip} {blevel} {pan} {tilt}`
    public static func serialize(_ input: V2TwistInput, seq: UInt64, tTxMs: Int64) -> String {
        var flags = 0
        if input.enabled          { flags |= V2Flag.enabled }
        if input.balanceEnable    { flags |= V2Flag.balanceEnable }
        if input.ballTrackingEnabled { flags |= V2Flag.ballTrack }

        // 진폭 → twist 역변환. period 0(정지) → 분모 0 → 속도 0 (inf/NaN 방지).
        let T = input.periodMs / 1000.0                                        // s
        let vxMms: Int = T > 0 ? Int((2.0 * input.xMm / T).rounded()) : 0
        let vyMms: Int = T > 0 ? Int((2.0 * input.yMm / T).rounded()) : 0
        // A_deg = wz_rad·T/2·(180/π) → wz_mrad_s = 1000·2·(A·π/180)/T
        let wzMradS: Int = T > 0
            ? Int((2.0 * (input.aDeg * Double.pi / 180.0) / T * 1000.0).rounded()) : 0

        let hipCdeg  = Int((input.hipPitchOffsetDeg * 100.0).rounded())
        let panCdeg  = Int((input.headPanDeg  * 100.0).rounded())
        let tiltCdeg = Int((input.headTiltDeg * 100.0).rounded())

        return "V2 \(seq) \(tTxMs) \(flags) \(vxMms) \(vyMms) \(wzMradS) " +
               "\(Int(input.periodMs.rounded())) \(Int(input.footHeightMm.rounded())) " +
               "\(hipCdeg) \(input.correctorIntensityLevel) \(panCdeg) \(tiltCdeg)"
    }
}
