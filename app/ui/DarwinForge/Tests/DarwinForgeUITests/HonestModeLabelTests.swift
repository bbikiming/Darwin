import XCTest
import SwiftUI
import ViewInspector
@testable import DarwinForgeUI

/// A03 — 버스 미연결 상태를 "시뮬레이션" 이라 부르지 않는다.
///
/// 이 상태에서 앱이 하는 일은 (1) 명령을 보내지 않는다 (2) 목표 관절각을 3D 모델에
/// 그린다 — 둘뿐이다. 동역학·접촉·중력 계산이 없는데 "시뮬레이션" 이라고 부르면
/// "시뮬에서 됐으니 실기에서도 된다" 는 잘못된 근거가 된다.
@MainActor
final class HonestModeLabelTests: XCTestCase {

    // MARK: - 연결 모드 배지 (ModeBadge ← KoreanUX.Mode)

    func testModeBadge_드라이런_라벨과_설명() {
        XCTAssertEqual(KoreanUX.Mode.simulation, "드라이런 · 기구학 미리보기")
        XCTAssertFalse(KoreanUX.Mode.simulation.contains("시뮬"))

        let description = KoreanUX.Mode.simulationDescription
        XCTAssertTrue(description.contains("드라이런"))
        XCTAssertTrue(description.contains("전송되지 않"), "명령이 나가지 않는다는 사실")
        XCTAssertTrue(description.contains("기구학 미리보기"), "화면이 무엇인지")
        XCTAssertTrue(description.contains("물리 계산 없이"), "무엇이 아닌지")
        XCTAssertFalse(description.contains("시뮬"), "'시뮬레이션 모드' 라고 부르지 않는다")
    }

    func testModeBadge_버스_미연결_모드에서_드라이런_라벨을_그린다() throws {
        let dispatcher = IntentDispatcher()
        dispatcher.mode = .simulation
        let view = ModeBadge(dispatcher: dispatcher)
        let strings = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertEqual(strings, ["드라이런 · 기구학 미리보기"])
    }

    func testModeBadge_실기_모드_라벨은_그대로() throws {
        let dispatcher = IntentDispatcher()
        dispatcher.mode = .hardware
        let view = ModeBadge(dispatcher: dispatcher)
        let strings = try view.inspect().findAll(ViewType.Text.self).compactMap { try? $0.string() }
        XCTAssertEqual(strings, ["실기"])
    }

    // MARK: - 상태 배지 / 결과 메시지

    func testStatusBadge_simulationOnly는_드라이런으로_표시() {
        let badge = DFStatusBadge.simulationOnly
        XCTAssertEqual(badge.koreanLabel, "드라이런 · 기구학 미리보기")
        XCTAssertEqual(badge.accessibilityLabel,
                       "상태: 드라이런 — 실 로봇으로 명령 미전송, 화면은 기구학 미리보기")
        XCTAssertFalse(badge.safeForRealRobot, "라벨만 바뀌고 안전 분류는 그대로")
    }

    // 이 두 값은 `bus == nil` 이면 나온다 — SSH 온보드 보행(로봇 연결됨)도 포함이라
    // "로봇 미연결" 이라고 쓰지 않는다 (OnboardWalkLabelTests 가 그 상태를 다룬다).
    func testPoseApplyResult_notConnected_메시지() {
        let message = ConnectionStore.PoseApplyResult.notConnected.userMessage
        XCTAssertEqual(message, "관절 버스 미연결 — 자세 명령 미전송, 기구학 미리보기만 실행됨")
        XCTAssertFalse(message.contains("시뮬"), message)
    }

    func testWalkPreflight_noConnection_메시지() {
        let failure = WalkLabSession.WalkPreflightFailure(cause: .noConnection)
        XCTAssertEqual(failure.userMessage, "ℹ️ 관절 버스 미연결 — Mac 보행 cycle 미실행 (명령 미전송)")
        XCTAssertFalse(failure.userMessage.contains("시뮬"), failure.userMessage)
    }

    func testWalkDiagnostics_미리보기_부제는_물리_시뮬레이션이_아님을_밝힌다() {
        let subtitle = DiagnosticsSource.preview.subtitle
        XCTAssertEqual(subtitle, "합성 신호 미리보기 — 로봇 불필요 (물리 시뮬레이션 아님)")
    }

    // MARK: - 대화 응답 (버스 없음 → 명령이 나가지 않았음을 말한다)

    /// connectionStore 를 주지 않은 dispatcher = 버스 없음. 하드웨어 경로에 닿지 않는다.
    private func speakWithoutBus(_ tool: ForgeTool, args: [String: ArgValue] = [:]) async throws -> String {
        let dispatcher = IntentDispatcher(harness: RecordingHarness())
        let plan = CommandPlan(tool: tool, args: args, speak: "", needs_confirmation: false)
        return try await dispatcher.execute(plan).speak
    }

    func testDispatcher_버스없는_wakeUp은_드라이런_표식을_붙인다() async throws {
        let speak = try await speakWithoutBus(.wake_up)
        XCTAssertEqual(KoreanUX.Mode.dryRunTag, "[드라이런]")
        XCTAssertTrue(speak.hasPrefix("[드라이런] "), speak)
        XCTAssertFalse(speak.contains("시뮬"), speak)
    }

    func testDispatcher_버스없는_sleep은_드라이런_표식을_붙인다() async throws {
        let speak = try await speakWithoutBus(.sleep)
        XCTAssertTrue(speak.hasPrefix("[드라이런] "), speak)
    }

    func testDispatcher_버스없는_ping은_드라이런_모드라고_말한다() async throws {
        let speak = try await speakWithoutBus(.ping)
        XCTAssertEqual(speak, "로봇이 연결되어 있지 않아요. 드라이런 모드에서는 ping을 보낼 수 없어요.")
    }

    func testDispatcher_버스없는_토크명령은_하지_않은_일을_했다고_말하지_않는다() async throws {
        // 종전 문구 "시뮬만 했어요" — 토크에는 미리보기조차 없어 일어나지 않은 일을 말했다.
        let speak = try await speakWithoutBus(.joint_torque)
        XCTAssertEqual(speak, "로봇이 연결되어 있지 않아 토크 명령을 보내지 않았어요.")
    }

    // MARK: - Hybrid B+A 검증 수준 문구

    func testHybrid_위험문구는_실제로_한_일만_말한다() {
        for text in [BalanceExperimentRiskCopy.hybridUnverified,
                     BalanceExperimentRiskCopy.algorithmAxisHelp] {
            XCTAssertFalse(text.contains("시뮬에서만 검증"), text)
            XCTAssertFalse(text.contains("시뮬 검증"), text)
            XCTAssertFalse(text.contains("검증됨"), "'검증됨' 이라고 쓰지 않는다: \(text)")
            XCTAssertTrue(text.contains("스크립트 IMU"), text)
            XCTAssertTrue(text.contains("오프라인 수치 모델"), text)
        }
        XCTAssertTrue(BalanceExperimentRiskCopy.hybridUnverified.contains("실 로봇·물리 시뮬레이터 검증 없음"))
        XCTAssertTrue(BalanceExperimentRiskCopy.hybridUnverified.contains("fall 가속 가능성"),
                      "낙상 경고는 유지")
        XCTAssertTrue(BalanceExperimentRiskCopy.algorithmAxisHelp.contains("실기 미검증"))
    }

    // MARK: - 재유입 방지 (소스 스캔)

    /// 버스 미연결 상태를 "시뮬" 로 부르는 문구가 UI 소스에 다시 들어오지 않게 한다.
    ///
    /// 토스트·대화 응답처럼 private 경로에 흩어진 문구(TeleopChannel, IntentDispatcher,
    /// WalkLabSession 등)는 하나씩 실행해 보기 어려워 문자열 리터럴을 직접 훑는다.
    /// 데이터 출처 라벨("시뮬" trial / IMU 출처)과 조종석 추측 항법 토글은 별개 개념이라
    /// 금지 구절에 넣지 않았다.
    func testSources_버스_미연결을_시뮬이라_부르는_문구가_없다() throws {
        let forbidden = [
            "시뮬 모드", "시뮬레이션 모드", "[시뮬]", "시뮬 미리보기", "시뮬레이션만",
            "시뮬만", "시뮬 준비", "시뮬에서만 검증", "시뮬 검증", "3D 시뮬레이션",
            // 같은 뜻의 영문 표기 (리뷰 지적 — 한글 구절만 막으면 "SIM 모드" 로 돌아온다).
            "SIM 모드", "(SIM)",
        ]
        // LLM few-shot 예시 — 비전 미연결 안내 문구. 프롬프트 변경은 모델 응답을 바꾸므로
        // 이 과제에서 건드리지 않았다 (보고서에 남김).
        let allowedFiles: Set<String> = ["SystemPromptBuilder.swift"]

        let sourcesRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // DarwinForgeUITests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // DarwinForge
            .appendingPathComponent("Sources/DarwinForgeUI")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(
            at: sourcesRoot, includingPropertiesForKeys: nil))

        var scanned = 0
        var violations: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            if allowedFiles.contains(url.lastPathComponent) { continue }
            scanned += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated() {
                // 주석은 과거 경위를 설명하느라 옛 낱말을 쓴다 — 사용자에게 보이지 않는다.
                let code = Self.withoutLineComment(line)
                for phrase in forbidden where code.contains(phrase) {
                    violations.append("\(url.lastPathComponent):\(index + 1) “\(phrase)” — "
                                      + line.trimmingCharacters(in: .whitespaces))
                }
            }
        }
        XCTAssertGreaterThan(scanned, 100, "소스 루트를 못 찾으면 빈 스캔으로 통과해 버린다")
        XCTAssertTrue(violations.isEmpty,
                      "버스 미연결은 '드라이런 · 기구학 미리보기' 로 표기:\n" + violations.joined(separator: "\n"))
    }

    /// "드라이런" 은 라이브 연결이 없을 때만 참이다. `bus == nil` 분기에 리터럴로 쓰면
    /// SSH 온보드 보행 모드(버스 없음·로봇 연결됨)에서도 그 말이 나온다 — 문구는
    /// `KoreanUX.NoBus`(상태별) 를 거치게 하고, 리터럴은 아래 파일에만 허용한다.
    func testSources_드라이런_리터럴은_상태를_구분하는_곳에만_있다() throws {
        let allowed: [String: String] = [
            "NoBusWording.swift": "상태별 문구표 — `.notConnected` 쪽에만 쓴다",
            "KoreanUX.swift": "배지 상수 — `IntentDispatcher.Mode.from` 이 오프라인일 때만 고른다",
            "DFStatusBadge.swift": "Studio 뷰포트 배지 접근성 문구 (항목 단위: 이 슬라이더 편집은 미전송)",
            "PilotHudStrip.swift": "`store.status` 가 connected 가 아닐 때만 — 온보드 연결은 connected",
            "RemotePilotView.swift": "`store.status == .disconnected` 배너 — 온보드 연결은 connected",
        ]
        let sourcesRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/DarwinForgeUI")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(
            at: sourcesRoot, includingPropertiesForKeys: nil))

        var scanned = 0
        var found: Set<String> = []
        var violations: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            scanned += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in text.components(separatedBy: "\n").enumerated()
            where Self.withoutLineComment(line).contains("드라이런") {
                found.insert(url.lastPathComponent)
                if allowed[url.lastPathComponent] == nil {
                    violations.append("\(url.lastPathComponent):\(index + 1) "
                                      + line.trimmingCharacters(in: .whitespaces))
                }
            }
        }
        XCTAssertGreaterThan(scanned, 100, "소스 루트를 못 찾으면 빈 스캔으로 통과해 버린다")
        XCTAssertTrue(violations.isEmpty,
                      "'드라이런' 문구는 KoreanUX.NoBus(상태별)로:\n" + violations.joined(separator: "\n"))
        // 허용 목록이 낡으면(파일에서 문구가 사라졌는데 예외만 남음) 알려 준다.
        XCTAssertEqual(found, Set(allowed.keys), "허용 목록과 실제 사용처가 다르다")
    }

    func testWithoutLineComment_자체검증() {
        // 스캐너가 코드 부분을 잘못 자르면 위 테스트가 항상 통과한다 — 따로 고정.
        XCTAssertEqual(Self.withoutLineComment(#"let a = "시뮬 모드" // 주석 "시뮬 모드""#),
                       #"let a = "시뮬 모드" "#)
        XCTAssertEqual(Self.withoutLineComment("    // 시뮬 모드 설명"), "    ")
        XCTAssertEqual(Self.withoutLineComment("    /// 시뮬 모드 문서"), "    ")
        // 문자열 안의 `//` 는 주석이 아니다 (URL 등).
        XCTAssertEqual(Self.withoutLineComment(#"let u = "http://x" + "시뮬 모드""#),
                       #"let u = "http://x" + "시뮬 모드""#)
        // 이스케이프된 따옴표가 문자열을 끝내지 않는다.
        XCTAssertEqual(Self.withoutLineComment(#"f("a \" // b") // c"#), #"f("a \" // b") "#)
        // 여러 줄 문자열 블록의 본문 줄(따옴표 없음)은 그대로 검사 대상.
        XCTAssertEqual(Self.withoutLineComment("        시뮬 모드 안내 문단"), "        시뮬 모드 안내 문단")
    }

    /// 줄 끝 `//` 주석을 떼어 낸 코드 부분. 문자열 리터럴 안의 `//` 는 보존한다.
    /// 여러 줄 문자열(삼중 따옴표 블록) 본문은 따옴표가 없어 줄 전체가 남는다 — 의도한 동작.
    private static func withoutLineComment(_ line: String) -> String {
        var out = ""
        var inString = false
        var escaped = false
        for ch in line {
            if inString {
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false }
            } else if ch == "\"" {
                inString = true
            } else if ch == "/" && out.last == "/" {
                out.removeLast()
                return out
            }
            out.append(ch)
        }
        return out
    }
}
