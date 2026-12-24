import XCTest
@testable import DarwinForgeUI

final class AdaptiveTickLoopTests: XCTestCase {
    func testSlowsAfterHalfASecondOfQuietAndSpeedsUpOnWork() {
        var quiet = true
        var ticks = 0
        let loop = AdaptiveTickLoop(isQuiet: { quiet }, tick: { ticks += 1 })
        loop.start()
        XCTAssertTrue(loop.isFast)

        for _ in 0..<(AdaptiveTickLoop.quietTicksBeforeSlowing - 1) { loop.fire() }
        XCTAssertTrue(loop.isFast, "아직 0.5초가 안 됐다")
        loop.fire()
        XCTAssertFalse(loop.isFast, "조용하면 늦춘다")
        XCTAssertEqual(ticks, AdaptiveTickLoop.quietTicksBeforeSlowing, "늦춰도 tick 은 계속 불린다")

        // 깨우기를 빠뜨린 경로라도, 느린 tick 이 할 일을 보면 스스로 빨라진다.
        quiet = false
        loop.fire()
        XCTAssertTrue(loop.isFast)
    }

    func testWakeIsImmediateAndBriefPausesDoNotSlow() {
        var quiet = true
        let loop = AdaptiveTickLoop(isQuiet: { quiet }, tick: {})
        loop.start()
        for _ in 0..<AdaptiveTickLoop.quietTicksBeforeSlowing { loop.fire() }
        XCTAssertFalse(loop.isFast)
        loop.wake()
        XCTAssertTrue(loop.isFast, "입력이 오면 바로 60 Hz")

        // 잠깐 멎었다 이어지면 조용한 횟수를 처음부터 다시 센다.
        for _ in 0..<20 { loop.fire() }
        quiet = false
        loop.fire()
        quiet = true
        for _ in 0..<20 { loop.fire() }
        XCTAssertTrue(loop.isFast)
    }

    func testViewportStartsFastAndSettlesToSlowWhenIdle() {
        let view = InteractiveSceneView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        // 처음 자동 맞춤·전환이 끝날 때까지 돌린다.
        for _ in 0..<600 { view.tickLoop.fire() }
        XCTAssertTrue(view.isFullyIdle)
        XCTAssertFalse(view.tickLoop.isFast)
        view.setFrameSize(NSSize(width: 900, height: 300))
        XCTAssertTrue(view.tickLoop.isFast, "창 크기가 바뀌면 바로 깨어난다")
    }
}
