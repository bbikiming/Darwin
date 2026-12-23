import Foundation

/// 주입 가능한 시간축 — Rust `forge_core::clock::Clock` 의 Swift 짝.
///
/// # 왜 필요한가
///
/// 로직이 `Date()` · `Task.sleep` 을 직접 부르면 "5 초 뒤 stale" 같은 임계 동작을
/// 테스트하려고 실제로 기다리거나 과거 시각을 손으로 끼워 넣어야 한다. 시간을
/// 프로토콜 뒤로 숨기면 같은 코드를 수동 clock 으로 즉시·결정론적으로 돌릴 수 있다
/// (ADR-013 의 `MockClock` 항목).
///
/// # 채택 현황
///
/// 현재 `ConnectionHealthStore` (IMU stale/unavailable 판정) 만 채택했다. 화면 표시용
/// `Date()` 는 대상이 아니고, 임계·타임아웃·주기 로직부터 옮긴다.
public protocol ForgeClock: Sendable {
    /// 벽시계 시각 — 타임스탬프 기록과 경과 시간 비교용.
    var now: Date { get }

    /// 단조 증가 초 (원점 임의). 벽시계 보정(NTP·수동 변경)에 영향받지 않아
    /// 간격 측정에는 `now` 보다 이쪽이 안전하다.
    var monotonicSeconds: TimeInterval { get }

    /// `seconds` 만큼 기다린다. Task 취소 시 `CancellationError` 를 던진다.
    /// 0 이하·NaN 이면 기다리지 않는다.
    func sleep(seconds: TimeInterval) async throws
}

/// 실제 시간 — `Date()` / `ProcessInfo.systemUptime` / `Task.sleep`.
public struct SystemForgeClock: ForgeClock {
    public init() {}

    public var now: Date { Date() }

    public var monotonicSeconds: TimeInterval { ProcessInfo.processInfo.systemUptime }

    public func sleep(seconds: TimeInterval) async throws {
        try Task.checkCancellation()
        // NaN 은 비교가 false 라 여기서 걸러진다.
        guard seconds > 0 else { return }
        // UInt64 나노초 변환 overflow 방지 — 상한 약 31 년.
        let clamped = min(seconds, 1_000_000_000)
        try await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
    }
}

/// 수동 시간 — `advance(by:)` 를 부를 때만 흐른다.
///
/// `sleep` 은 실제로 기다리지 않고, 가상 시각이 깨어날 시점을 지나도록 `advance`
/// 될 때 재개된다. 테스트·헤드리스 스텝 전용이며 실 로봇 경로에 넣지 않는다.
public final class ManualForgeClock: ForgeClock, @unchecked Sendable {
    private struct Sleeper {
        let deadline: TimeInterval
        let continuation: CheckedContinuation<Void, Error>
    }

    // 모든 가변 상태는 `lock` 으로 보호한다 (@unchecked Sendable 의 근거).
    private let lock = NSLock()
    private var wallNow: Date
    private var monotonic: TimeInterval = 0
    private var nextSleeperID: UInt64 = 0
    private var sleepers: [UInt64: Sleeper] = [:]
    /// continuation 등록 전에 취소가 먼저 도착한 sleeper — 등록 시점에 바로 던진다.
    private var cancelledEarly: Set<UInt64> = []

    /// - Parameter now: 시작 벽시계 시각. 기본값은 고정 시각이라 실행마다 같은 타임스탬프가 나온다.
    public init(now: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.wallNow = now
    }

    public var now: Date {
        lock.withLock { wallNow }
    }

    public var monotonicSeconds: TimeInterval {
        lock.withLock { monotonic }
    }

    /// 아직 깨어나지 않은 `sleep` 호출 수 — 테스트가 "sleeper 가 등록될 때까지" 기다릴 때 쓴다.
    public var pendingSleeperCount: Int {
        lock.withLock { sleepers.count }
    }

    /// `advance` 한 번이 깨운 sleeper 하나의 기록.
    public struct Wake: Equatable, Sendable {
        /// 이 clock 에서 몇 번째로 등록된 `sleep` 호출인가 (1 부터).
        public let registration: UInt64
        /// 깨어나기로 한 가상 시각 (`monotonicSeconds` 기준).
        public let deadline: TimeInterval
    }

    /// 가상 시간을 `seconds` 만큼 전진시키고, 그 사이 만료된 sleeper 를 만료 순서대로 깨운다.
    /// 음수·NaN 은 무시한다 (시간은 되돌리지 않는다).
    ///
    /// - Returns: 깨운 sleeper 를 **깨운 순서대로** — 만료 시각이 이른 것 먼저, 같으면 먼저
    ///   등록된 것 먼저. 재개된 Task 들이 실제로 실행되는 순서는 스케줄러 몫이라 밖에서
    ///   관찰할 수 없으므로, 순서 계약은 이 반환값으로 확인한다.
    @discardableResult
    public func advance(by seconds: TimeInterval) -> [Wake] {
        guard seconds > 0 else { return [] }
        let due: [(wake: Wake, sleeper: Sleeper)] = lock.withLock {
            wallNow = wallNow.addingTimeInterval(seconds)
            monotonic += seconds
            let ready = sleepers
                .filter { $0.value.deadline <= monotonic }
                // 만료 시각 → 등록 순서로 정렬해 깨우는 순서를 결정론적으로 만든다
                // (Dictionary 순회 순서는 실행마다 다르다).
                .sorted { ($0.value.deadline, $0.key) < ($1.value.deadline, $1.key) }
            for (id, _) in ready { sleepers.removeValue(forKey: id) }
            return ready.map { (Wake(registration: $0.key, deadline: $0.value.deadline), $0.value) }
        }
        // lock 밖에서 재개 — 재개된 쪽이 곧바로 clock 을 다시 불러도 교착하지 않는다.
        for entry in due { entry.sleeper.continuation.resume() }
        return due.map(\.wake)
    }

    public func sleep(seconds: TimeInterval) async throws {
        try Task.checkCancellation()
        guard seconds > 0 else { return }
        let id = allocateSleeperID()
        defer { forgetEarlyCancel(id) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let alreadyCancelled: Bool = lock.withLock {
                    if cancelledEarly.remove(id) != nil { return true }
                    sleepers[id] = Sleeper(deadline: monotonic + seconds, continuation: continuation)
                    return false
                }
                if alreadyCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let pending: Sleeper? = lock.withLock {
                if let sleeper = sleepers.removeValue(forKey: id) { return sleeper }
                // 아직 등록 전이거나 이미 깨어난 뒤 — 등록 전인 경우를 위해 표시만 남긴다.
                cancelledEarly.insert(id)
                return nil
            }
            pending?.continuation.resume(throwing: CancellationError())
        }
    }

    private func allocateSleeperID() -> UInt64 {
        lock.withLock {
            nextSleeperID &+= 1
            return nextSleeperID
        }
    }

    /// 깨어난 뒤 늦게 도착한 취소가 남긴 표시를 지운다 (집합이 자라지 않게).
    private func forgetEarlyCancel(_ id: UInt64) {
        lock.withLock { _ = cancelledEarly.remove(id) }
    }
}

/// 시드 가능한 난수 생성기 — SplitMix64.
///
/// 같은 시드는 항상 같은 수열을 낸다. 합성 센서 노이즈처럼 "재현 가능한 무작위"
/// 가 필요한 곳에 `SystemRandomNumberGenerator` 대신 넣는다. 암호용이 아니다.
public struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64

    public init(seed: UInt64) {
        self.state = seed
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
