import Foundation

// MARK: - 직결 조종 순수 로직 (SPEC-P3 §4·§5, 테스트 가능)
//
// SwiftUI 없는 순수 Foundation 계층 — 뷰에서 분리해 유닛테스트 가능.

// MARK: - 오버레이 좌표 변환 (SPEC-P3 §4)

/// 정규화 바운딩 박스(0..1)를 뷰 픽셀 좌표로 변환.
///
/// - Parameters:
///   - box: vision.status의 정규화 박스.
///   - viewSize: 실제 뷰 크기 (width×height).
/// - Returns: (origin: CGPoint, size: CGSize) 뷰 좌표계 픽셀.
public struct OverlayRect {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public func overlayRect(from box: VisionBox, viewWidth: Double, viewHeight: Double) -> OverlayRect {
    OverlayRect(
        x: box.x * viewWidth,
        y: box.y * viewHeight,
        width: box.w * viewWidth,
        height: box.h * viewHeight
    )
}

// MARK: - 모드 세그먼트 → pilot.mode 명령 매핑 (SPEC-P3 §5)

/// 직결 FPV 조종 모드 (UI 세그먼트).
public enum DirectPilotUIMode: String, CaseIterable, Sendable {
    case manual = "수동"
    case color  = "색상"
    case face   = "얼굴"

    /// WS 명령 매핑.
    public var pilotMode: PilotMode {
        switch self {
        case .manual: return .manual
        case .color:  return .color
        case .face:   return .face
        }
    }
}

/// UI 모드 세그먼트 → `pilot.mode` 페이로드 변환 (순수 함수).
public func pilotModePayload(for uiMode: DirectPilotUIMode) -> PilotModePayload {
    PilotModePayload(mode: uiMode.pilotMode)
}

// MARK: - vision.status 배지 텍스트 (SPEC-P3 §4)

/// 비전 상태 → UI 배지 텍스트 (순수 함수).
public func visionBadgeText(for state: VisionState) -> String {
    switch state {
    case .lock:    return "락"
    case .search:  return "탐색"
    case .lost:    return "상실"
    case .stopped: return "정지"
    }
}

/// 비전 상태 → 배지 색상 (danger/warning/success/info 매핑).
public enum VisionBadgeColor: Sendable {
    case success   // lock
    case warning   // search
    case danger    // lost
    case neutral   // stopped
}

public func visionBadgeColor(for state: VisionState) -> VisionBadgeColor {
    switch state {
    case .lock:    return .success
    case .search:  return .warning
    case .lost:    return .danger
    case .stopped: return .neutral
    }
}

// MARK: - 조이스틱 터치 시 수동 전환 시퀀스 (SPEC-P3 §5)

/// 조이스틱 터치 이벤트 처리 결과.
public struct JoystickTouchResult: Sendable, Equatable {
    /// WS로 보낼 pilot.mode(manual) 페이로드.
    public let modePayload: PilotModePayload
    /// UI 낙관적 표시 메시지.
    public let optimisticMessage: String

    public init(modePayload: PilotModePayload, optimisticMessage: String) {
        self.modePayload = modePayload
        self.optimisticMessage = optimisticMessage
    }
}

/// 조이스틱 터치 → 수동 전환 요청 빌드 (순수 함수, SPEC-P3 §5).
public func joystickTouchResult() -> JoystickTouchResult {
    JoystickTouchResult(
        modePayload: PilotModePayload(mode: .manual),
        optimisticMessage: "수동 전환 중…"
    )
}

// MARK: - 직결 연결 상태 (SPEC-P3 §1 수정)

/// 직결 FPV 화면의 WebSocket 연결 상태.
///
/// 비유: 스마트폰으로 집 인터폰을 누르는 것처럼 — 연결 중/연결됨/재시도 중을 UI 배지로
/// 표시해 사용자가 현재 상태를 한눈에 알 수 있게 한다.
public enum DirectConnectionStatus: Equatable, Sendable {
    /// 연결 시도 전 초기 상태.
    case idle
    /// 핸드셰이크 진행 중.
    case connecting
    /// WebSocket 세션 확립 완료.
    case connected
    /// 연결 실패/끊김 후 재시도 대기 중.
    case retrying(attempt: Int)
}
