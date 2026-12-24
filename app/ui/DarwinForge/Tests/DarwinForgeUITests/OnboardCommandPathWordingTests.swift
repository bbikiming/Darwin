import XCTest
import ForgeCore
@testable import DarwinForgeUI

/// 텔레메트리가 끊겨 연결 모드가 `.offline` 이어도, 온보드 보행 명령이 나갈 수 있으면
/// "드라이런 — 명령이 전송되지 않아요" 라고 쓰지 않는다 (2026-12 통합 리뷰 수정).
@MainActor
final class OnboardCommandPathWordingTests: XCTestCase {

    func testResolveKeepsDryRunWordingOnlyWhenNoCommandPathIsOpen() {
        XCTAssertEqual(NoBusState.resolve(mode: .offline, onboardCommandPathOpen: false), .notConnected)
        XCTAssertEqual(NoBusState.resolve(mode: .offline, onboardCommandPathOpen: true), .onboardWalk)
        XCTAssertEqual(NoBusState.resolve(mode: .walk, onboardCommandPathOpen: false), .onboardWalk)
        XCTAssertEqual(NoBusState.resolve(mode: .jointEdit, onboardCommandPathOpen: false), .onboardWalk)
    }

    func testBadgeModeIsNotSimulationWhileOnboardCommandsCanGoOut() {
        typealias Mode = IntentDispatcher.Mode
        XCTAssertEqual(Mode.from(.offline), .simulation)
        XCTAssertEqual(Mode.from(.offline, onboardCommandPathOpen: true), .onboardWalk)
        XCTAssertEqual(Mode.from(.jointEdit, onboardCommandPathOpen: true), .hardware)
    }

    /// 명령 경로는 사용자가 둘 다 켰을 때만 열린다 — 기본값(둘 다 꺼짐)에서는 드라이런이다.
    func testStoreDerivesTheCommandPathFromEngineAndBrokering() {
        let store = ConnectionStore(harness: RecordingHarness())
        let session = WalkLabSession()
        session.store = store
        store.walkSession = session
        XCTAssertFalse(store.onboardCommandPathOpen)
        XCTAssertEqual(store.noBusState, .notConnected)

        session.walkingEngine = .robotisOnboard
        XCTAssertFalse(store.onboardCommandPathOpen, "브로커링이 꺼져 있으면 명령이 나갈 길이 없다")

        session.autoOnboardBrokering = true
        XCTAssertTrue(store.onboardCommandPathOpen)
        XCTAssertEqual(store.currentMode, .offline, "텔레메트리는 여전히 없다")
        XCTAssertEqual(store.noBusState, .onboardWalk)
    }

    /// 엔진 · 브로커링 토글만으로도 배지가 바뀐다 (연결 모드는 그대로인데).
    func testDispatcherBadgeFollowsEngineAndBrokeringToggles() {
        let store = ConnectionStore(harness: RecordingHarness())
        let session = WalkLabSession()
        session.store = store
        store.walkSession = session
        let dispatcher = IntentDispatcher(harness: RecordingHarness())
        dispatcher.followConnectionMode(of: store)
        XCTAssertEqual(dispatcher.mode, .simulation)

        session.walkingEngine = .robotisOnboard
        session.autoOnboardBrokering = true
        XCTAssertEqual(dispatcher.mode, .onboardWalk)

        session.autoOnboardBrokering = false
        XCTAssertEqual(dispatcher.mode, .simulation)
    }
}
