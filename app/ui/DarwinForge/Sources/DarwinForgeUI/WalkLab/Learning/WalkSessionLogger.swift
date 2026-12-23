import Foundation

/// **v1.9 (2026-05-17)**: 보행 session 실시간 데이터 로거.
///
/// 매 tick (50ms) `WalkSessionSample` 을 JSONL 한 줄로 append. session 종료 시 close
/// 호출 → header / 마지막 줄 flush + 종료 시간 기록.
///
/// **파일 위치** (A01, Phase 0 — 루트는 `DarwinForgeDataRoot.defaultRoot()` 또는 주입값):
/// - 실기(`isRealRobot == true`): `<root>/sessions/real/{ISO timestamp}-{preset}.jsonl`
///   — 개수 기반 보존(`WalkSessionStore.maxRetainedSessions`)에서 제외. 앱이 지우지 않는다.
/// - 그 외(시뮬·테스트): `<root>/sessions/{ISO timestamp}-{preset}.jsonl` — 30개 보존.
///
/// 테스트는 `storageRoot` 를 주입한다. 주입을 잊어도 XCTest 프로세스의 기본 루트는
/// 프로세스별 임시 디렉터리라 운영 저장소에 닿지 않는다.
///
/// **파일 포맷**:
/// - 첫 줄: `WalkSessionHeader` JSON
/// - 이후 줄: `WalkSessionSample` JSON 각각 한 줄
///
/// **Privacy**: 로봇 데이터는 사용자 Mac 에만 저장 — 외부 전송 없음. 사용자가 직접 삭제 가능.
public final class WalkSessionLogger {

    /// 활성 session 의 file handle.
    private let fileHandle: FileHandle
    private let encoder: JSONEncoder
    public let sessionId: String
    public let filePath: URL
    public let header: WalkSessionHeader
    private(set) public var sampleCount: Int = 0
    /// **v1.9.2 (2026-05-17)**: Logger 가 사용한 startTime — caller (`WalkLabSession`) 이
    /// summary 생성 시 동일 timestamp 사용해야 jsonl filename 과 summary.id 일치.
    /// 종전: caller 가 별도 `Date()` 를 만들어 3ms 정도 drift → matching 실패.
    public let startedAt: Date

    /// 누적 sample buffer — 분석 시 메모리에서 직접 사용 (디스크 read 우회).
    public private(set) var samples: [WalkSessionSample] = []

    /// 신규 session 생성 + JSONL 파일 open + header 작성.
    /// **v1.11 (Codex review 2026-05-18 HIGH-2)**: handoff §3 5 + 3 필드를 헤더에
    /// 직접 기록. v2 pipeline 의 quality analyzer 가 어떤 corrector 설정 인지 인식
    /// 가능. 모든 신규 필드는 Optional — 기존 caller (test fixtures 등) backward-compat.
    public init(preset: String,
                intensityLevel: Int,
                appVersion: String,
                isRealRobot: Bool,
                balanceAlgorithmMode: String? = nil,
                balanceSignConvention: String? = nil,
                balanceGainProfile: String? = nil,
                correctionApplyMode: String? = nil,
                imuSourceAtStart: String? = nil,
                imuScaleSuspicionAtStart: String? = nil,
                operatorNoteAtStart: String? = nil,
                comparisonTag: WalkComparisonTag? = nil,
                // v1.11.10 V2 — 8 axis + tuning + experiment context
                walkingEngine: String? = nil,
                pitchInputConvention: String? = nil,
                enableBalanceCorrectionAtStart: Bool? = nil,
                autoOnboardBrokeringAtStart: Bool? = nil,
                hipPitchOffsetTrimDegAtStart: Double? = nil,
                tuningStrideMm: Double? = nil,
                tuningSideMm: Double? = nil,
                tuningTurnDeg: Double? = nil,
                tuningPeriodMs: Double? = nil,
                tuningFootHeightMm: Double? = nil,
                tuningBalanceGain: Double? = nil,
                customGainHipRoll: Double? = nil,
                customGainKnee: Double? = nil,
                customGainAnklePitch: Double? = nil,
                customGainAnkleRoll: Double? = nil,
                robotModel: String? = nil,
                firmwareVersion: String? = nil,
                onboardPatchVersion: String? = nil,
                experimentId: String? = nil,
                baselineSessionId: String? = nil,
                // v1.11.24 audit P1-2 — start-state diagnostic fields.
                requestedPreset: String? = nil,
                startBlockedReason: String? = nil,
                walkCycleTaskActiveAtStart: Bool? = nil,
                lastRobotEventAtStart: String? = nil,
                // A01 — 저장 루트 주입(nil = 기본 루트). 테스트는 임시 디렉터리를 넘긴다.
                storageRoot: URL? = nil,
                // A01 — 세션 시작 시각(파일 이름·sessionId 의 근거). 테스트 주입용.
                now: Date = Date()) throws {
        let fm = FileManager.default
        // A01 — 실기 세션은 보존 한도 밖의 `sessions/real/` 로 간다. 시뮬·테스트 세션이
        // 아무리 쌓여도 실기 기록을 밀어내지 못하게 디렉터리 자체를 가른다.
        let root = storageRoot ?? DarwinForgeDataRoot.defaultRoot()
        let baseDir = isRealRobot
            ? WalkSessionStore.realDirectory(root: root)
            : WalkSessionStore.directory(root: root)
        try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let iso = isoFormatter.string(from: now)
        let safeStamp = iso.replacingOccurrences(of: ":", with: "-")
        let fileName = "\(safeStamp)-\(preset).jsonl"
        let url = baseDir.appendingPathComponent(fileName)
        // A01 — 실기 영역은 추가만 된다. 아래 `createFile` 은 같은 이름이 있으면 내용을
        // 비우므로, 이미 있는 실기 세션과 이름이 겹치면 덮어쓰지 않고 실패한다
        // (호출부는 로깅 없이 보행을 계속한다 — 기존 기록을 잃는 것보다 낫다).
        if isRealRobot && fm.fileExists(atPath: url.path) {
            throw CocoaError(.fileWriteFileExists)
        }

        self.sessionId = safeStamp
        self.filePath = url
        self.startedAt = now
        self.header = WalkSessionHeader(
            schemaVersion: WalkSessionHeader.currentSchemaVersion,
            sessionId: safeStamp,
            startTimeIso: iso,
            preset: preset,
            intensityLevelAtStart: intensityLevel,
            appVersion: appVersion,
            isRealRobot: isRealRobot,
            balanceAlgorithmMode: balanceAlgorithmMode,
            balanceSignConvention: balanceSignConvention,
            balanceGainProfile: balanceGainProfile,
            correctionApplyMode: correctionApplyMode,
            imuSourceAtStart: imuSourceAtStart,
            imuScaleSuspicionAtStart: imuScaleSuspicionAtStart,
            operatorNoteAtStart: operatorNoteAtStart,
            comparisonTag: comparisonTag,
            walkingEngine: walkingEngine,
            pitchInputConvention: pitchInputConvention,
            enableBalanceCorrectionAtStart: enableBalanceCorrectionAtStart,
            autoOnboardBrokeringAtStart: autoOnboardBrokeringAtStart,
            hipPitchOffsetTrimDegAtStart: hipPitchOffsetTrimDegAtStart,
            tuningStrideMm: tuningStrideMm,
            tuningSideMm: tuningSideMm,
            tuningTurnDeg: tuningTurnDeg,
            tuningPeriodMs: tuningPeriodMs,
            tuningFootHeightMm: tuningFootHeightMm,
            tuningBalanceGain: tuningBalanceGain,
            customGainHipRoll: customGainHipRoll,
            customGainKnee: customGainKnee,
            customGainAnklePitch: customGainAnklePitch,
            customGainAnkleRoll: customGainAnkleRoll,
            robotModel: robotModel,
            firmwareVersion: firmwareVersion,
            onboardPatchVersion: onboardPatchVersion,
            experimentId: experimentId,
            baselineSessionId: baselineSessionId,
            // v1.11.24 audit P1-2
            requestedPreset: requestedPreset,
            startBlockedReason: startBlockedReason,
            walkCycleTaskActiveAtStart: walkCycleTaskActiveAtStart,
            motorWriteStarted: nil,           // logger close 시 caller 가 update (header is immutable)
            motorWriteStepCount: nil,
            onboardAckStatus: nil,
            lastRobotEventAtStart: lastRobotEventAtStart
        )

        self.encoder = JSONEncoder()
        self.encoder.outputFormatting = [.withoutEscapingSlashes]

        // 파일 생성 + 첫 줄 = header.
        fm.createFile(atPath: url.path, contents: nil)
        self.fileHandle = try FileHandle(forWritingTo: url)
        try writeLine(header)
    }

    /// 매 tick 호출 — sample 한 줄 append + 메모리 buffer 에도 보관.
    ///
    /// **v1.11.25 (2026-05-21) audit log-C/P**:
    /// - **fsync**: 매 `fsyncEverySampleCount` (50 = 2.5초 at 20Hz) 마다 disk flush.
    ///   종전: OS page cache 만 → crash 시 마지막 ~수 KB sample 손실.
    /// - **메모리 cap**: `samples` 배열 size `samplesMemoryCap` (30,000 ≈ 25분 at 20Hz) 초과
    ///   시 oldest 부터 drop. 장시간 보행에서 14 MB+ 누적 방지.
    public func append(_ sample: WalkSessionSample) {
        samples.append(sample)
        if samples.count > Self.samplesMemoryCap {
            samples.removeFirst(samples.count - Self.samplesMemoryCap)
        }
        sampleCount += 1
        // file write 는 throw 가능 — silent 처리 (디스크 full 같은 edge case).
        try? writeLine(sample)
        // 주기 fsync — disk flush 보장.
        if sampleCount % Self.fsyncEverySampleCount == 0 {
            try? fileHandle.synchronize()
        }
    }

    /// **v1.11.25 audit log-C**: fsync cadence (sample 단위).
    /// 50 samples × 50ms = 2.5초마다 disk flush.
    /// trade-off: 너무 자주 (매 tick) = disk I/O ↑, 너무 드물면 crash 손실 ↑.
    /// 2.5초 ≈ 1 보행 cycle 정도 — 합리적 균형.
    public static let fsyncEverySampleCount: Int = 50

    /// **v1.11.25 audit log-P**: in-memory samples buffer cap.
    /// 30,000 sample × ~500 bytes ≈ 15 MB. 25분 보행분 (대부분 1 session 충분).
    /// 분석 시 `WalkSessionAnalyzer.analyze(logger.samples, ...)` 는 최근 25분만 사용.
    /// 디스크 jsonl 은 cap 없음 (전체 보존).
    public static let samplesMemoryCap: Int = 30_000

    /// session 종료 — file close + sync.
    ///
    /// **v1.11.24 (2026-05-20) audit iter2-H**: motor write 진단을 footer 로 append.
    /// 종전: header 가 immutable 이라 종료-시점 값 (motorWriteStarted / stepCount / ackStatus)
    /// 이 jsonl 에 안 남았음. 본 close 가 마지막 줄에 footer object 한 줄 추가.
    /// `WalkSessionFooter` 를 별도 decode 하지 않는 분석기는 마지막 줄을 그냥 skip → 호환.
    public func close(
        motorWriteStarted: Bool? = nil,
        motorWriteStepCount: Int? = nil,
        onboardAckStatus: String? = nil,
        endReason: String? = nil
    ) {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let footer = WalkSessionFooter(
            closedAtIso: isoFormatter.string(from: Date()),
            totalSampleCount: sampleCount,
            motorWriteStarted: motorWriteStarted,
            motorWriteStepCount: motorWriteStepCount,
            onboardAckStatus: onboardAckStatus,
            endReason: endReason
        )
        try? writeLine(footer)
        // v1.11.25 audit log-C — 종료 시 명시 fsync. close() 만으로는 disk flush 미보장.
        try? fileHandle.synchronize()
        try? fileHandle.close()
    }

    /// 분석 결과 (`WalkSessionSummary`) 를 별도 `.summary.json` 파일로 저장.
    public func writeSummary(_ summary: WalkSessionSummary) throws {
        let summaryURL = filePath.deletingPathExtension().appendingPathExtension("summary.json")
        let data = try encoder.encode(summary)
        try data.write(to: summaryURL, options: .atomic)
    }

    // MARK: - Private

    private func writeLine<T: Encodable>(_ value: T) throws {
        let data = try encoder.encode(value)
        try fileHandle.write(contentsOf: data)
        try fileHandle.write(contentsOf: Data("\n".utf8))
    }
}
