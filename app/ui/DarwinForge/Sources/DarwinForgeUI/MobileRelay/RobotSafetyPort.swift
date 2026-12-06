import Foundation

/// Narrow port that the MobileRelayServer uses to talk to the rest of the
/// macOS app. Real production wiring forwards these calls into
/// `ConnectionStore` / `TeleopChannel` / `WalkLabOnboardBridge`; the test
/// suite uses an in-memory mock so the relay can be exercised without
/// touching the robot or the SwiftUI app state.
///
/// All methods are async and may suspend (network I/O, robot ACK round-trip).
public protocol RobotSafetyPort: AnyObject, Sendable {

    /// Snapshot the current telemetry that the relay should broadcast.
    func snapshot() async -> TelemetryStatePayload

    /// Execute the ARM sequence. Returns ack latency on success, throws on
    /// failure. Implementations are expected to publish `arming.progress`
    /// via the supplied callback.
    func arm(cradleConfirmed: Bool,
             operator: String,
             progress: @Sendable @escaping (String, Double) async -> Void) async throws -> Int

    /// E-stop 래치를 풀고 로봇을 다시 구동 상태로 올린다 (`pilot.recover` 전용).
    ///
    /// `arm` 은 래치가 걸린 동안 `estopLatched` 로 거부해야 하고, 래치 해제는 오직
    /// 이 메서드로만 한다. 구현체는 **릴레이가 건 E-stop 이 아니면**
    /// `estopLocalRecoveryRequired` 로 거부해야 한다 — Mac 조작자가 누른 E-stop 을
    /// 네트워크 너머에서 풀 수 없게 하기 위함.
    func recover(cradleConfirmed: Bool,
                 operator: String,
                 progress: @Sendable @escaping (String, Double) async -> Void) async throws -> Int

    /// Drop torque + bus and return latency. Should be idempotent.
    func disarm(reason: String) async throws -> Int

    /// Emergency stop. Should call the existing
    /// `ConnectionStore.emergencyStop()` immediately. Returns the round-trip
    /// latency once the safety chain is verified to have shut torque off.
    func emergencyStop(reason: String) async throws -> Int

    /// Execute a single motion slot. Caller has already validated the slot
    /// belongs to the MVP safe list. Returns ack latency.
    func runMotion(slot: Int, label: String, confirmRisk: Bool) async throws -> Int

    /// Send a walk command (preset already mapped). Returns ack latency.
    /// `enabled=false` should map to a stop (X/Y/A move amplitude = 0).
    func sendWalk(payload: WalkPayload) async throws -> (latencyMs: Int, robotAckId: String?)

    /// Send a stop command. Returns ack latency.
    func sendStop(reason: String) async throws -> Int

    /// Apply head pan/tilt (deg) + tracking flag. Returns ack latency.
    /// Implementations may safely no-op if the robot has no head servos
    /// (return latency=0).
    func setHead(payload: HeadPayload) async throws -> Int

    /// **볼 트래킹 (2026-06-02)** — 로봇 온보드 자동 헤드 추적 on/off.
    /// Production wiring 은 `WalkLabSession.ballTrackingEnabled` 를 set → OnboardBridge 가
    /// serializedLine 13번째 필드로 전달. Returns ack latency (no-op 시 0).
    func setBallTracking(payload: BallTrackPayload) async throws -> Int
}

public extension RobotSafetyPort {
    // 복구를 구현하지 않은 어댑터는 원격 복구를 거부한다 (fail-closed).
    func recover(cradleConfirmed: Bool,
                 operator: String,
                 progress: @Sendable @escaping (String, Double) async -> Void) async throws -> Int {
        throw RelayServerError.rejected("estopLocalRecoveryRequired")
    }
    // Default no-op so existing tests/adapters without head support compile.
    func setHead(payload: HeadPayload) async throws -> Int { return 0 }
    // Default no-op so existing adapters without ball-tracking support compile.
    func setBallTracking(payload: BallTrackPayload) async throws -> Int { return 0 }
}

// MARK: - In-memory mock for tests

public final class InMemorySafetyPort: RobotSafetyPort, @unchecked Sendable {

    public enum Behavior: Sendable {
        case armed
        case rejectNotArmed
        case rejectBusBusy
        case ackTimeout
    }

    private let lock = NSLock()
    private var armed = false
    /// 현재 estopped 상태를 릴레이(`emergencyStop`)가 만들었는가.
    private var estopRemoteRecoverable = false
    private var busy = false
    private var robot: RobotState = .connected
    private var endpoint: String? = "tcp://192.168.123.1:5530"
    public var latencyMs: Int = 40
    public var behavior: Behavior = .armed

    public init() {}

    public func setRobotState(_ state: RobotState) {
        lock.lock()
        robot = state
        // 테스트가 직접 넣은 estopped 는 "Mac 에서 건 E-stop" 으로 본다.
        estopRemoteRecoverable = false
        lock.unlock()
    }

    /// Mac 조작자가 로컬에서 E-stop 을 누른 상황을 흉내낸다 (원격 복구 불가).
    public func simulateLocalEStop() {
        lock.lock()
        armed = false
        robot = .estopped
        estopRemoteRecoverable = false
        lock.unlock()
    }

    public func snapshot() async -> TelemetryStatePayload {
        lock.lock(); defer { lock.unlock() }
        let safety: SafetyTag = armed ? .ready : (robot == .estopped ? .estopped : .ready)
        let ui: PilotUIStateTag = {
            switch robot {
            case .estopped: return .estopped
            case .busBusy: return .robotConnectedLocked
            case .stale: return .staleStop
            case .disconnected: return .macConnectedNoRobot
            case .sim: return .macConnectedNoRobot
            case .connected: return armed ? .armedReady : .robotConnectedLocked
            }
        }()
        return TelemetryStatePayload(
            mac: .connected, robot: robot, endpoint: endpoint,
            armed: armed, dxlPower: armed,
            batteryV: 11.7, maxTempC: 41,
            latencyMs: latencyMs, lastAckAgeMs: nil,
            safety: safety, uiState: ui)
    }

    public func arm(cradleConfirmed: Bool,
                    operator: String,
                    progress: @Sendable @escaping (String, Double) async -> Void) async throws -> Int {
        guard cradleConfirmed else { throw RelayServerError.rejected("cradleRequired") }
        lock.lock(); let latched = (robot == .estopped); lock.unlock()
        guard !latched else { throw RelayServerError.rejected("estopLatched") }
        await progress("checkingChecklist", 0.1)
        await progress("enablingPower", 0.4)
        await progress("engagingTorque", 0.7)
        await progress("walkReadyPose", 0.9)
        lock.lock(); armed = true; lock.unlock()
        await progress("armed", 1.0)
        return latencyMs
    }

    public func recover(cradleConfirmed: Bool,
                        operator: String,
                        progress: @Sendable @escaping (String, Double) async -> Void) async throws -> Int {
        guard cradleConfirmed else { throw RelayServerError.rejected("cradleRequired") }
        lock.lock()
        let latched = (robot == .estopped)
        let recoverable = estopRemoteRecoverable
        lock.unlock()
        guard latched else { throw RelayServerError.rejected("estopNotActive") }
        guard recoverable else { throw RelayServerError.rejected("estopLocalRecoveryRequired") }
        await progress("checkingChecklist", 0.1)
        await progress("enablingPower", 0.4)
        await progress("engagingTorque", 0.7)
        await progress("walkReadyPose", 0.9)
        lock.lock()
        robot = .connected
        estopRemoteRecoverable = false
        armed = true
        lock.unlock()
        await progress("armed", 1.0)
        return latencyMs
    }

    public func disarm(reason: String) async throws -> Int {
        lock.lock(); armed = false; lock.unlock()
        return latencyMs
    }

    public func emergencyStop(reason: String) async throws -> Int {
        lock.lock()
        armed = false
        // 이미 걸려 있던 래치의 소유권은 가져가지 않는다.
        if robot != .estopped { estopRemoteRecoverable = true }
        robot = .estopped
        lock.unlock()
        return latencyMs
    }

    public func runMotion(slot: Int, label: String, confirmRisk: Bool) async throws -> Int {
        guard armed else { throw RelayServerError.rejected("notArmed") }
        return latencyMs
    }

    public func sendWalk(payload: WalkPayload) async throws -> (latencyMs: Int, robotAckId: String?) {
        guard armed else { throw RelayServerError.rejected("notArmed") }
        return (latencyMs, "mock-ack-\(payload.preset.rawValue)")
    }

    public func sendStop(reason: String) async throws -> Int {
        return latencyMs
    }

    /// **볼 트래킹 (2026-06-02)** — 테스트가 enabled 인자 도달을 검증할 수 있게 기록.
    public private(set) var ballTrackingCalls: [Bool] = []
    public func setBallTracking(payload: BallTrackPayload) async throws -> Int {
        lock.lock(); ballTrackingCalls.append(payload.enabled); lock.unlock()
        return latencyMs
    }
}

public enum RelayServerError: Error, Sendable, Equatable {
    case rejected(String)
    case failed(String)
}
