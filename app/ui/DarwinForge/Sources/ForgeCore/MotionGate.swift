import CForgeCore
import Foundation

// 모션 송신 게이트 — `forge-core::safety::gate` 의 Swift 창구.
//
// 종전 Synth 인스펙터는 "터미널에서 `cargo run … synth validate` 를 돌리세요" 라고
// 안내했다. 앱은 검증 수단이 없었고, 번들 앱에는 cargo 도 없다. 이제 같은 Rust
// 게이트를 FFI(`fc_motion_validate`)로 프로세스 안에서 부른다 — 서브프로세스 없음,
// PATH 의존 없음, CLI·MCP 와 바이트 단위로 같은 리포트.

/// 소견의 무게. `hard` 는 송신을 막고 override 할 수 없다.
public enum MotionGateSeverity: String, Codable, Sendable, Equatable {
    case hard
    case advisory
}

/// 소견의 종류 — Rust `GateRule` 과 1:1 (snake_case).
///
/// 모르는 값이 오면 디코딩이 실패한다. 리포트를 못 읽으면 송신하지 않으므로
/// (fail-closed) 새 규칙이 "모르니까 통과" 로 처리되는 일은 없다.
public enum MotionGateRule: String, Codable, Sendable, Equatable, CaseIterable {
    case jointLimit = "joint_limit"
    case velocity
    case selfCollision = "self_collision"
    case highRisk = "high_risk"
    case cautionClass = "caution_class"
    case zeroMsJump = "zero_ms_jump"
    case entryJump = "entry_jump"
}

/// 판정.
public enum MotionGateVerdict: String, Codable, Sendable, Equatable {
    case pass
    case advisory
    case blocked
}

/// 소견 한 건.
public struct MotionGateFinding: Codable, Sendable, Equatable {
    public let rule: MotionGateRule
    public let severity: MotionGateSeverity
    /// step index (0-based). 페이지 전체 소견이면 nil.
    public let step: Int?
    /// 관절 ID (1...20). 특정 관절이 아니면 nil.
    public let joint: Int?
    public let value: Double?
    public let limit: Double?
    /// Rust 가 만든 영문 설명 (로그용). UI 는 `koreanDescription` 을 쓴다.
    public let message: String

    public var isHard: Bool { severity == .hard }

    public init(rule: MotionGateRule, severity: MotionGateSeverity, step: Int? = nil,
                joint: Int? = nil, value: Double? = nil, limit: Double? = nil,
                message: String = "") {
        self.rule = rule
        self.severity = severity
        self.step = step
        self.joint = joint
        self.value = value
        self.limit = limit
        self.message = message
    }

    /// 사용자에게 보여 줄 한 줄 (한국어).
    public var koreanDescription: String {
        let where_: String = {
            var parts: [String] = []
            if let step { parts.append("\(step + 1)단계") }
            if let joint, let j = JointID(rawValue: UInt8(clamping: joint)) {
                parts.append(j.koreanLabel)
            }
            return parts.isEmpty ? "" : parts.joined(separator: " · ") + " — "
        }()
        let v = value.map { Self.number($0) } ?? "?"
        let l = limit.map { Self.number($0) } ?? "?"
        switch rule {
        case .jointLimit:
            return "\(where_)관절 한계를 벗어났습니다 (목표 \(v), 한계 \(l))"
        case .velocity:
            return "\(where_)너무 빠릅니다 (\(v) raw/ms, 기준 \(l))"
        case .selfCollision:
            return "\(where_)몸끼리 부딪힐 수 있는 자세입니다"
        case .highRisk:
            return isHard
                ? "낙상·충돌 위험(HighRisk) 동작입니다 — 실행하려면 확인이 필요합니다"
                : "낙상·충돌 위험(HighRisk) 동작 — 사용자가 확인함"
        case .cautionClass:
            return "주의(Caution) 동작 — 평지에서 지켜보며 실행하세요"
        case .zeroMsJump:
            return "\(where_)이동 시간이 0 인데 관절이 움직입니다 (순간 점프)"
        case .entryJump:
            return "\(where_)지금 자세에서 첫 자세로 가는 변화가 너무 큽니다 (\(v), 기준 \(l))"
        }
    }

    private static func number(_ x: Double) -> String {
        x == x.rounded() ? String(Int(x)) : String(format: "%.2f", x)
    }
}

/// 한 페이지의 게이트 결과.
public struct MotionGatePageReport: Codable, Sendable, Equatable {
    public let pageId: Int
    public let pageName: String
    public let safetyClass: MotionSafetyClass
    public let verdict: MotionGateVerdict
    public let findings: [MotionGateFinding]

    enum CodingKeys: String, CodingKey {
        case pageId = "page_id"
        case pageName = "page_name"
        case safetyClass = "safety_class"
        case verdict, findings
    }
}

/// 게이트 리포트 — Rust `GateReport` (schema 1) 의 미러.
public struct MotionGateReport: Codable, Sendable, Equatable {
    /// 이 Swift 미러가 이해하는 스키마 버전.
    public static let supportedSchema = 1

    public let schema: Int
    public let verdict: MotionGateVerdict
    public let hardCount: Int
    public let advisoryCount: Int
    /// 첫 페이지가 명령하는 **모든** 관절의 진입 전이를 실제로 검사했는가.
    /// 현재 자세가 없거나, 명령하는 관절 중 하나라도 현재 위치를 모르면 false.
    public let entryChecked: Bool
    public let pages: [MotionGatePageReport]

    enum CodingKeys: String, CodingKey {
        case schema, verdict
        case hardCount = "hard_count"
        case advisoryCount = "advisory_count"
        case entryChecked = "entry_checked"
        case pages
    }

    public var findings: [MotionGateFinding] { pages.flatMap(\.findings) }
    public var hardFindings: [MotionGateFinding] { findings.filter(\.isHard) }
    public var advisoryFindings: [MotionGateFinding] { findings.filter { !$0.isHard } }

    /// 하드 소견이 하나라도 있는가. `verdict` 문자열 하나만 믿지 않고 소견 목록·
    /// 카운트도 함께 본다 — 셋 중 하나라도 "막힘" 이면 막힌 것이다.
    public var isBlocked: Bool {
        verdict == .blocked || hardCount > 0 || !hardFindings.isEmpty
    }

    /// 하드 소견이 **HighRisk 확인 요구뿐** 인가 — 사용자 확인으로 풀 수 있는 유일한 경우.
    public var isBlockedOnlyByHighRiskConfirmation: Bool {
        let hard = hardFindings
        return !hard.isEmpty && hard.allSatisfy { $0.rule == .highRisk }
    }
}

/// 게이트 옵션.
public struct MotionGateOptions: Sendable, Equatable {
    /// 사용자가 HighRisk 실행을 명시적으로 확인했다.
    public var confirmRisk: Bool
    /// 현재 자세 (아는 관절만). 주면 첫 step 진입 전이를 검사한다.
    public var currentPose: [JointID: Int]?
    /// 시간과 무관한 진입 변화량 상한 (raw) — 보간 없는 단일 자세 적용용.
    public var entryMaxDeltaRaw: Int?

    public init(confirmRisk: Bool = false,
                currentPose: [JointID: Int]? = nil,
                entryMaxDeltaRaw: Int? = nil) {
        self.confirmRisk = confirmRisk
        self.currentPose = currentPose
        self.entryMaxDeltaRaw = entryMaxDeltaRaw
    }
}

/// 게이트 호출 실패 — 모션이 나쁜 것(= 리포트의 `blocked`)과 구분된다.
/// 어느 경우든 호출자는 **송신하지 않는다**.
public enum MotionGateError: Error, Equatable, Sendable {
    /// 요청 인코딩 실패.
    case encodeFailed(String)
    /// FFI 가 에러 코드를 반환 (잘못된 요청, 빈 모션, panic 등).
    case ffi(ForgeError)
    /// 리포트를 해석하지 못함 (스키마 불일치 포함).
    case decodeFailed(String)
    /// 이 앱이 모르는 스키마 버전.
    case unsupportedSchema(Int)
}

/// 게이트 — 프로세스 안에서 Rust 를 직접 부른다. cargo·서브프로세스·PATH 불필요.
public enum MotionGate {

    /// 요청 JSON → 리포트 JSON. `forge synth validate --json` 과 같은 바이트.
    public static func validateJSON(_ requestJSON: String) throws -> String {
        var err: Int32 = FC_OK
        let raw = requestJSON.withCString { fc_motion_validate($0, &err) }
        guard let raw else {
            throw MotionGateError.ffi(ForgeError.from(err) ?? .generic)
        }
        guard let text = consumeForgeString(raw) else {
            throw MotionGateError.decodeFailed("null report")
        }
        return text
    }

    /// 모션 문서를 게이트에 통과시킨다.
    public static func validate(_ doc: MotionDoc,
                                options: MotionGateOptions = MotionGateOptions()) throws -> MotionGateReport {
        let request = try requestJSON(doc, options: options)
        let reportJSON = try validateJSON(request)
        guard let data = reportJSON.data(using: .utf8) else {
            throw MotionGateError.decodeFailed("report is not utf-8")
        }
        let report: MotionGateReport
        do {
            report = try JSONDecoder().decode(MotionGateReport.self, from: data)
        } catch {
            throw MotionGateError.decodeFailed(String(describing: error))
        }
        guard report.schema == MotionGateReport.supportedSchema else {
            throw MotionGateError.unsupportedSchema(report.schema)
        }
        return report
    }

    /// 한 페이지만 검사.
    public static func validate(page: MotionPage,
                                options: MotionGateOptions = MotionGateOptions()) throws -> MotionGateReport {
        try validate(MotionDoc(pages: [page]), options: options)
    }

    /// `{"motion": …, "options": …}` 요청 JSON 을 만든다.
    static func requestJSON(_ doc: MotionDoc, options: MotionGateOptions) throws -> String {
        struct Options: Encodable {
            let confirm_risk: Bool
            let current_pose: [UInt16?]?
            let entry_max_delta_raw: UInt16?

            func encode(to encoder: Encoder) throws {
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(confirm_risk, forKey: .confirm_risk)
                // nil 은 키 자체를 뺀다 (Rust 쪽 기본값 = "모름").
                if let current_pose { try c.encode(current_pose, forKey: .current_pose) }
                if let entry_max_delta_raw {
                    try c.encode(entry_max_delta_raw, forKey: .entry_max_delta_raw)
                }
            }
            enum Keys: String, CodingKey { case confirm_risk, current_pose, entry_max_delta_raw }
        }
        struct Request: Encodable {
            let motion: MotionDoc
            let options: Options
        }
        let pose: [UInt16?]? = options.currentPose.map { known in
            // 슬롯 index == 관절 ID. 모르는 관절과 0..4095 밖의 값은 null (= 모름).
            var slots = [UInt16?](repeating: nil, count: 31)
            for (joint, raw) in known where (0...4095).contains(raw) {
                slots[Int(joint.rawValue)] = UInt16(raw)
            }
            return slots
        }
        let request = Request(
            motion: doc,
            options: Options(
                confirm_risk: options.confirmRisk,
                current_pose: pose,
                entry_max_delta_raw: options.entryMaxDeltaRaw.map { UInt16(clamping: $0) }
            )
        )
        do {
            let data = try JSONEncoder().encode(request)
            guard let text = String(data: data, encoding: .utf8) else {
                throw MotionGateError.encodeFailed("request is not utf-8")
            }
            return text
        } catch let e as MotionGateError {
            throw e
        } catch {
            throw MotionGateError.encodeFailed(String(describing: error))
        }
    }
}
