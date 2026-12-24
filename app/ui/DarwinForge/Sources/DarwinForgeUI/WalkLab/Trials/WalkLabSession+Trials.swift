import Foundation

/// **v1.15.0 (2026-05-21) — Phase 1 WalkLabSession 통합 hook**.
///
/// `WalkLabSession` 의 trial 생애주기 통합은 별도 extension 으로 분리 (god object 확장 금지).
/// Main file 에는 다음 2개 stored property 만 추가:
///   - `public var pendingLabelTrial: WalkTrial?` — 라벨 sheet 트리거 (SwiftUI .sheet item).
///   - `private var trialStartCapture: TrialStartCapture?` — start 시점 ephemeral capture.
///
/// 모든 메서드는 이 extension 안. main session 의 sessionLogger 가 jsonl 만들고, 종료 시
/// 본 extension 이 timeseries 로드 → Analyzer → Trial 생성 → Store 저장 → 라벨 sheet 트리거.
///
/// # 호출 site
///
/// 1. `start(_:)` preflight 통과 직후 — `captureTrialStart(preset:)`
/// 2. `stop()` 진입 직후 — `finalizeTrialIfPending(endReason: .userStop)`
/// 3. `emergencyStop(trigger:)` 진입 직후 — `finalizeTrialIfPending(endReason: .emergencyStop)`
/// 4. 보행 cycle 이 스스로 끝남 — `swcHandleCycleEnded` → `finalizeTrialOnCycleEnd`
/// 5. 균형 완화 자동 정지 등 — `cancelWalkCycle(…, trialEndReason:)`
///
/// 불변식: trial 확정은 항상 `finalizeSessionLog()` **앞**이다(로거가 살아 있어야 측정값이 붙는다).
/// 4·5 는 자동 종료라 라벨 시트를 보류한다(`WalkLabRecorder.HeldLabelPrompt`).

/// trial 시작 시점의 ephemeral snapshot — finalize 시 outcome 계산에 사용.
struct TrialStartCapture {
    let startedAt: Date
    let preset: WalkLabPreset
    /// `var` 인 이유: 시작 guard 에서 막히면 연결 경로를 "명령 안 나감" 으로 되돌린다.
    var config: TrialConfig
    /// sessionLogger 가 만든 jsonl 파일 경로 snapshot. nil = logger 비활성.
    let loggerFilePath: URL?
    /// sessionLogger 의 sessionId — trial.id 와 동일.
    let loggerSessionId: String?
    /// **V285 (2026-05-24)** — start 시점 사이드바 메모. finalize 시 WalkTrial 에 영구 저장.
    let operatorNote: String?
    /// 이 capture 의 신원. 보행 cycle task 가 스스로 끝날 때 "내가 시작될 때 걸려 있던
    /// trial" 만 확정하도록 대조한다 — 늦게 도착한 이전 cycle 의 종료 처리가 그사이 새로
    /// 시작된 trial 을 조기 확정하면 안 된다.
    let token = UUID()
}

extension WalkLabSession {

    /// 걸려 있는 trial capture 를 **기구학 미리보기** 로 되돌린다 — 로봇에 보행 명령이
    /// 나가지 않았을 때 부른다.
    ///
    /// `captureTrialStart` 는 하드웨어 guard(dxl power · 토크 · IMU · caution preset)보다
    /// 먼저 불리고 그때 bus 가 있으면 "실기 · 직결" 로 적는다. 그 뒤 guard 에서 막히면 모터는
    /// 움직이지 않고 화면의 기구학 타이머만 도는데, 종전에는 그 trial 이 실기로 저장돼
    /// 영구 보존되고 추천기의 실기 근거에 들어갔다 (통합 리뷰, 2026-12).
    /// token 은 그대로다 — 같은 trial 이다.
    @MainActor
    func downgradeTrialCaptureToPreview() {
        guard var capture = trialStartCapture else { return }
        guard capture.config.isRealRobot || capture.config.robotLink != TrialRobotLink.none else { return }
        capture.config = capture.config.withRobotLink(isRealRobot: false, robotLink: TrialRobotLink.none)
        trialStartCapture = capture
    }

    /// trial 시작 — start(_:) preflight 통과 직후 호출.
    @MainActor
    func captureTrialStart(preset: WalkLabPreset) {
        let isReal = (store?.bus != nil)
        // A01 — 온보드(SSH)는 bus 가 없어 isReal=false 지만 로봇은 실제로 걷는다.
        // 기구학 시뮬과 구분되도록 연결 경로를 따로 남긴다(판정은 `trialRobotLink`).
        let link = Self.trialRobotLink(
            busActive: isReal,
            walkingEngine: walkingEngine,
            telemetryMode: store?.telemetryMode ?? .offline,
            onboardBrokering: autoOnboardBrokering
        )
        let tuning = TuningSnapshot(
            strideMm: strideMm,
            sideMm: sideMm,
            turnDeg: turnDeg,
            periodMs: customPeriodMs,
            footHeightMm: footHeightMm,
            balanceGain: balanceGain
        )
        let customGain: CustomGainSnapshot? = balanceExperimentConfig.gainProfile == .custom
            ? CustomGainSnapshot(
                hipRoll: customHipRollGain,
                knee: customKneeGain,
                anklePitch: customAnklePitchGain,
                ankleRoll: customAnkleRollGain
            )
            : nil
        // **v1.20.1 (사이클 7)**: capture 시점엔 pilotInputs nil — finalize 시 bridge 의
        // accumulator snapshot 추가. start 시점 pilot 사용 통계는 새 trial 시점에서 reset.
        let config = TrialConfig(
            preset: preset.rawValue,
            presetSafety: preset.safety.rawValue,
            intensityLevel: correctorIntensityLevel,
            balanceConfig: balanceExperimentConfig,
            enableBalanceCorrection: enableBalanceCorrection,
            tuning: tuning,
            customGain: customGain,
            walkingEngine: walkingEngine.rawValue,
            isRealRobot: isReal,
            pilotInputs: nil,
            // **v1.20.10 사이클 16-fix CRITICAL (코덱스)** — advanced 여부 capture.
            // false 면 pilot/slider 가 walking 출력에 영향 안 줌 (preset default 만 사용) →
            // Recommender 가 본 trial 의 pilot.peak 를 comfort signal 로 신뢰 못 함.
            wasAdvancedMode: advanced,
            robotLink: link
        )
        // pilot bridge 의 누적 통계 reset — 신규 trial 의 깨끗한 시작.
        pilotBridge?.accumulator.reset()
        // 새 trial 이 시작됐다 — 이전 trial 의 보류된 라벨 시트는 버린다(trial 자체는 저장돼
        // 있고 Library 에서 라벨을 붙일 수 있다). 걷는 중에 지난 trial 의 시트가 뜨면 안 된다.
        recorder.heldLabelPrompt = nil
        trialStartCapture = TrialStartCapture(
            startedAt: Date(),
            preset: preset,
            config: config,
            loggerFilePath: nil,  // logger 는 startWalkCycle 안에서 만들어짐 — finalize 시 다시 확인.
            loggerSessionId: nil,
            // V285 (2026-05-24) — start 시점 사이드바 메모 캡쳐. empty/nil 명시 처리.
            operatorNote: (operatorNote?.isEmpty == false) ? operatorNote : nil
        )
    }

    /// trial 종료 — stop() / emergencyStop() 등 종료 path 진입 직후 호출.
    /// **idempotent**: 같은 trial 에 대해 여러 번 호출돼도 한 번만 저장 (capture 가 nil 됨).
    ///
    /// - Parameter holdLabelPrompt: true = 자동 종료. trial 은 저장하되 라벨 시트는 사용자가
    ///   정지를 누를 때까지 보류한다(`WalkLabRecorder.HeldLabelPrompt` 참조 — 로봇이 아직
    ///   토크 ON 으로 기울어 있을 수 있는 순간에 E-STOP 을 가리는 시트를 띄우지 않는다).
    @MainActor
    func finalizeTrialIfPending(endReason: EndReason, holdLabelPrompt: Bool = false) {
        guard let cap = trialStartCapture else {
            // 걸린 trial 이 없다. 자동 종료로 이미 확정된 trial 의 라벨 시트가 보류 중이면,
            // 사용자가 정지를 누른 지금 띄운다(저장이 아직이면 끝나는 대로).
            if !holdLabelPrompt { releaseHeldLabelPrompt() }
            return
        }
        trialStartCapture = nil  // idempotent guard.
        recorder.heldLabelPrompt = holdLabelPrompt
            ? WalkLabRecorder.HeldLabelPrompt(token: cap.token, trial: nil, userReleased: false)
            : nil

        let endedAt = Date()
        let duration = endedAt.timeIntervalSince(cap.startedAt)

        // logger 가 살아있다면 file path 를 가져온다 (start 시점엔 미생성).
        //
        // **A01 (Phase 0) 버그 수정**: 종전에는 `sessionLogger as? WalkSessionLoggerProtocolMirror`
        // 로 꺼냈는데 `WalkSessionLogger` 는 그 프로토콜을 채택한 적이 없다 — 캐스트가 항상
        // nil 이라 **모든 trial 이 timeseries 참조 없이** 저장됐고, outcome 은 sample 0개로
        // 계산됐다(stability 0 / overall 0.35 고정). 실기 trial 도 측정값이 반영되지 않았다.
        let loggerPath: URL? = sessionLogger?.filePath

        // timeseries 정보 — logger 가 있고 sample count > 0 이면 ref.
        let timeseries: TimeseriesRef? = makeTimeseriesRef(
            loggerPath: loggerPath
        )

        // outcome 계산 + 저장. main actor 안에서 진행 (deinit safety).
        //
        // **v1.15.0.1 (2026-05-21) — flaky trap fix**: 종전 `Task.detached` 는 self 를
        // strong capture 해 instance lifetime 을 background queue 로 연장. 그 결과 deinit 이
        // background 에서 fire → `MainActor.assumeIsolated` trap (signal 5). 신규: 외부
        // Task 는 main isolated (호출자가 @MainActor func) 로 두고, file I/O 만 nonisolated
        // helper 로 분기 (WalkTrialStore 가 @unchecked Sendable). self 의 deinit 은 main
        // 에서 보장.
        let stepsExec = self.motorWriteStepCount
        let busFails = self.store?.busWriteFailureCount ?? 0
        let trialId = timeseries.map { _ in cap.startedAt.iso8601 + "-" + cap.preset.rawValue }
            ?? UUID().uuidString
        // **v1.20.1 (사이클 7)** — pilot bridge 의 누적 통계 snapshot + reset.
        // bridge / finalize 모두 @MainActor 라 hop 불필요. nil = pilot 미연결 (UI preset 전용 trial).
        let pilotSummary = pilotBridge?.snapshotAndReset()
        // A01 — 주입된 저장소를 지금(main) 잡아 둔다. 종전에는 아래 Task 가 `.shared` 를
        // 직접 불러, 테스트가 세션을 돌릴 때마다 운영 저장소에 trial 이 쌓였다.
        let trialStore = recorder.trialStore
        recorder.lastTrialFinalizeTask = Task { [weak self, cap, endedAt, duration, timeseries, endReason, stepsExec, busFails, trialId, pilotSummary, trialStore, holdLabelPrompt] in
            // file I/O — background hop. WalkTrialStore 는 nonisolated 라 안전.
            let samples: [WalkSessionSample] = await Task.detached(priority: .utility) {
                guard let ref = timeseries else { return [] }
                return trialStore.loadTimeseriesSamples(ref: ref) ?? []
            }.value

            let outcome = WalkTrialAnalyzer.analyze(
                samples: samples,
                endReason: endReason,
                durationSec: duration,
                stepsExecuted: stepsExec,
                busWriteFailures: busFails
            )
            // **v1.20.1 (사이클 7)** — capture 시점 nil 이던 pilotInputs 를 종료 시 첨부.
            // 불변성 규칙 준수: `cap.config` 는 수정 안 하고 새 TrialConfig 생성.
            let finalConfig = cap.config.withPilotInputs(pilotSummary)
            let trial = WalkTrial(
                id: trialId,
                startedAtIso: cap.startedAt.iso8601,
                endedAtIso: endedAt.iso8601,
                durationSec: duration,
                endReason: endReason,
                config: finalConfig,
                outcome: outcome,
                label: nil,
                timeseries: timeseries,
                // V285 (2026-05-24) — start 시점 메모 영구 보존.
                // 사후 라벨 sheet 의 freeText 와 별개 (start vs after-session).
                operatorNote: cap.operatorNote
            )
            // append 는 nonisolated → 어디서나 OK.
            trialStore.append(trial)
            // 라벨 sheet 트리거는 main isolated (UI mutation).
            await MainActor.run {
                guard let self else { return }
                guard holdLabelPrompt else {
                    self.pendingLabelTrial = trial
                    return
                }
                // 자동 종료 — 보류. 그사이 새 trial 이 시작됐으면(보류가 지워졌거나 다른
                // token) 아무것도 띄우지 않는다.
                guard var held = self.recorder.heldLabelPrompt, held.token == cap.token else { return }
                if held.userReleased {
                    self.recorder.heldLabelPrompt = nil
                    self.pendingLabelTrial = trial
                } else {
                    held.trial = trial
                    self.recorder.heldLabelPrompt = held
                }
            }
        }
    }

    /// 보류된 라벨 시트를 띄운다 — 사용자가 정지/비상 정지를 눌렀을 때.
    /// 저장이 아직 끝나지 않았으면 표시만 해 두고, 저장 Task 가 끝나면서 띄운다.
    @MainActor
    private func releaseHeldLabelPrompt() {
        guard var held = recorder.heldLabelPrompt else { return }
        if let trial = held.trial {
            recorder.heldLabelPrompt = nil
            pendingLabelTrial = trial
        } else {
            held.userReleased = true
            recorder.heldLabelPrompt = held
        }
    }

    /// 보행 cycle task 가 **스스로** 끝났을 때(최대 시간 도달·통신 실패) trial 을 확정한다.
    /// 반드시 `finalizeSessionLog()` **앞에서** 부른다.
    ///
    /// **A01 리뷰 수정**: 종전에는 이 경로가 `finalizeSessionLog()` 만 불러 로거를 먼저
    /// 닫았다. trial 은 사용자가 나중에 정지를 눌러야 확정됐는데 그때는 로거가 없어
    /// timeseries 참조 없이 sample 0개로 채점됐다(stability 0 / overall 0.35 자리표시,
    /// 종료 사유는 "사용자 정지", 길이는 정지를 누를 때까지의 대기 시간 포함). 정지를
    /// 누르지 않고 다음 preset 을 시작하면 trial 자체가 사라졌다.
    ///
    /// - Parameters:
    ///   - reason: cycle 종료 사유. `.userCancelled` 는 취소한 쪽(stop / emergencyStop /
    ///     `cancelWalkCycle`)이 이미 확정했거나 확정할 책임이 있으므로 여기서는 건드리지 않는다.
    ///   - token: cycle 을 띄울 때 걸려 있던 capture 의 token. 지금 걸린 capture 와 다르면
    ///     (그사이 새 trial 이 시작됐다) 아무것도 하지 않는다.
    @MainActor
    func finalizeTrialOnCycleEnd(reason: WalkCycleResult.EndReason, token: UUID?) {
        guard let token, trialStartCapture?.token == token else { return }
        switch reason {
        case .completedMaxDuration:
            finalizeTrialIfPending(endReason: .maxDuration, holdLabelPrompt: true)
        case .lowerBodyWriteFailure, .bulkWriteFailure, .busDisconnected:
            finalizeTrialIfPending(endReason: .busFailure, holdLabelPrompt: true)
        case .userCancelled:
            return
        }
    }

    @MainActor
    private func makeTimeseriesRef(loggerPath: URL?) -> TimeseriesRef? {
        guard let path = loggerPath else { return nil }
        // `sessions/` 기준 상대 경로. 실기 세션은 `real/<filename>` (A01).
        return TimeseriesRef(
            jsonlRelativePath: WalkTrialStore.timeseriesRelativePath(forSessionFile: path),
            sampleCount: (sessionLogger?.sampleCount) ?? 0,
            sampleRateHz: 10.0  // v1.14.8: tickDtSec 0.1 = 10Hz.
        )
    }
}

// MARK: - A01 — 저장소 주입 + 연결 경로 판정

extension WalkLabSession {

    /// 세션 종료 시 trial 을 쓰는 저장소(기본 `.shared`). 테스트는 임시 저장소를 꽂는다.
    /// 세션 jsonl 저장 루트도 같은 루트로 맞춘다 — trial 의 timeseries 참조가 그 저장소의
    /// `sessions/` 를 가리키므로 둘이 어긋나면 trial 이 자기 timeseries 를 못 찾는다.
    @MainActor
    public var trialStore: WalkTrialStore {
        get { recorder.trialStore }
        set {
            recorder.trialStore = newValue
            recorder.storageRoot = newValue.storageRoot
        }
    }

    /// trial 시작 시점의 로봇 연결 경로(순수 함수).
    /// - bus 가 살아 있으면 직결.
    /// - bus 없이 온보드 엔진 + 온보드 텔레메트리(라이브든 stale 이든 그 경로가 선택된
    ///   상태)면 온보드.
    /// - 온보드 엔진 + 자동 브로커링 ON 인데 텔레메트리가 offline 이면 **미확인 온보드**.
    ///   브리지(`WalkLabOnboardBridge.shouldSend`)는 텔레메트리를 보지 않고 엔진·브로커링·
    ///   SSH host 만으로 명령을 보낸다 — 연결 직후 첫 샘플 2개가 오기 전이나 텔레메트리
    ///   업링크만 끊긴 동안에도 로봇은 걷는다. 그 trial 을 "기구학 시뮬(none)"로 적으면
    ///   실기 보행이 시뮬 기록으로 둔갑한다. host 는 세션이 모르므로 단정하지 않고 따로 표시한다.
    /// - 그 밖(Mac 키프레임 엔진인데 bus 없음, 또는 브로커링 OFF)은 명령이 나갈 길이 없다 — 시뮬.
    nonisolated static func trialRobotLink(busActive: Bool,
                                           walkingEngine: WalkingEngine,
                                           telemetryMode: TelemetryMode,
                                           onboardBrokering: Bool) -> TrialRobotLink {
        if busActive { return .directBus }
        guard walkingEngine == .robotisOnboard else { return .none }
        let onboardPath = (telemetryMode == .onboard || telemetryMode == .onboardStale)
        if onboardPath { return .onboard }
        return onboardBrokering ? .onboardUnconfirmed : .none
    }

    /// 지금 `start(_:)` 를 부르면 실 로봇에 보행 명령이 나갈 **수 있는가**.
    ///
    /// "로봇이 연결돼 보이는가"(`ConnectionStore.isRobotConnected` — 텔레메트리 라이브 여부)
    /// 가 아니라 **명령 경로가 열려 있는가**를 묻는다. 온보드 엔진이 선택돼 있으면 bus 도
    /// 텔레메트리도 없어도 브리지가 SSH 로 명령을 보낼 수 있다(브로커링은 연결 시퀀스가
    /// 켜고, 보행 도중에도 켜질 수 있어 조건에서 뺐다 — 닫힌 쪽으로 판정).
    /// "시뮬 전용" 도구는 이 값이 true 면 돌면 안 된다.
    @MainActor
    public var mayCommandRealRobot: Bool {
        Self.mayCommandRealRobot(robotConnected: store?.isRobotConnected ?? false,
                                 walkingEngine: walkingEngine)
    }

    nonisolated static func mayCommandRealRobot(robotConnected: Bool,
                                                walkingEngine: WalkingEngine) -> Bool {
        robotConnected || walkingEngine == .robotisOnboard
    }
}

// MARK: - Date ISO 8601 helper

private extension Date {
    var iso8601: String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: self)
    }
}
