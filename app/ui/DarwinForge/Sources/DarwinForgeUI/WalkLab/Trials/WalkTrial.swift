import Foundation

/// **v1.15.0 (2026-05-21) — Phase 1 데이터 모델**.
///
/// `WalkTrial` 은 "한 번의 보행 시도" 의 **atomic 단위** 입니다. 사용자 목표 ("워크랩에서
/// 다양한 테스트 → 좋은 모션 자동 추출 → 원격 조종에 적용") 의 토대 — 학습/추천/blending
/// 모두 "어떤 config 가 좋은 결과를 냈는가" 라는 정량 질의에 답해야 하고, 이를 위해
/// config + outcome + label 이 한 묶음으로 영구 저장되어야 합니다.
///
/// # 기존 시스템과의 관계
///
/// - `WalkSessionLogger` 가 매 50ms tick 마다 `WalkSessionSample` 을 jsonl 에 append.
/// - `WalkSessionAnalyzer` 가 종료 후 `WalkSessionSummary` (mean/peak/oscillation/effectiveness) 계산.
/// - **신규 WalkTrial 은 이 둘을 high-level abstraction 으로 통합** — Summary 의 metric +
///   사용자 라벨 + 검색 가능 metadata. timeseries 는 jsonl path 만 ref 로 보관 (re-encoding X).
///
/// # 비유
///
/// 과학 실험의 "한 번의 실험 run" 과 같습니다 — 조건 (config), 측정 (outcome), 평가 (label)
/// 가 한 묶음. 한 trial 만으로는 의미 없지만, 100 trials 가 모이면 "어떤 조건이 어떤 결과를
/// 일관 산출하는가" 의 패턴 분석 가능.
///
/// # Codable + Sendable + Identifiable
///
/// - `Codable`: JSON 파일 저장.
/// - `Sendable`: cross-actor 안전 (background queue 에서 analyzer 가 계산해서 main 으로 전달).
/// - `Identifiable`: SwiftUI ForEach 에서 row 식별.
public struct WalkTrial: Codable, Sendable, Identifiable, Equatable, Hashable {
    /// Hashable 은 `id` 만으로 충분 — SwiftUI List/ForEach 의 selection 식별 용.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    public static func == (lhs: WalkTrial, rhs: WalkTrial) -> Bool {
        // Equatable + Hashable invariant — 같은 id = 같은 trial.
        lhs.id == rhs.id
    }

    /// **A01 (Phase 0)** — trial 파일 형식 버전.
    /// - 1: 버전 필드가 없던 종전 형식(디코딩 시 `schemaVersion == nil`).
    /// - 2: `schemaVersion` + `config.robotLink` 추가.
    public static let currentSchemaVersion: Int = 2

    /// 파일 형식 버전. nil = 버전 필드 도입 전 파일(= 1 로 취급).
    public let schemaVersion: Int?

    /// trial 고유 ID. WalkSessionLogger 의 sessionId 와 동일 (1:1 매핑).
    public let id: String
    /// trial 시작 시각 (ISO 8601).
    public let startedAtIso: String
    /// trial 종료 시각 (ISO 8601). nil = 진행 중 또는 비정상 종료.
    public let endedAtIso: String?
    /// trial 지속 시간 (초).
    public let durationSec: Double
    /// 종료 사유.
    public let endReason: EndReason

    /// trial 의 입력 조건 — preset + balance config + sliders.
    public let config: TrialConfig
    /// trial 의 결과 — Analyzer 가 계산한 metrics.
    public let outcome: TrialOutcome
    /// 사용자 평가. nil = 사용자가 라벨링 안 함 (자동 metric 만으로 분석 가능).
    public let label: UserLabel?
    /// 시계열 데이터 참조. nil = timeseries 파일 없음 (sim mode 또는 logger 비활성).
    public let timeseries: TimeseriesRef?

    /// **V285 (2026-05-24)** — start 시점 사이드바 메모 (사용자 명시 요청).
    /// 종전: `operatorNote` 가 SessionHeader 의 `operatorNoteAtStart` 에만 저장 →
    /// Trial Library 검색/표시 불가. 신규: Trial 본체에 영구 저장 → 검색 + 표시 + 학습.
    /// nil / empty = 메모 입력 안 됨.
    public let operatorNote: String?

    public init(
        id: String,
        startedAtIso: String,
        endedAtIso: String?,
        durationSec: Double,
        endReason: EndReason,
        config: TrialConfig,
        outcome: TrialOutcome,
        label: UserLabel? = nil,
        timeseries: TimeseriesRef? = nil,
        operatorNote: String? = nil,
        schemaVersion: Int? = WalkTrial.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.startedAtIso = startedAtIso
        self.endedAtIso = endedAtIso
        self.durationSec = durationSec
        self.endReason = endReason
        self.config = config
        self.outcome = outcome
        self.label = label
        self.timeseries = timeseries
        self.operatorNote = operatorNote
    }

    // MARK: - Backward-compat 위한 decode (미래 필드 추가 대비)

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case id, startedAtIso, endedAtIso, durationSec, endReason
        case config, outcome, label, timeseries, operatorNote
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // A01 — 버전 필드 도입 전 파일은 nil 로 남긴다(= v1).
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion)
        self.id = try c.decode(String.self, forKey: .id)
        self.startedAtIso = try c.decode(String.self, forKey: .startedAtIso)
        self.endedAtIso = try c.decodeIfPresent(String.self, forKey: .endedAtIso)
        self.durationSec = try c.decode(Double.self, forKey: .durationSec)
        self.endReason = try c.decode(EndReason.self, forKey: .endReason)
        self.config = try c.decode(TrialConfig.self, forKey: .config)
        self.outcome = try c.decode(TrialOutcome.self, forKey: .outcome)
        self.label = try c.decodeIfPresent(UserLabel.self, forKey: .label)
        self.timeseries = try c.decodeIfPresent(TimeseriesRef.self, forKey: .timeseries)
        // V285: backward-compat — 기존 trial json 에 없으면 nil.
        self.operatorNote = try c.decodeIfPresent(String.self, forKey: .operatorNote)
    }

    /// label 만 바꾼 사본. 나머지 필드(메모·형식 버전 포함)는 그대로 둔다.
    /// 종전 `WalkTrialStore.updateLabel` 은 필드를 손으로 다시 나열해, 나중에 추가된
    /// `operatorNote` 가 라벨 저장 때 사라졌다 — 필드가 늘어도 빠뜨리지 않게 여기 한 곳에 둔다.
    public func withLabel(_ newLabel: UserLabel?) -> WalkTrial {
        WalkTrial(
            id: id, startedAtIso: startedAtIso, endedAtIso: endedAtIso,
            durationSec: durationSec, endReason: endReason,
            config: config, outcome: outcome, label: newLabel,
            timeseries: timeseries, operatorNote: operatorNote,
            schemaVersion: schemaVersion
        )
    }
}

// MARK: - EndReason

/// trial 이 어떻게 종료됐는가. 비교 분석 시 "정상 완료 trial 만" filter 가능.
public enum EndReason: String, Codable, Sendable, CaseIterable, Identifiable {
    /// 사용자가 stop 버튼 (또는 단축키) 으로 정상 종료.
    case userStop
    /// preset 의 maxDurationSec 도달로 자동 종료 (정상).
    case maxDuration
    /// emergencyStop (사용자 또는 자동 fall prevention).
    case emergencyStop
    /// fall predictor 가 recommend emergency.
    case fallPredictorTriggered
    /// preflight failure (cradle / risk 미동의 등).
    case preflightFailed
    /// bus disconnect / write 실패 누적.
    case busFailure
    /// 알 수 없음 / 비정상 종료 (앱 crash, deinit 등).
    case unknown

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .userStop:               return "사용자 정지"
        case .maxDuration:            return "최대 시간 도달"
        case .emergencyStop:          return "긴급 정지"
        case .fallPredictorTriggered: return "낙상 예측 발동"
        case .preflightFailed:        return "사전 검증 실패"
        case .busFailure:             return "통신 실패"
        case .unknown:                return "알 수 없음"
        }
    }

    /// 이 종료 사유가 "성공" 으로 간주되는가? — Analyzer 의 stability 계산에 사용.
    public var isSuccess: Bool {
        switch self {
        case .userStop, .maxDuration:                             return true
        case .emergencyStop, .fallPredictorTriggered,
             .preflightFailed, .busFailure, .unknown:             return false
        }
    }
}

// MARK: - TrialConfig

/// trial 시작 시점의 모든 입력 조건 — 재현 가능한 unit.
///
/// `WalkSessionHeader` 의 핵심 필드를 추출 + 정규화. 미래에 신규 조건 (예: motion blending
/// settings) 추가 시 Optional 로 backward-compat.
public struct TrialConfig: Codable, Sendable, Equatable {
    public let preset: String
    /// preset 의 안전 등급 — `WalkLabPreset.safety.rawValue` (safe / caution / highRisk).
    public let presetSafety: String
    /// 보정 강도 level (0..4).
    public let intensityLevel: Int
    /// balance config 4축 + pitchConvention.
    public let balanceConfig: BalanceExperimentConfig
    /// `enableBalanceCorrection` master toggle.
    public let enableBalanceCorrection: Bool
    /// 6 tuning sliders. advanced 모드 OFF 시 모두 default (slider 미사용).
    public let tuning: TuningSnapshot
    /// custom gain (gainProfile=.custom 일 때만 의미).
    public let customGain: CustomGainSnapshot?
    /// `walkingEngine` rawValue (macSparseKeyframe / robotisOnboard).
    public let walkingEngine: String
    /// 실 robot 송출 여부 — **Mac 이 bus 로 모터를 직접 구동**한 trial 만 true.
    /// 추천기·자동 튜너의 "실기 데이터" 판정은 이 값을 쓴다(측정 timeseries 가 따라온다).
    public let isRealRobot: Bool
    /// **A01 (Phase 0)** — trial 시작 시점의 로봇 연결 경로.
    /// 온보드(SSH) 보행은 bus 가 없어 `isRealRobot == false` 로 남지만, 로봇은 실제로
    /// 걷는다 — 종전에는 그런 trial 이 로봇 없는 기구학 시뮬과 구분되지 않았다.
    /// nil = 이 필드 도입 전 trial (구분 불가).
    public let robotLink: TrialRobotLink?
    /// **v1.17.0 (2026-05-21) Phase 4**: 본 trial 의 pilot 입력 통계.
    /// nil = pilot bridge 미연결 (UI preset 만 사용한 trial).
    /// Recommender 가 "사용자 선호 amplitude" 학습 신호로 활용 + Codable backward-compat.
    public let pilotInputs: PilotInputSummary?
    /// **v1.20.10 사이클 16-fix CRITICAL (코덱스)** — capture 시점 `session.advanced` 값.
    /// false 면 walking module 이 preset 의 default command 사용 → slider/pilot 변경 무효.
    /// Recommender 가 pilot-biased 추천 시 본 필드 true 인 trial 만 사용 → 사용자 의도와
    /// 실제 walking 출력의 연결 보장. Codable backward-compat: 기본값 false (legacy trial).
    public let wasAdvancedMode: Bool

    public init(
        preset: String,
        presetSafety: String,
        intensityLevel: Int,
        balanceConfig: BalanceExperimentConfig,
        enableBalanceCorrection: Bool,
        tuning: TuningSnapshot,
        customGain: CustomGainSnapshot? = nil,
        walkingEngine: String,
        isRealRobot: Bool,
        pilotInputs: PilotInputSummary? = nil,
        wasAdvancedMode: Bool = false,
        robotLink: TrialRobotLink? = nil
    ) {
        self.preset = preset
        self.presetSafety = presetSafety
        self.intensityLevel = intensityLevel
        self.balanceConfig = balanceConfig
        self.enableBalanceCorrection = enableBalanceCorrection
        self.tuning = tuning
        self.customGain = customGain
        self.walkingEngine = walkingEngine
        self.isRealRobot = isRealRobot
        self.pilotInputs = pilotInputs
        self.wasAdvancedMode = wasAdvancedMode
        self.robotLink = robotLink
    }

    /// pilot 입력 통계만 바꾼 사본(종료 시점에 첨부). 필드가 늘어도 빠뜨리지 않게 한 곳에 둔다.
    public func withPilotInputs(_ summary: PilotInputSummary?) -> TrialConfig {
        TrialConfig(
            preset: preset, presetSafety: presetSafety, intensityLevel: intensityLevel,
            balanceConfig: balanceConfig, enableBalanceCorrection: enableBalanceCorrection,
            tuning: tuning, customGain: customGain, walkingEngine: walkingEngine,
            isRealRobot: isRealRobot, pilotInputs: summary,
            wasAdvancedMode: wasAdvancedMode, robotLink: robotLink
        )
    }

    /// 연결 경로만 바꾼 사본 — 시작 guard 에서 막혀 로봇에 명령이 나가지 않은 trial 을
    /// "기구학 미리보기" 로 되돌릴 때 쓴다 (`downgradeTrialCaptureToPreview`).
    public func withRobotLink(isRealRobot: Bool, robotLink: TrialRobotLink?) -> TrialConfig {
        TrialConfig(
            preset: preset, presetSafety: presetSafety, intensityLevel: intensityLevel,
            balanceConfig: balanceConfig, enableBalanceCorrection: enableBalanceCorrection,
            tuning: tuning, customGain: customGain, walkingEngine: walkingEngine,
            isRealRobot: isRealRobot, pilotInputs: pilotInputs,
            wasAdvancedMode: wasAdvancedMode, robotLink: robotLink
        )
    }

    // **v1.20.10 사이클 16-fix CRITICAL** — Codable backward-compat: 기존 trial json
    // (wasAdvancedMode 필드 없음) 디코딩 시 false 로 fallback.
    enum CodingKeys: String, CodingKey {
        case preset, presetSafety, intensityLevel, balanceConfig, enableBalanceCorrection,
             tuning, customGain, walkingEngine, isRealRobot, pilotInputs, wasAdvancedMode,
             robotLink
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        preset = try c.decode(String.self, forKey: .preset)
        presetSafety = try c.decode(String.self, forKey: .presetSafety)
        intensityLevel = try c.decode(Int.self, forKey: .intensityLevel)
        balanceConfig = try c.decode(BalanceExperimentConfig.self, forKey: .balanceConfig)
        enableBalanceCorrection = try c.decode(Bool.self, forKey: .enableBalanceCorrection)
        tuning = try c.decode(TuningSnapshot.self, forKey: .tuning)
        customGain = try c.decodeIfPresent(CustomGainSnapshot.self, forKey: .customGain)
        walkingEngine = try c.decode(String.self, forKey: .walkingEngine)
        isRealRobot = try c.decode(Bool.self, forKey: .isRealRobot)
        pilotInputs = try c.decodeIfPresent(PilotInputSummary.self, forKey: .pilotInputs)
        wasAdvancedMode = try c.decodeIfPresent(Bool.self, forKey: .wasAdvancedMode) ?? false
        // A01 — 모르는 값(미래 버전)은 nil 로 내려 trial 전체 디코딩이 실패하지 않게 한다.
        let rawLink = try c.decodeIfPresent(String.self, forKey: .robotLink)
        robotLink = rawLink.flatMap(TrialRobotLink.init(rawValue:))
    }
}

/// **A01 (Phase 0)** — trial 시작 시점에 Mac 이 로봇과 어떻게 연결돼 있었는가.
public enum TrialRobotLink: String, Codable, Sendable, Equatable, CaseIterable {
    /// Mac bus 가 모터를 직접 구동(USB/LAN 브리지). `isRealRobot == true` 와 짝.
    case directBus
    /// 온보드(SSH) — 로봇 demo 가 걷고 Mac 은 명령만 보낸다. 로봇은 실제로 움직였지만
    /// 이 trial 에는 측정 timeseries 가 없다(세션 로거가 이 경로에서는 만들어지지 않는다).
    case onboard
    /// 온보드 엔진 + 자동 브로커링이 켜져 있어 **명령이 로봇에 나갈 수 있었지만**, 온보드
    /// 텔레메트리로 로봇이 확인되지 않은 상태. 브리지는 텔레메트리와 무관하게 명령을
    /// 보내므로(엔진·브로커링·SSH host 만 본다) 이 trial 을 "기구학 시뮬"로 단정할 수 없다.
    /// SSH host 가 비어 있었다면 실제로는 시뮬이다 — 어느 쪽인지 이 값만으로는 모른다.
    case onboardUnconfirmed
    /// 로봇 미연결 — 기구학 시뮬.
    case none

    /// 이 trial 동안 로봇이 실제로 움직였을 **가능성**이 있는가(직결·온보드·미확인 온보드).
    /// 보존 정리처럼 "지워도 되는가"를 묻는 쪽은 이 값이 true 면 지우지 않는다.
    public var mayHaveMovedRobot: Bool {
        switch self {
        case .directBus, .onboard, .onboardUnconfirmed: return true
        case .none: return false
        }
    }
}

/// 6 advanced slider 값. tick rate 와 무관 (start 시점 snapshot).
public struct TuningSnapshot: Codable, Sendable, Equatable {
    public let strideMm: Double
    public let sideMm: Double
    public let turnDeg: Double
    public let periodMs: Double
    public let footHeightMm: Double
    public let balanceGain: Double

    public init(
        strideMm: Double, sideMm: Double, turnDeg: Double,
        periodMs: Double, footHeightMm: Double, balanceGain: Double
    ) {
        self.strideMm = strideMm
        self.sideMm = sideMm
        self.turnDeg = turnDeg
        self.periodMs = periodMs
        self.footHeightMm = footHeightMm
        self.balanceGain = balanceGain
    }

    /// 모든 slider 가 default 값인가 (사용자가 advanced 모드 안 썼는가).
    public var isDefault: Bool {
        strideMm == 0 && sideMm == 0 && turnDeg == 0
            && periodMs == 600 && footHeightMm == 40 && balanceGain == 1.0
    }
}

/// custom gain 4개. gainProfile=.custom 일 때만 의미 있음.
public struct CustomGainSnapshot: Codable, Sendable, Equatable {
    public let hipRoll: Double
    public let knee: Double
    public let anklePitch: Double
    public let ankleRoll: Double

    public init(hipRoll: Double, knee: Double, anklePitch: Double, ankleRoll: Double) {
        self.hipRoll = hipRoll
        self.knee = knee
        self.anklePitch = anklePitch
        self.ankleRoll = ankleRoll
    }
}

// MARK: - TrialOutcome

/// Analyzer 가 계산한 정량 outcome. 비교/추천/순위 매기기 모두 이 구조체 기반.
///
/// **3 핵심 metric** (모두 0..1, 1 이 best):
/// - `stabilityScore` — 안정성 (BalanceState 분포 + fall events 반영)
/// - `smoothnessScore` — 부드러움 (IMU 가속도 std-dev 역수)
/// - `energyScore` — 에너지 효율 (motor temp rise / step 수)
///
/// 4번째 derived: `overallScore` — 3 metric 의 가중 평균.
public struct TrialOutcome: Codable, Sendable, Equatable {
    public let stabilityScore: Double
    public let smoothnessScore: Double
    public let energyScore: Double
    /// 가중 평균 — stability 50%, smoothness 30%, energy 20%. 사용자 ranking 기본 keys.
    public let overallScore: Double

    /// BalanceState 분포 (normal/caution/warning/danger/emergency 각 비율, 합=1.0).
    public let stateDistribution: [String: Double]
    /// fall event 수 (recommend emergency 발동).
    public let fallEventCount: Int
    /// fall event 사이 평균 시간 (초). 0 = fall 없음 (좋음).
    public let meanTimeBetweenFallsSec: Double?
    /// 최대 |roll| (deg).
    public let peakAbsRollDeg: Double
    /// 최대 |pitch| (deg).
    public let peakAbsPitchDeg: Double
    /// 평균 |roll| (deg).
    public let meanAbsRollDeg: Double
    /// 평균 |pitch| (deg).
    public let meanAbsPitchDeg: Double
    /// peak motor temp (°C).
    public let peakMotorTempC: Double
    /// 누적 bus write 실패.
    public let busWriteFailures: Int
    /// 실행된 step 수 (motor write step count).
    public let stepsExecuted: Int
    /// sample 수 (timeseries 길이).
    public let sampleCount: Int

    /// 사이클 163 (P1-3, gyro closed-loop review): 자이로 보정 효과 metric.
    /// nil = 미수집 (legacy trial 또는 보정 disabled 전체 구간).
    public let correctionEffectMetric: CorrectionEffectMetric?

    // MARK: - Phase 1 fall-recovery slots (backward-compat optional)
    //
    // Phase 2 will populate these from FallRecoveryMetrics.aggregate().
    // Phase 1 just adds the fields so the schema is forward-ready.

    /// Fraction of falls in this trial that were successfully recovered (0…1).
    /// nil = no falls occurred OR not yet populated (Phase 2).
    public let recoverySuccessRate: Double?
    /// Mean total recovery time (ms) across all falls in this trial.
    /// nil = no falls occurred OR not yet populated (Phase 2).
    public let recoveryMeanMs: Double?

    /// 사이클 163: 보정 효과 측정 결과.
    /// 보정 ON 구간 vs OFF 구간 의 peak abs roll/pitch 비교.
    public struct CorrectionEffectMetric: Codable, Sendable, Equatable {
        /// 보정 활성 sample 수 (lastCorrectionApplied == true).
        public let correctedSampleCount: Int
        /// 보정 비활성 sample 수.
        public let uncorrectedSampleCount: Int
        /// 보정 적용 비율 (correctedSampleCount / total).
        public let correctionApplyRatio: Double
        /// 보정 ON 구간 의 peak abs roll (deg). nil = correctedSampleCount = 0.
        public let correctedPeakAbsRollDeg: Double?
        /// 보정 ON 구간 의 peak abs pitch (deg).
        public let correctedPeakAbsPitchDeg: Double?
        /// 보정 OFF 구간 의 peak abs roll. nil = uncorrectedSampleCount = 0.
        public let uncorrectedPeakAbsRollDeg: Double?
        /// 보정 OFF 구간 의 peak abs pitch.
        public let uncorrectedPeakAbsPitchDeg: Double?
        /// freshness gate 의 .blocked / .degraded sample 수 (cycle 160).
        public let blockedSampleCount: Int
        public let degradedSampleCount: Int

        public init(correctedSampleCount: Int, uncorrectedSampleCount: Int,
                    correctionApplyRatio: Double,
                    correctedPeakAbsRollDeg: Double?, correctedPeakAbsPitchDeg: Double?,
                    uncorrectedPeakAbsRollDeg: Double?, uncorrectedPeakAbsPitchDeg: Double?,
                    blockedSampleCount: Int, degradedSampleCount: Int) {
            self.correctedSampleCount = correctedSampleCount
            self.uncorrectedSampleCount = uncorrectedSampleCount
            self.correctionApplyRatio = correctionApplyRatio
            self.correctedPeakAbsRollDeg = correctedPeakAbsRollDeg
            self.correctedPeakAbsPitchDeg = correctedPeakAbsPitchDeg
            self.uncorrectedPeakAbsRollDeg = uncorrectedPeakAbsRollDeg
            self.uncorrectedPeakAbsPitchDeg = uncorrectedPeakAbsPitchDeg
            self.blockedSampleCount = blockedSampleCount
            self.degradedSampleCount = degradedSampleCount
        }

        /// 보정 효과 한국어 요약 — Recommender / UI 가 사용.
        public var summaryLabel: String {
            let total = correctedSampleCount + uncorrectedSampleCount
            guard total > 0 else { return "보정 데이터 없음" }
            let pct = Int(correctionApplyRatio * 100)
            if pct == 0 { return "보정 비활성 (\(uncorrectedSampleCount) sample)" }
            if pct == 100 { return "보정 활성 \(pct)% (\(correctedSampleCount) sample)" }
            return "보정 활성 \(pct)% (ON \(correctedSampleCount) / OFF \(uncorrectedSampleCount))"
        }
    }

    public init(
        stabilityScore: Double,
        smoothnessScore: Double,
        energyScore: Double,
        overallScore: Double,
        stateDistribution: [String: Double],
        fallEventCount: Int,
        meanTimeBetweenFallsSec: Double?,
        peakAbsRollDeg: Double,
        peakAbsPitchDeg: Double,
        meanAbsRollDeg: Double,
        meanAbsPitchDeg: Double,
        peakMotorTempC: Double,
        busWriteFailures: Int,
        stepsExecuted: Int,
        sampleCount: Int,
        correctionEffectMetric: CorrectionEffectMetric? = nil,
        recoverySuccessRate: Double? = nil,
        recoveryMeanMs: Double? = nil
    ) {
        self.stabilityScore = stabilityScore
        self.smoothnessScore = smoothnessScore
        self.energyScore = energyScore
        self.overallScore = overallScore
        self.stateDistribution = stateDistribution
        self.fallEventCount = fallEventCount
        self.meanTimeBetweenFallsSec = meanTimeBetweenFallsSec
        self.peakAbsRollDeg = peakAbsRollDeg
        self.peakAbsPitchDeg = peakAbsPitchDeg
        self.meanAbsRollDeg = meanAbsRollDeg
        self.meanAbsPitchDeg = meanAbsPitchDeg
        self.peakMotorTempC = peakMotorTempC
        self.busWriteFailures = busWriteFailures
        self.stepsExecuted = stepsExecuted
        self.sampleCount = sampleCount
        self.correctionEffectMetric = correctionEffectMetric
        self.recoverySuccessRate = recoverySuccessRate
        self.recoveryMeanMs = recoveryMeanMs
    }

    /// "good trial" 판정 — rule-based recommender 의 baseline.
    /// stabilityScore ≥ 0.9 AND fallEventCount = 0 AND overallScore ≥ 0.8.
    public var isGoodTrial: Bool {
        stabilityScore >= 0.9 && fallEventCount == 0 && overallScore >= 0.8
    }
}

// MARK: - UserLabel

/// 사용자 평가 — 별점 + 자유 텍스트 + 태그. Claude critic 의 정성 학습 신호.
///
/// 사용자가 라벨링 안 해도 trial 은 outcome metric 만으로 학습 가능 (라벨 없으면 자동 분석만).
public struct UserLabel: Codable, Sendable, Equatable {
    /// 1..5 별점. 0 = 미평가 (default).
    public let rating: Int
    /// 자유 텍스트 피드백. 비어있을 수 있음.
    public let freeText: String
    /// 사용자/자동 추천 태그 (예: "smooth", "turn-unstable", "too-fast").
    public let tags: [String]
    /// 라벨링 시각 (ISO 8601).
    public let labeledAtIso: String

    public init(rating: Int, freeText: String, tags: [String], labeledAtIso: String) {
        // rating clamp 1..5 — 0 은 의미상 미평가지만 init 으로 들어오면 1 로 보정.
        self.rating = max(1, min(5, rating))
        self.freeText = freeText
        self.tags = tags
        self.labeledAtIso = labeledAtIso
    }
}

// MARK: - TimeseriesRef

/// timeseries 파일 참조. 새로 encoding 하지 않고 기존 `WalkSessionLogger` 가 만든 jsonl 가리킴.
///
/// jsonl 파일은 별도 retention 정책 (30일 cap). trial 요약은 영구.
public struct TimeseriesRef: Codable, Sendable, Equatable {
    /// jsonl 파일 path. App Sandbox container 안의 상대 경로 (예: "sessions/2026-05-21-...-march.jsonl").
    public let jsonlRelativePath: String
    /// sample 수 (sanity check).
    public let sampleCount: Int
    /// sample rate (Hz). 10Hz (v1.14.8+) 또는 20Hz (legacy).
    public let sampleRateHz: Double

    public init(jsonlRelativePath: String, sampleCount: Int, sampleRateHz: Double) {
        self.jsonlRelativePath = jsonlRelativePath
        self.sampleCount = sampleCount
        self.sampleRateHz = sampleRateHz
    }
}

// MARK: - Trial Index Entry

/// `index.json` 의 한 항목 — 모든 trial 의 lightweight 요약 (검색/필터 가속).
///
/// 전체 WalkTrial 을 로드하지 않고 index 만으로 카드 리스트 표시 가능.
public struct TrialIndexEntry: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let startedAtIso: String
    public let preset: String
    public let durationSec: Double
    public let endReason: EndReason
    public let overallScore: Double
    public let stabilityScore: Double
    public let fallEventCount: Int
    public let rating: Int  // 0 = unrated
    public let tagsCount: Int
    public let isRealRobot: Bool
    /// **A01** — `TrialConfig.robotLink` 의 rawValue 사본. 종전 index 에는 없다(nil).
    ///
    /// 문자열로 두는 이유: index 는 배열 전체를 한 번에 디코딩한다. enum 으로 두면 모르는
    /// 값 하나가 index 전체 로드를 실패시키고, 그 상태에서 저장하면 index 가 비워진다.
    public let robotLinkRaw: String?

    /// 연결 경로. 종전 index 항목이거나 모르는 값이면 nil.
    public var robotLink: TrialRobotLink? { robotLinkRaw.flatMap(TrialRobotLink.init(rawValue:)) }

    /// 실기(직결)는 아니지만 로봇이 움직였을 수 있는 trial(온보드·미확인 온보드).
    /// 기구학 시뮬과 한데 "시뮬 N개"로 세면 안 된다.
    public var isOnboardLinked: Bool {
        !isRealRobot && (robotLink?.mayHaveMovedRobot ?? false)
    }

    enum CodingKeys: String, CodingKey {
        case id, startedAtIso, preset, durationSec, endReason, overallScore, stabilityScore
        case fallEventCount, rating, tagsCount, isRealRobot
        case robotLinkRaw = "robotLink"
    }

    public init(
        id: String, startedAtIso: String, preset: String,
        durationSec: Double, endReason: EndReason,
        overallScore: Double, stabilityScore: Double,
        fallEventCount: Int, rating: Int, tagsCount: Int,
        isRealRobot: Bool, robotLink: TrialRobotLink? = nil
    ) {
        self.robotLinkRaw = robotLink?.rawValue
        self.id = id
        self.startedAtIso = startedAtIso
        self.preset = preset
        self.durationSec = durationSec
        self.endReason = endReason
        self.overallScore = overallScore
        self.stabilityScore = stabilityScore
        self.fallEventCount = fallEventCount
        self.rating = rating
        self.tagsCount = tagsCount
        self.isRealRobot = isRealRobot
    }

    /// WalkTrial 에서 index entry 생성.
    public static func from(_ trial: WalkTrial) -> TrialIndexEntry {
        TrialIndexEntry(
            id: trial.id,
            startedAtIso: trial.startedAtIso,
            preset: trial.config.preset,
            durationSec: trial.durationSec,
            endReason: trial.endReason,
            overallScore: trial.outcome.overallScore,
            stabilityScore: trial.outcome.stabilityScore,
            fallEventCount: trial.outcome.fallEventCount,
            rating: trial.label?.rating ?? 0,
            tagsCount: trial.label?.tags.count ?? 0,
            isRealRobot: trial.config.isRealRobot,
            robotLink: trial.config.robotLink
        )
    }
}

// MARK: - Common tags 추천

/// 자동 태그 추천 — outcome metric 기반.
///
/// 사용자가 라벨링 시 시작 자동 채워주는 chip 후보 (사용자가 선택/해제).
public enum WalkTrialAutoTag {
    /// outcome 기반 추천 태그 list (preset + metric pattern 보고).
    public static func suggest(for trial: WalkTrial) -> [String] {
        var tags: [String] = []
        let o = trial.outcome
        let c = trial.config
        // stability 기반
        if o.stabilityScore >= 0.95 { tags.append("stable") }
        if o.stabilityScore < 0.7 { tags.append("unstable") }
        if o.fallEventCount > 0 { tags.append("fall-\(o.fallEventCount)") }
        // smoothness
        if o.smoothnessScore >= 0.9 { tags.append("smooth") }
        if o.smoothnessScore < 0.5 { tags.append("jerky") }
        // preset-specific
        if c.preset.contains("turn") && o.stabilityScore < 0.8 { tags.append("turn-unstable") }
        if c.preset.contains("fast") || c.preset == "jog" { tags.append("high-speed") }
        // duration
        if trial.durationSec < 3 { tags.append("short-trial") }
        if trial.durationSec > 30 { tags.append("long-trial") }
        // outcome by endReason
        if trial.endReason == .emergencyStop || trial.endReason == .fallPredictorTriggered {
            tags.append("aborted-by-safety")
        }
        return tags
    }
}
