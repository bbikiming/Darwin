import XCTest
import ForgeCore
@testable import DarwinForgeUI

/// `ConnectionStore.emergencyStopRemoteRecoverable` — 누가 E-stop 을 걸었는지에 따라
/// 원격(모바일 릴레이) 복구를 허용할지 판정한다. 기본은 불허(fail-closed).
@MainActor
final class EStopRecoveryOwnershipTests: XCTestCase {

    private func makeStore(withBus: Bool = true) -> ConnectionStore {
        let store = ConnectionStore(harness: RecordingHarness())
        if withBus { store.bus = MockBus() }
        return store
    }

    func testLocalEStopIsNotRemotelyRecoverable() {
        let store = makeStore()
        store.emergencyStop()
        XCTAssertTrue(store.emergencyStopActive)
        XCTAssertFalse(store.emergencyStopRemoteRecoverable)
    }

    func testRelayEStopIsRemotelyRecoverable() {
        let store = makeStore()
        store.emergencyStop(origin: .mobileRelay)
        XCTAssertTrue(store.emergencyStopActive)
        XCTAssertTrue(store.emergencyStopRemoteRecoverable)
    }

    func testLocalPressAfterRelayEStopRevokesRemoteRecovery() {
        let store = makeStore()
        store.emergencyStop(origin: .mobileRelay)
        store.emergencyStop()   // Mac 조작자가 한 번 더 누름
        XCTAssertTrue(store.emergencyStopActive)
        XCTAssertFalse(store.emergencyStopRemoteRecoverable,
                       "Mac 에서 누른 뒤에는 Mac 에서만 풀 수 있어야 함")
    }

    func testRelayCannotTakeOwnershipOfExistingLocalLatch() {
        let store = makeStore()
        store.emergencyStop()
        store.emergencyStop(origin: .mobileRelay)
        XCTAssertFalse(store.emergencyStopRemoteRecoverable)
    }

    func testOwnershipClearsWhenLatchClears() {
        let store = makeStore()
        store.emergencyStop(origin: .mobileRelay)
        store._setEmergencyStopActive(false)
        XCTAssertFalse(store.emergencyStopRemoteRecoverable)
        // 출처 불명으로 다시 걸린 래치는 원격 복구 불가.
        store._setEmergencyStopActive(true)
        XCTAssertFalse(store.emergencyStopRemoteRecoverable)
    }

    func testNoLatchMeansNoOwnership() {
        let store = makeStore(withBus: false)
        store.emergencyStop(origin: .mobileRelay)
        if !store.emergencyStopActive {
            XCTAssertFalse(store.emergencyStopRemoteRecoverable)
        }
    }
}
