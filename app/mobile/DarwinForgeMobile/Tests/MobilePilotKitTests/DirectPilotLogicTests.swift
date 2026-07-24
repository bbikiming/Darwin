import XCTest
@testable import MobilePilotKit

// MARK: - SPEC-P3 §6: 순수 로직 유닛테스트
// overlayRect, isCamHealthy, visionBadgeText, pilotModePayload, joystickTouchResult

final class DirectPilotLogicTests: XCTestCase {

    // MARK: - 오버레이 좌표 변환

    func test_overlayRect_scales_to_view() {
        let box = VisionBox(x: 0.25, y: 0.5, w: 0.4, h: 0.3)
        let rect = overlayRect(from: box, viewWidth: 400, viewHeight: 300)
        XCTAssertEqual(rect.x,      100, accuracy: 1e-9)   // 0.25 × 400
        XCTAssertEqual(rect.y,      150, accuracy: 1e-9)   // 0.5  × 300
        XCTAssertEqual(rect.width,  160, accuracy: 1e-9)   // 0.4  × 400
        XCTAssertEqual(rect.height,  90, accuracy: 1e-9)   // 0.3  × 300
    }

    func test_overlayRect_full_frame() {
        let box = VisionBox(x: 0, y: 0, w: 1, h: 1)
        let rect = overlayRect(from: box, viewWidth: 320, viewHeight: 240)
        XCTAssertEqual(rect.x, 0)
        XCTAssertEqual(rect.y, 0)
        XCTAssertEqual(rect.width,  320)
        XCTAssertEqual(rect.height, 240)
    }

    func test_overlayRect_small_view() {
        let box = VisionBox(x: 0.5, y: 0.5, w: 0.1, h: 0.1)
        let rect = overlayRect(from: box, viewWidth: 100, viewHeight: 100)
        XCTAssertEqual(rect.x,  50, accuracy: 1e-9)
        XCTAssertEqual(rect.y,  50, accuracy: 1e-9)
        XCTAssertEqual(rect.width,  10, accuracy: 1e-9)
        XCTAssertEqual(rect.height, 10, accuracy: 1e-9)
    }

    // MARK: - cam.healthy 판정

    func test_camHealthy_fresh_frame() {
        XCTAssertTrue(isCamHealthy(frameAgeSec: 0.5, tel2AgeMs: 100))
    }

    func test_camHealthy_stale_frame_over_threshold() {
        XCTAssertFalse(isCamHealthy(frameAgeSec: 2.0, tel2AgeMs: 100))
    }

    func test_camHealthy_stale_tel2_over_threshold() {
        XCTAssertFalse(isCamHealthy(frameAgeSec: 0.5, tel2AgeMs: 2000))
    }

    func test_camHealthy_both_nil_is_unhealthy() {
        XCTAssertFalse(isCamHealthy(frameAgeSec: nil, tel2AgeMs: nil))
    }

    func test_camHealthy_only_frameAge_healthy() {
        // tel2 없어도 frameAge 정상이면 healthy.
        XCTAssertTrue(isCamHealthy(frameAgeSec: 0.3, tel2AgeMs: nil))
    }

    func test_camHealthy_exactly_at_threshold() {
        // 정확히 1.5s = 경계. 임계 초과(>)이므로 1.5s 는 healthy.
        XCTAssertTrue(isCamHealthy(frameAgeSec: 1.5, tel2AgeMs: nil))
    }

    func test_camHealthy_just_over_threshold() {
        XCTAssertFalse(isCamHealthy(frameAgeSec: 1.501, tel2AgeMs: nil))
    }

    // MARK: - 비전 배지 텍스트

    func test_visionBadge_lock() {
        XCTAssertEqual(visionBadgeText(for: .lock),    "락")
    }

    func test_visionBadge_search() {
        XCTAssertEqual(visionBadgeText(for: .search),  "탐색")
    }

    func test_visionBadge_lost() {
        XCTAssertEqual(visionBadgeText(for: .lost),    "상실")
    }

    func test_visionBadge_stopped() {
        XCTAssertEqual(visionBadgeText(for: .stopped), "정지")
    }

    // MARK: - 모드 세그먼트 → pilot.mode 매핑

    func test_pilotModePayload_manual() {
        let p = pilotModePayload(for: .manual)
        XCTAssertEqual(p.mode, .manual)
    }

    func test_pilotModePayload_color() {
        let p = pilotModePayload(for: .color)
        XCTAssertEqual(p.mode, .color)
    }

    func test_pilotModePayload_face() {
        let p = pilotModePayload(for: .face)
        XCTAssertEqual(p.mode, .face)
    }

    // MARK: - 조이스틱 터치 → 수동 전환 결과

    func test_joystickTouch_returns_manual_mode() {
        let result = joystickTouchResult()
        XCTAssertEqual(result.modePayload.mode, .manual)
    }

    func test_joystickTouch_has_optimistic_message() {
        let result = joystickTouchResult()
        XCTAssertFalse(result.optimisticMessage.isEmpty)
    }
}
