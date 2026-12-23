import Foundation

/// **A01 (Phase 0)** — 세션 sample 한 줄에 붙는 온보드 텔레메트리(로봇 측 시계·적용 상태).
///
/// # 왜 필요한가
///
/// `WalkSessionSample.t` 는 **Mac 시계** 기준 경과 시간이다. 로그를 시뮬레이터에 재생해
/// 실기와 비교하려면(real-to-sim) "로봇이 그 값을 낸 시각"과 "로봇이 실제로 모터에 넣은
/// 진폭"이 필요한데, 종전에는 TEL2 가 실어 오는 `ts_ms`·`seq_applied`·위상·래치 진폭이
/// HUD 표시에만 쓰이고 디스크에는 남지 않았다.
///
/// # 필드 출처
///
/// 전부 `OnboardTelemetry` 한 줄에서 그대로 옮긴다(가공 없음).
/// - v1(`TEL`, SSH/파일 폴백) 줄: `tsMs` 만 의미가 있고 나머지는 nil, `isTel2 == false`.
/// - v2(`TEL2`, UDP 30Hz) 줄: 전부 채워진다. 위상 미상(-1)은 nil.
///
/// 같은 로봇 샘플이 여러 tick 에 반복 기록될 수 있다(세션 tick 10Hz, TEL2 30Hz, v1 5Hz).
/// 분석기는 `tsMs` 로 중복을 걸러 낸다.
public struct WalkSessionOnboardSnapshot: Codable, Sendable, Equatable {
    /// 로봇 시계 타임스탬프(ms). Mac 수신 시각이 아니다.
    public let tsMs: Int64
    /// 로봇이 마지막으로 적용한 명령 seq (TEL2 전용).
    public let seqApplied: Int64?
    /// Walking 위상 0..3 (TEL2 전용, 미상 nil).
    public let phase: Int?
    /// 셰이핑(거버너→슬루→게이트) 후 실제 적용된 전진 진폭(mm).
    public let latStrideMm: Double?
    /// 실제 적용된 횡 진폭(mm).
    public let latSideMm: Double?
    /// 실제 적용된 회전 진폭(deg).
    public let latTurnDeg: Double?
    /// 실제 적용된 주기(ms).
    public let latPeriodMs: Double?
    /// 마지막 적용 명령의 소스("udp"/"file").
    public let activeSource: String?
    /// TEL2(v2) 줄에서 왔는가. false 면 래치 필드는 전부 nil.
    public let isTel2: Bool

    public init(tsMs: Int64,
                seqApplied: Int64? = nil,
                phase: Int? = nil,
                latStrideMm: Double? = nil,
                latSideMm: Double? = nil,
                latTurnDeg: Double? = nil,
                latPeriodMs: Double? = nil,
                activeSource: String? = nil,
                isTel2: Bool = false) {
        self.tsMs = tsMs
        self.seqApplied = seqApplied
        self.phase = phase
        self.latStrideMm = latStrideMm
        self.latSideMm = latSideMm
        self.latTurnDeg = latTurnDeg
        self.latPeriodMs = latPeriodMs
        self.activeSource = activeSource
        self.isTel2 = isTel2
    }

    /// 텔레메트리 한 줄을 그대로 옮긴다.
    public init(_ telemetry: OnboardTelemetry) {
        self.init(
            tsMs: telemetry.tsMs,
            seqApplied: telemetry.seqApplied,
            phase: telemetry.phase,
            latStrideMm: telemetry.latStrideMm,
            latSideMm: telemetry.latSideMm,
            latTurnDeg: telemetry.latTurnDeg,
            latPeriodMs: telemetry.latPeriodMs,
            activeSource: telemetry.activeSource,
            isTel2: telemetry.isTel2
        )
    }
}
