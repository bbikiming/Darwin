import XCTest
@testable import DarwinForgeUI

/// LLM 이 돌려준 `CommandPlan` 의 승인 게이트 — 모델이 `needs_confirmation:false`
/// 라고 답해도 모터를 움직이는 도구는 사람 승인을 거쳐야 한다.
final class CommandPlanApprovalGateTests: XCTestCase {

    func testMotorToolsRequireApprovalEvenWhenModelSaysNo() {
        for tool in ForgeTool.allCases where tool.movesMotors {
            let plan = CommandPlan(tool: tool, speak: "", needs_confirmation: false)
            XCTAssertTrue(plan.requiresHumanApproval, "\(tool) 는 승인 없이 실행되면 안 됨")
        }
    }

    func testWakeUpWithoutConfirmationIsGated() {
        let plan = CommandPlan(tool: .wake_up, speak: "깨울게요", needs_confirmation: false)
        XCTAssertTrue(plan.requiresHumanApproval)
    }

    func testEmergencyStopStaysImmediate() {
        let plan = CommandPlan(tool: .emergency_stop, speak: "정지", needs_confirmation: false)
        XCTAssertFalse(plan.requiresHumanApproval, "긴급정지는 승인 대기 없이 즉시 실행")
    }

    func testReadOnlyToolsStayImmediate() {
        for tool in ForgeTool.allCases where !tool.movesMotors {
            let plan = CommandPlan(tool: tool, speak: "", needs_confirmation: false)
            XCTAssertFalse(plan.requiresHumanApproval, "\(tool)")
        }
    }

    func testModelRequestedConfirmationIsHonoured() {
        let plan = CommandPlan(tool: .scan, speak: "", needs_confirmation: true)
        XCTAssertTrue(plan.requiresHumanApproval)
    }
}
