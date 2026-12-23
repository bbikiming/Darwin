import Foundation

/// **A01 (Phase 0)** — 낙상 기록 manifest 생성.
///
/// `WalkLabSession+AutoRecovery.swift` 가 이미 파일 길이 한도(800줄)를 넘어 있어, 낙상
/// 기록의 출처 판정은 낙상 텔레메트리 쪽 파일에 둔다(복구 오케스트레이션 파일을 키우지 않는다).
@MainActor
extension WalkLabSession {

    /// 낙상 기록 manifest — 지금 세션 상태에서 만든다.
    ///
    /// **A01 (Phase 0)**: 실기/시뮬 출처와 연결 경로를 남긴다(trial 과 같은 판정 함수).
    /// 종전 manifest 에는 출처가 없어 로봇 없이 생긴 낙상 기록과 실기 낙상을 가를 수 없었다.
    internal func makeFallTelemetryManifest(sessionId: String) -> FallTelemetryManifest {
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let link = Self.trialRobotLink(
            busActive: store?.bus != nil,
            walkingEngine: walkingEngine,
            telemetryMode: store?.telemetryMode ?? .offline,
            onboardBrokering: autoOnboardBrokering
        )
        // 미확인 온보드(명령 경로는 열려 있으나 텔레메트리로 로봇이 확인되지 않음)는
        // 실기라고도 시뮬이라고도 적지 않는다 — 출처를 비워 "모름"으로 남긴다.
        let provenance: FallDataProvenance? = {
            switch link {
            case .directBus, .onboard: return .real
            case .none: return .sim
            case .onboardUnconfirmed: return nil
            }
        }()
        return FallTelemetryManifest(
            sessionId: sessionId,
            startedAtISO: ISO8601DateFormatter().string(from: Date()),
            appVersion: appVersion,
            thresholds: FallTelemetryManifest.FallThresholds(
                fallenThresholdDeg: AutoFallRecovery.fallenThresholdDeg,
                settleGyroDps: AutoFallRecovery.settleGyroDps
            ),
            provenance: provenance,
            robotLink: link.rawValue
        )
    }
}
