import XCTest
import ForgeCore
@testable import DarwinForgeUI

/// `ConnectionHealthStore` 의 시간 의존 판정을 수동 clock 으로 경계까지 검증.
///
/// 종전 테스트는 "6 초 전 날짜" 를 손으로 넣어 임계를 한 점에서만 확인했다. 실제 흐름
/// (성공 기록 → 시간이 흐름 → stale) 과 경계(정확히 5.0 초 / 30.0 초)는 실제로
/// 기다리지 않고는 볼 수 없었다. IMU stale/unavailable 은 WalkLab preflight 가 보행
/// 시작을 막는 근거라 경계가 한쪽으로 밀리면 안 된다.
@MainActor
final class ConnectionHealthStoreClockTests: XCTestCase {

    private struct DummyError: Error {}

    private let sample = ImuRaw(
        gyroX: 512, gyroY: 512, gyroZ: 512,
        accelX: 512, accelY: 512, accelZ: 768,
        rollDeg: 0, pitchDeg: 0)

    // MARK: - 타임스탬프 기본값이 주입한 clock 에서 온다

    func testTimestamps_기본값은_주입한_clock의_now() {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let clock = ManualForgeClock(now: start)
        let store = ConnectionHealthStore(clock: clock)

        store.recordConnected(rttMs: 3.0)
        XCTAssertEqual(store.connectedAt, start)
        XCTAssertEqual(store.lastSuccessAt, start)

        clock.advance(by: 1.5)
        store.recordSuccess(rttMs: 2.0)
        XCTAssertEqual(store.lastSuccessAt, start.addingTimeInterval(1.5))
        XCTAssertEqual(store.connectedAt, start, "connectedAt 은 연결 시점에 고정")

        clock.advance(by: 0.5)
        store.recordImuSuccess(raw: sample)
        XCTAssertEqual(store.lastImuSuccessAt, start.addingTimeInterval(2.0))

        clock.advance(by: 0.25)
        store.updateFsr(left: nil, right: nil)
        XCTAssertNil(store.lastFsrSuccessAt, "양쪽 다 nil 이면 성공 시각을 찍지 않는다")
    }

    func testTimestamps_명시한_at이_clock보다_우선() {
        let clock = ManualForgeClock(now: Date(timeIntervalSince1970: 2_000_000_000))
        let store = ConnectionHealthStore(clock: clock)
        let explicit = Date(timeIntervalSince1970: 1_000)
        store.recordImuSuccess(raw: sample, at: explicit)
        XCTAssertEqual(store.lastImuSuccessAt, explicit)
    }

    // MARK: - isImuStale 경계 (5 초 초과)

    func testIsImuStale_정확히_5초는_아직_아니고_넘기면_stale() {
        let clock = ManualForgeClock()
        let store = ConnectionHealthStore(clock: clock)
        store.recordImuSuccess(raw: sample)
        XCTAssertFalse(store.isImuStale, "방금 성공")

        clock.advance(by: 4.0)
        XCTAssertFalse(store.isImuStale, "4 초")

        clock.advance(by: 1.0)
        XCTAssertFalse(store.isImuStale, "정확히 5.0 초 — 임계는 '초과'")

        clock.advance(by: 0.5)
        XCTAssertTrue(store.isImuStale, "5.5 초 → stale")

        // 다시 성공하면 즉시 회복하고, 그 시점부터 다시 5 초를 센다.
        store.recordImuSuccess(raw: sample)
        XCTAssertFalse(store.isImuStale)
        clock.advance(by: 4.5)
        XCTAssertFalse(store.isImuStale, "회복 후 4.5 초")
        clock.advance(by: 1.0)
        XCTAssertTrue(store.isImuStale, "회복 후 5.5 초")
    }

    // MARK: - isImuUnavailable 경계 (3 회 연속 실패 AND 30 초 초과)

    func testIsImuUnavailable_성공이력이_있으면_30초를_넘겨야_한다() {
        let clock = ManualForgeClock()
        let store = ConnectionHealthStore(clock: clock)
        store.recordImuSuccess(raw: sample)

        for _ in 0..<3 { store.recordImuFailure(error: DummyError()) }
        XCTAssertFalse(store.isImuUnavailable, "3 회 실패했지만 마지막 성공이 방금")

        clock.advance(by: 30.0)
        XCTAssertFalse(store.isImuUnavailable, "정확히 30.0 초 — 임계는 '초과'")
        XCTAssertTrue(store.isImuStale, "그 사이 stale 은 이미 성립")

        clock.advance(by: 0.5)
        XCTAssertTrue(store.isImuUnavailable, "30.5 초 + 3 회 연속 실패")
    }

    func testIsImuUnavailable_시간만_지나고_실패가_3회_미만이면_아니다() {
        let clock = ManualForgeClock()
        let store = ConnectionHealthStore(clock: clock)
        store.recordImuSuccess(raw: sample)
        store.recordImuFailure(error: DummyError())
        store.recordImuFailure(error: DummyError())

        clock.advance(by: 3600)
        XCTAssertFalse(store.isImuUnavailable, "실패 2 회 — 시간이 아무리 흘러도 unavailable 아님")
        XCTAssertTrue(store.isImuStale)
    }

    func testIsImuUnavailable_성공으로_실패카운터가_끊기면_회복() {
        let clock = ManualForgeClock()
        let store = ConnectionHealthStore(clock: clock)
        store.recordImuSuccess(raw: sample)
        for _ in 0..<3 { store.recordImuFailure(error: DummyError()) }
        clock.advance(by: 31)
        XCTAssertTrue(store.isImuUnavailable)

        store.recordImuSuccess(raw: sample)
        XCTAssertFalse(store.isImuUnavailable)
        XCTAssertFalse(store.isImuStale)
    }

    // MARK: - 기본 생성자는 실제 시간

    func testDefaultInit_실제_시간을_쓴다() {
        let store = ConnectionHealthStore()
        let before = Date()
        store.recordImuSuccess(raw: sample)
        let after = Date()
        let stamped = try? XCTUnwrap(store.lastImuSuccessAt)
        XCTAssertNotNil(stamped)
        if let stamped {
            XCTAssertGreaterThanOrEqual(stamped, before)
            XCTAssertLessThanOrEqual(stamped, after)
        }
    }
}
