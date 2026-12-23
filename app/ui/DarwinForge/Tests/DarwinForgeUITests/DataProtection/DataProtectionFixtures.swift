import Foundation
@testable import DarwinForgeUI

/// **A01 (Phase 0)** 데이터 보호 테스트 공용 픽스처.
enum DataProtectionFixtures {

    /// 테스트 하나가 쓰는 임시 저장 루트. 호출부가 `defer` 로 지운다.
    static func makeTempRoot(_ label: String = "a01") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("df-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func makeSample(t: Double, onboard: WalkSessionOnboardSnapshot? = nil) -> WalkSessionSample {
        WalkSessionSample(
            t: t, preset: "march", intensityLevel: 1,
            imuRollDeg: 1.5, imuPitchDeg: -0.5,
            correctorRollErrDeg: 0, correctorPitchErrDeg: 0,
            balanceState: "normal", correctorDeltas: Array(repeating: 0, count: 8),
            imuSource: "real", batteryVolts: 12.1, motorAvgTemp: 40,
            onboard: onboard
        )
    }

    static func makeSummary(id: String, preset: String = "march",
                            startTimeIso: String = "2026-05-24T10:00:00Z") -> WalkSessionSummary {
        WalkSessionSummary(
            id: id, preset: preset, startTimeIso: startTimeIso,
            durationSec: 3.0, sampleCount: 60, intensityLevelUsed: 1,
            meanAbsRoll: 1.0, meanAbsPitch: 0.5,
            rollStdev: 0.3, pitchStdev: 0.2,
            peakAbsRoll: 3.0, peakAbsPitch: 2.0,
            oscillationScore: 0.1, correctorEffectivenessScore: 0.8,
            recommendedIntensityLevel: 1, recommendationReason: "안정",
            confidence: 0.9
        )
    }

    static func makeTrial(
        id: String,
        preset: String = "march",
        isRealRobot: Bool,
        // 기본은 "지금" — 기본 이니셜라이저로 만든 저장소는 백그라운드에서 90일 지난
        // 시뮬 trial 을 정리하므로, 고정된 과거 날짜를 쓰면 테스트가 날짜에 따라 깨진다.
        startedAtIso: String = DataProtectionFixtures.nowIso(),
        score: Double = 0.9,
        operatorNote: String? = nil,
        timeseries: TimeseriesRef? = nil,
        // nil = 출처에서 유도(실기 → 직결, 아니면 미연결). 온보드 trial 은 명시한다.
        robotLink: TrialRobotLink? = nil,
        endReason: EndReason = .userStop
    ) -> WalkTrial {
        WalkTrial(
            id: id,
            startedAtIso: startedAtIso,
            endedAtIso: nil,
            durationSec: 10,
            endReason: endReason,
            config: TrialConfig(
                preset: preset, presetSafety: "safe", intensityLevel: 2,
                balanceConfig: .defaultRobotis,
                enableBalanceCorrection: true,
                tuning: TuningSnapshot(strideMm: 10, sideMm: 0, turnDeg: 0,
                                       periodMs: 600, footHeightMm: 40, balanceGain: 1.0),
                walkingEngine: "macSparseKeyframe",
                isRealRobot: isRealRobot,
                robotLink: robotLink ?? (isRealRobot ? .directBus : TrialRobotLink.none)
            ),
            outcome: TrialOutcome(
                stabilityScore: score, smoothnessScore: score, energyScore: score,
                overallScore: score,
                stateDistribution: ["normal": 1.0],
                fallEventCount: 0, meanTimeBetweenFallsSec: nil,
                peakAbsRollDeg: 0, peakAbsPitchDeg: 0, meanAbsRollDeg: 0, meanAbsPitchDeg: 0,
                peakMotorTempC: 35, busWriteFailures: 0, stepsExecuted: 30, sampleCount: 100
            ),
            label: nil,
            timeseries: timeseries,
            operatorNote: operatorNote
        )
    }

    static func nowIso() -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: Date())
    }

    /// 세션 jsonl 의 각 줄(헤더 포함)을 문자열로 읽는다.
    static func lines(of url: URL) throws -> [String] {
        try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
    }

    /// 디렉터리의 파일 이름 목록(하위 디렉터리 제외, 정렬).
    static func fileNames(in dir: URL, withExtension ext: String) -> [String] {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.pathExtension == ext }.map { $0.lastPathComponent }.sorted()
    }
}
