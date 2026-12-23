import Foundation

// MARK: - Fall Telemetry Schemas
//
// JSONL format mirroring CockpitPilotRecorder / WalkSessionLogger patterns.
// All fields are backward-compatible optional where applicable.
// Directory: <root>/FallEvents/<sessionId>/  (root = DarwinForgeDataRoot.defaultRoot())

/// **A01 (Phase 0)** — 낙상 기록의 출처. 실기 낙상과 시뮬(로봇 미연결) 낙상은 분석에서
/// 섞이면 안 된다 — 종전 manifest 에는 구분 필드가 없었다.
public enum FallDataProvenance: String, Codable, Sendable, Equatable {
    /// 로봇이 연결된 상태(직결 bus 또는 온보드)에서 기록.
    case real
    /// 로봇 미연결 — 시뮬 IMU.
    case sim
}

/// Manifest written as the first line in fall-<ISO>.jsonl.
/// Identifies the session, thresholds, and app context for post-analysis.
public struct FallTelemetryManifest: Codable, Sendable {
    /// **A01** — 낙상 파일 형식 버전.
    /// - 1: 버전 필드가 없던 종전 형식(디코딩 시 `schemaVersion == nil`).
    /// - 2: manifest `schemaVersion`/`provenance`/`robotLink`, sample `robotTsMs`/`macEpochMs` 추가.
    public static let currentSchemaVersion: Int = 2

    /// 파일 형식 버전. nil = 버전 필드 도입 전 파일(= 1 로 취급).
    public let schemaVersion: Int?
    /// 실기/시뮬 출처. nil = 이 필드 도입 전 파일(구분 불가).
    public let provenance: FallDataProvenance?
    /// 기록 시점 연결 경로(`TrialRobotLink.rawValue`: directBus / onboard / none). nil = legacy.
    public let robotLink: String?

    public let sessionId: String
    /// ISO 8601 wall-clock at the moment of fall detection.
    public let startedAtISO: String
    public let appVersion: String
    /// Robot model string (e.g. "darwin-op2"). nil = not yet identified.
    public let robotModel: String?
    /// Thresholds active when this event was recorded (mirrors AutoFallRecovery constants).
    public let thresholds: FallThresholds

    public struct FallThresholds: Codable, Sendable {
        public let fallenThresholdDeg: Double
        public let settleGyroDps: Double
    }

    public init(
        sessionId: String,
        startedAtISO: String,
        appVersion: String,
        robotModel: String? = nil,
        thresholds: FallThresholds,
        provenance: FallDataProvenance? = nil,
        robotLink: String? = nil,
        schemaVersion: Int? = FallTelemetryManifest.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.provenance = provenance
        self.robotLink = robotLink
        self.sessionId = sessionId
        self.startedAtISO = startedAtISO
        self.appVersion = appVersion
        self.robotModel = robotModel
        self.thresholds = thresholds
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, provenance, robotLink
        case sessionId, startedAtISO, appVersion, robotModel, thresholds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // A01 — 종전 파일에는 아래 세 필드가 없다. 값을 지어내지 않고 nil 로 둔다.
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion)
        // 모르는 값(미래 버전)은 nil — manifest 전체 디코딩을 실패시키지 않는다.
        let rawProvenance = try c.decodeIfPresent(String.self, forKey: .provenance)
        self.provenance = rawProvenance.flatMap(FallDataProvenance.init(rawValue:))
        self.robotLink = try c.decodeIfPresent(String.self, forKey: .robotLink)
        self.sessionId = try c.decode(String.self, forKey: .sessionId)
        self.startedAtISO = try c.decode(String.self, forKey: .startedAtISO)
        self.appVersion = try c.decode(String.self, forKey: .appVersion)
        self.robotModel = try c.decodeIfPresent(String.self, forKey: .robotModel)
        self.thresholds = try c.decode(FallThresholds.self, forKey: .thresholds)
    }
}

/// One high-density sensor sample captured at ~10 Hz during the fall window.
///
/// Rate: tied to the WalkLab tick cadence (10 Hz after v1.14.8 perf #2 change to 100ms).
/// Ring buffer holds ~150 samples = ~15 s pre-fall + recovery window.
public struct FallTelemetrySample: Codable, Sendable {
    /// Milliseconds since session start (matches WalkSessionSample.t field for alignment).
    public let tMs: Double
    /// IMU roll (degrees).
    public let imuRollDeg: Double
    /// IMU pitch (degrees).
    public let imuPitchDeg: Double
    /// Gyro X rate (dps).
    public let gyroXDps: Double
    /// Gyro Y rate (dps).
    public let gyroYDps: Double
    /// Gyro Z rate (dps).
    public let gyroZDps: Double
    /// Accel X (g).
    public let accelXG: Double
    /// Accel Y (g).
    public let accelYG: Double
    /// Accel Z (g).
    public let accelZG: Double
    /// Balance state rawValue string (normal/caution/warning/danger/emergency).
    public let balanceState: String
    /// Auto-recovery phase rawValue string at this tick.
    public let autoRecoveryPhase: String
    /// Per-joint load (Dynamixel raw UInt16 as Double). nil = telemetry not received this tick.
    public let perJointLoad: [String: Double]?
    /// Per-joint temperature (°C as Double). nil = telemetry not received this tick.
    public let perJointTemp: [String: Double]?
    /// Walking stride command (mm) at this tick. nil = no active walk command.
    public let cmdStrideMm: Double?
    /// Walking side command (mm).
    public let cmdSideMm: Double?
    /// Walking turn command (deg).
    public let cmdTurnDeg: Double?
    /// Head pan servo position (deg). nil = head not tracked.
    public let headPanDeg: Double?
    /// Head tilt servo position (deg).
    public let headTiltDeg: Double?
    /// **A01** — 로봇 시계 타임스탬프(ms, 온보드 텔레메트리 `ts_ms`). nil = 온보드
    /// 텔레메트리 없음(직결 bus 경로) 또는 legacy 파일.
    public let robotTsMs: Int64?
    /// **A01** — Mac 벽시계(epoch ms). `tMs` 는 세션 로거가 없으면 0 으로 고정되므로
    /// (온보드 경로가 그렇다) 샘플 간 시간 축을 복원할 독립 기준이 필요하다. nil = legacy 파일.
    public let macEpochMs: Int64?

    public init(
        tMs: Double,
        imuRollDeg: Double,
        imuPitchDeg: Double,
        gyroXDps: Double,
        gyroYDps: Double,
        gyroZDps: Double,
        accelXG: Double,
        accelYG: Double,
        accelZG: Double,
        balanceState: String,
        autoRecoveryPhase: String,
        perJointLoad: [String: Double]? = nil,
        perJointTemp: [String: Double]? = nil,
        cmdStrideMm: Double? = nil,
        cmdSideMm: Double? = nil,
        cmdTurnDeg: Double? = nil,
        headPanDeg: Double? = nil,
        headTiltDeg: Double? = nil,
        robotTsMs: Int64? = nil,
        macEpochMs: Int64? = nil
    ) {
        self.tMs = tMs
        self.imuRollDeg = imuRollDeg
        self.imuPitchDeg = imuPitchDeg
        self.gyroXDps = gyroXDps
        self.gyroYDps = gyroYDps
        self.gyroZDps = gyroZDps
        self.accelXG = accelXG
        self.accelYG = accelYG
        self.accelZG = accelZG
        self.balanceState = balanceState
        self.autoRecoveryPhase = autoRecoveryPhase
        self.perJointLoad = perJointLoad
        self.perJointTemp = perJointTemp
        self.cmdStrideMm = cmdStrideMm
        self.cmdSideMm = cmdSideMm
        self.cmdTurnDeg = cmdTurnDeg
        self.headPanDeg = headPanDeg
        self.headTiltDeg = headTiltDeg
        self.robotTsMs = robotTsMs
        self.macEpochMs = macEpochMs
    }
}

/// Outcome record written as the last line of fall-<ISO>.jsonl after recovery completes.
public struct FallTelemetryOutcome: Codable, Sendable {
    /// JSONL line type marker — "fall_outcome".
    public let type: String
    /// Fall direction ("forward" / "backward").
    public let direction: String
    /// ROBOTIS get-up page used (10=forward, 11=backward).
    public let getUpPage: UInt8
    /// Time from fall detection to gyro settling below threshold (ms).
    public let settleMs: Double
    /// Number of get-up motion attempts.
    public let attempts: Int
    /// True = recovery reached .done (robot upright).
    public let success: Bool
    /// Total time from fall detection to .done/.failed (ms).
    public let recoveryTotalMs: Double
    /// Peak leg-joint load (Dynamixel raw) observed during recovery. nil = no data.
    public let peakLegLoad: Double?

    public init(
        direction: String,
        getUpPage: UInt8,
        settleMs: Double,
        attempts: Int,
        success: Bool,
        recoveryTotalMs: Double,
        peakLegLoad: Double? = nil
    ) {
        self.type = "fall_outcome"
        self.direction = direction
        self.getUpPage = getUpPage
        self.settleMs = settleMs
        self.attempts = attempts
        self.success = success
        self.recoveryTotalMs = recoveryTotalMs
        self.peakLegLoad = peakLegLoad
    }
}
