import Foundation

// MARK: - relay v1.1 신규 메시지 타입 (SPEC-P3 §2)

// MARK: walklab.channel

/// 서버→폰, hello 직후 1회 송신. 직결 UDP 세션 파라미터 전달.
public struct WalklabChannelPayload: Codable, Sendable, Equatable {
    /// 16자 영숫자 UDP 인증 토큰.
    public let token: String
    /// 로봇 호스트 (IP 또는 hostname).
    public let robotHost: String
    /// DFCMD UDP 포트 (기본 17374).
    public let cmdPort: Int
    /// E-STOP UDP 포트 (기본 17372).
    public let estopPort: Int
    /// seq 네임스페이스 — "odd" 이면 폰은 홀수 seq 만 사용.
    public let seqNamespace: String
    /// MJPEG FPV 스트림 URL.
    public let mjpegUrl: String
    /// walk 라인 방언 — "v2".
    public let dialect: String

    public init(token: String, robotHost: String, cmdPort: Int, estopPort: Int,
                seqNamespace: String, mjpegUrl: String, dialect: String) {
        self.token = token
        self.robotHost = robotHost
        self.cmdPort = cmdPort
        self.estopPort = estopPort
        self.seqNamespace = seqNamespace
        self.mjpegUrl = mjpegUrl
        self.dialect = dialect
    }
}

// MARK: pilot.mode

/// 폰→서버 모드 전환 요청.
public enum PilotMode: String, Codable, Sendable, CaseIterable {
    case manual
    case color
    case face
}

public struct PilotModePayload: Codable, Sendable, Equatable {
    public let mode: PilotMode
    public init(mode: PilotMode) { self.mode = mode }
}

// MARK: mode.changed

/// 서버→폰 모드 확정 이벤트.
public enum ModeWriter: String, Codable, Sendable {
    case phone
    case vision
}

public enum ModeChangeReason: String, Codable, Sendable {
    case userRequest
    case joystickOverride
    case sessionDrop
    case failsafe
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ModeChangeReason(rawValue: raw) ?? .unknown
    }
}

public struct ModeChangedPayload: Codable, Sendable, Equatable {
    public let mode: PilotMode
    public let writer: ModeWriter
    public let reason: ModeChangeReason

    public init(mode: PilotMode, writer: ModeWriter, reason: ModeChangeReason) {
        self.mode = mode
        self.writer = writer
        self.reason = reason
    }
}

// MARK: vision.status

/// 서버→폰 10Hz 비전 상태 브로드캐스트.
public enum VisionState: String, Codable, Sendable {
    case search
    case lock
    case lost
    case stopped
}

/// 정규화 바운딩 박스 (0..1).
public struct VisionBox: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let w: Double
    public let h: Double

    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }
}

public struct VisionStatusPayload: Codable, Sendable, Equatable {
    public let mode: PilotMode
    public let state: VisionState
    /// null 이면 검출 없음.
    public let box: VisionBox?
    public let conf: Double?
    public let sizeNorm: Double?
    public let frameAgeMs: Double?
    public let detFps: Double?

    public init(mode: PilotMode, state: VisionState, box: VisionBox? = nil,
                conf: Double? = nil, sizeNorm: Double? = nil,
                frameAgeMs: Double? = nil, detFps: Double? = nil) {
        self.mode = mode
        self.state = state
        self.box = box
        self.conf = conf
        self.sizeNorm = sizeNorm
        self.frameAgeMs = frameAgeMs
        self.detFps = detFps
    }
}

// MARK: telemetry.tel2

/// 서버→폰 ≤15Hz 원시 텔레메트리.
public struct TelemetryTel2Payload: Codable, Sendable, Equatable {
    public let fields: [String: Double]
    public let raw: String
    public let ageMs: Double

    public init(fields: [String: Double], raw: String, ageMs: Double) {
        self.fields = fields
        self.raw = raw
        self.ageMs = ageMs
    }
}

// MARK: - 직결 모드 RelayEndpoint 프로파일 (SPEC-P3 §1)

public extension RelayEndpoint {
    /// 직결 기본 호스트 상수.
    static let robotDirectDefaultHost = "darwin-m2.local"
    /// 직결 기본 포트 (df-station).
    static let robotDirectDefaultPort = 17370

    /// Mac 릴레이 경유 프로파일 (기존).
    static func macRelay(host: String, port: Int, pairingCode: String) -> RelayEndpoint {
        RelayEndpoint(host: host, port: port, pairingCode: pairingCode)
    }

    /// 로봇 직결 프로파일 (SPEC-P3).
    static func robotDirect(
        host: String = robotDirectDefaultHost,
        port: Int = robotDirectDefaultPort,
        pairingCode: String = ""
    ) -> RelayEndpoint {
        RelayEndpoint(host: host, port: port, pairingCode: pairingCode)
    }
}

// MARK: - 확장 RejectionReason (SPEC-P3 §2)
//
// useUdpHotpath, sessionBusy, visionUnavailable, notArmed, estopLatched, badRequest
// 는 기존 RejectionReason 의 forward-compat unknown fallback 으로 자동 처리 가능하나
// SPEC 에서 명시 등록을 요구 — 기존 파일 diff 최소화를 위해 여기서 extension 으로 정의.
// (실제 enum case 추가는 MobileRelayModels.swift 에서만 가능 — 해당 파일 수정.)
// → MobileRelayModels.swift 에 case 를 추가함 (최소 diff).

// MARK: - v1.1 InboundMessage 케이스 및 디코더 (SPEC-P3 §2)

/// relay v1.1 메시지 타입 상수.
public enum DirectEventType: String, Sendable {
    case walklabChannel = "walklab.channel"
    case pilotMode      = "pilot.mode"
    case modeChanged    = "mode.changed"
    case visionStatus   = "vision.status"
    case telemetryTel2  = "telemetry.tel2"
}
