import XCTest
@testable import ForgeCore

/// `ForgeClock` (실제·수동) 과 `SplitMix64` 의 계약 검증.
///
/// 수동 clock 은 이후 채택처(주기 루프·타임아웃)의 테스트 기반이 되므로,
/// "advance 전에는 깨어나지 않는다 / 만료 순서대로 깨어난다 / 취소가 전파된다" 를 여기서 고정한다.
final class ForgeClockTests: XCTestCase {

    // MARK: - SystemForgeClock

    func testSystemClock_monotonicSeconds는_줄어들지_않는다() {
        let clock = SystemForgeClock()
        let a = clock.monotonicSeconds
        let b = clock.monotonicSeconds
        XCTAssertGreaterThanOrEqual(b, a)
    }

    func testSystemClock_now는_실제_벽시계와_가깝다() {
        let clock = SystemForgeClock()
        XCTAssertEqual(clock.now.timeIntervalSince1970, Date().timeIntervalSince1970, accuracy: 1.0)
    }

    func testSystemClock_sleep은_실제로_기다린다() async throws {
        let clock = SystemForgeClock()
        let start = clock.monotonicSeconds
        try await clock.sleep(seconds: 0.02)
        XCTAssertGreaterThanOrEqual(clock.monotonicSeconds - start, 0.02)
    }

    func testSystemClock_0이하와_NaN_sleep은_즉시_반환() async throws {
        let clock = SystemForgeClock()
        let start = clock.monotonicSeconds
        try await clock.sleep(seconds: 0)
        try await clock.sleep(seconds: -5)
        try await clock.sleep(seconds: .nan)
        XCTAssertLessThan(clock.monotonicSeconds - start, 0.5)
    }

    func testSystemClock_취소된_Task의_sleep은_던진다() async {
        let clock = SystemForgeClock()
        let task = Task { try await clock.sleep(seconds: 30) }
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
    }

    // MARK: - ManualForgeClock: 시각

    func testManualClock_advance_전에는_시간이_흐르지_않는다() {
        let start = Date(timeIntervalSince1970: 1_000)
        let clock = ManualForgeClock(now: start)
        XCTAssertEqual(clock.now, start)
        XCTAssertEqual(clock.monotonicSeconds, 0)

        clock.advance(by: 2.5)
        XCTAssertEqual(clock.now, start.addingTimeInterval(2.5))
        XCTAssertEqual(clock.monotonicSeconds, 2.5)
    }

    func testManualClock_기본_시작시각은_실행마다_같다() {
        XCTAssertEqual(ManualForgeClock().now, ManualForgeClock().now)
    }

    func testManualClock_음수와_NaN_advance는_무시() {
        let clock = ManualForgeClock()
        let before = clock.now
        clock.advance(by: -10)
        clock.advance(by: .nan)
        XCTAssertEqual(clock.now, before)
        XCTAssertEqual(clock.monotonicSeconds, 0)
    }

    // MARK: - ManualForgeClock: sleep

    /// sleeper 가 clock 에 등록될 때까지 양보 — 등록 전에 advance 하면 깨울 대상이 없다.
    private func waitForSleepers(_ clock: ManualForgeClock, count: Int) async {
        while clock.pendingSleeperCount < count { await Task.yield() }
    }

    func testManualClock_sleep은_만료시각을_넘겨_advance될_때만_깨어난다() async throws {
        let clock = ManualForgeClock()
        let woke = Flag()
        let task = Task {
            try await clock.sleep(seconds: 10)
            woke.set()
        }
        await waitForSleepers(clock, count: 1)

        clock.advance(by: 9.999)
        // 깨어났다면 실행될 기회를 충분히 준 뒤에도 여전히 대기 중이어야 한다.
        for _ in 0..<50 { await Task.yield() }
        XCTAssertFalse(woke.isSet, "만료 전에는 깨어나면 안 된다")
        XCTAssertEqual(clock.pendingSleeperCount, 1)

        clock.advance(by: 0.001)
        try await task.value
        XCTAssertTrue(woke.isSet)
        XCTAssertEqual(clock.pendingSleeperCount, 0)
    }

    func testManualClock_가상_1시간_sleep이_실제시간을_쓰지_않는다() async throws {
        let clock = ManualForgeClock()
        let wallStart = ProcessInfo.processInfo.systemUptime
        let task = Task { try await clock.sleep(seconds: 3600) }
        await waitForSleepers(clock, count: 1)
        clock.advance(by: 3600)
        try await task.value
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - wallStart, 2.0)
    }

    func testManualClock_한번의_advance로_만료된_sleeper는_만료순으로_깨어난다() async throws {
        let clock = ManualForgeClock()
        // 등록 순서(3 → 1 → 2 초)와 만료 순서가 다르게 한다.
        var tasks: [Task<Void, Error>] = []
        for (index, seconds) in [3.0, 1.0, 2.0].enumerated() {
            tasks.append(Task { try await clock.sleep(seconds: seconds) })
            await waitForSleepers(clock, count: index + 1)
        }

        // 순서 계약은 advance 의 반환값으로 본다 — 재개된 Task 의 실행 순서는 스케줄러 몫.
        let first = clock.advance(by: 2.0)
        XCTAssertEqual(first, [
            ManualForgeClock.Wake(registration: 2, deadline: 1.0),
            ManualForgeClock.Wake(registration: 3, deadline: 2.0),
        ], "2 초 시점에는 1·2 초 sleeper 만, 만료가 이른 것부터")
        try await tasks[1].value
        try await tasks[2].value
        XCTAssertEqual(clock.pendingSleeperCount, 1)

        let second = clock.advance(by: 1.0)
        XCTAssertEqual(second, [ManualForgeClock.Wake(registration: 1, deadline: 3.0)])
        try await tasks[0].value
        XCTAssertEqual(clock.pendingSleeperCount, 0)
    }

    /// 정렬을 지우면 Dictionary 순회 순서(실행마다 다름)가 그대로 나온다. sleeper 12 개가
    /// 우연히 기대 순서로 나올 확률은 12! 분의 1 이라 이 테스트가 정렬 삭제·역순을 잡는다.
    func testManualClock_깨우는_순서는_만료시각_다음_등록순() async throws {
        let clock = ManualForgeClock()
        // 등록 순서대로의 sleep 길이 — 만료 시각이 겹치는 묶음(1·2·3 초)이 섞여 있다.
        let durations: [TimeInterval] = [3, 1, 2, 2, 1, 3, 1, 2, 3, 3, 2, 1]
        var tasks: [Task<Void, Error>] = []
        for (index, seconds) in durations.enumerated() {
            tasks.append(Task { try await clock.sleep(seconds: seconds) })
            await waitForSleepers(clock, count: index + 1)
        }

        let woken = clock.advance(by: 10)

        let expected = durations.enumerated()
            .map { ManualForgeClock.Wake(registration: UInt64($0.offset + 1), deadline: $0.element) }
            .sorted { ($0.deadline, $0.registration) < ($1.deadline, $1.registration) }
        XCTAssertEqual(woken, expected)
        XCTAssertEqual(woken.map(\.registration), [2, 5, 7, 12, 3, 4, 8, 11, 1, 6, 9, 10],
                       "만료 1 초 묶음 → 2 초 묶음 → 3 초 묶음, 묶음 안에서는 등록순")
        for task in tasks { try await task.value }
        XCTAssertEqual(clock.pendingSleeperCount, 0)
    }

    func testManualClock_advance_반환값은_깨운_것만() {
        let clock = ManualForgeClock()
        XCTAssertEqual(clock.advance(by: 5), [], "sleeper 없음")
        XCTAssertEqual(clock.advance(by: -1), [], "음수는 무시")
        XCTAssertEqual(clock.advance(by: .nan), [], "NaN 은 무시")
    }

    func testManualClock_대기중_취소는_CancellationError_그리고_sleeper_제거() async {
        let clock = ManualForgeClock()
        let task = Task { try await clock.sleep(seconds: 100) }
        await waitForSleepers(clock, count: 1)

        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(clock.pendingSleeperCount, 0, "취소된 sleeper 가 남아 있으면 안 된다")

        // 취소된 뒤의 advance 가 이미 재개된 continuation 을 다시 건드리지 않는다 (이중 resume = crash).
        clock.advance(by: 200)
    }

    func testManualClock_이미_취소된_Task는_등록없이_던진다() async {
        let clock = ManualForgeClock()
        let task = Task {
            // 취소가 확실히 먼저 도착하도록 취소될 때까지 양보.
            while !Task.isCancelled { await Task.yield() }
            try await clock.sleep(seconds: 100)
        }
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(clock.pendingSleeperCount, 0)
    }

    func testManualClock_0이하_sleep은_등록없이_즉시_반환() async throws {
        let clock = ManualForgeClock()
        try await clock.sleep(seconds: 0)
        try await clock.sleep(seconds: -1)
        try await clock.sleep(seconds: .nan)
        XCTAssertEqual(clock.pendingSleeperCount, 0)
    }

    // MARK: - SplitMix64

    func testSplitMix64_기준벡터와_일치() {
        // SplitMix64 공개 기준 구현의 seed 0 / seed 1234567 첫 세 출력.
        var zero = SplitMix64(seed: 0)
        XCTAssertEqual(zero.next(), 0xE220_A839_7B1D_CDAF)
        XCTAssertEqual(zero.next(), 0x6E78_9E6A_A1B9_65F4)
        XCTAssertEqual(zero.next(), 0x06C4_5D18_8009_454F)

        var seeded = SplitMix64(seed: 1_234_567)
        XCTAssertEqual(seeded.next(), 0x599E_D017_FB08_FC85)
        XCTAssertEqual(seeded.next(), 0x2C73_F084_5854_0FA5)
        XCTAssertEqual(seeded.next(), 0x883E_BCE5_A3F2_7C77)
    }

    func testSplitMix64_같은시드_같은수열_다른시드_다른수열() {
        var a = SplitMix64(seed: 42)
        var b = SplitMix64(seed: 42)
        var c = SplitMix64(seed: 43)
        let seqA = (0..<64).map { _ in a.next() }
        let seqB = (0..<64).map { _ in b.next() }
        let seqC = (0..<64).map { _ in c.next() }
        XCTAssertEqual(seqA, seqB)
        XCTAssertNotEqual(seqA, seqC)
    }
}

// MARK: - 테스트 보조 (Task 간 공유 상태)

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
