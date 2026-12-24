import Foundation

// 마크다운 동작 대본 — Rust `motion::script` 의 Swift 래퍼.
//
// 사람이나 언어 모델이 적은 대본(`## 1.0초` 아래 `- 오른팔 앞으로: 90`)을 다윈의 모션 쪽으로 바꿔
// 물리 시뮬에서 재생한다. 로봇에는 아무것도 보내지 않는다. 형식은 `MotionSim.scriptTemplate()` 이
// 돌려주는 안내문에 있다.

/// 대본을 모션으로 바꾼 결과의 요약.
public struct MotionScriptReport: Decodable, Equatable, Sendable {
    /// 동작 이름.
    public let name: String
    /// 대본의 키프레임 수.
    public let keyframes: Int
    /// 만들어진 스텝 수(긴 구간은 나뉜다).
    public let steps: Int
    /// 만들어진 쪽 수.
    public let pages: Int
    /// 동작 길이(초).
    public let seconds: Double
    /// 가장 빠른 관절 속도(도/초).
    public let peakSpeedDps: Double
    /// 대본이 움직인 관절의 ID.
    public let joints: [Int]
    /// 변환하며 값을 바꿨거나 주의할 점.
    public let warnings: [String]

    public init(name: String, keyframes: Int, steps: Int, pages: Int, seconds: Double,
                peakSpeedDps: Double, joints: [Int], warnings: [String]) {
        self.name = name
        self.keyframes = keyframes
        self.steps = steps
        self.pages = pages
        self.seconds = seconds
        self.peakSpeedDps = peakSpeedDps
        self.joints = joints
        self.warnings = warnings
    }

    enum CodingKeys: String, CodingKey {
        case name, keyframes, steps, pages, seconds, joints, warnings
        case peakSpeedDps = "peak_speed_dps"
    }
}

/// 대본 하나를 시뮬에서 재생한 결과.
public struct MotionScriptResult: Decodable, Equatable, Sendable {
    /// 변환 요약.
    public let report: MotionScriptReport
    /// 재생 기록(선 자세 잡기 → 대본).
    public let trajectory: MotionSimTrajectory

    public init(report: MotionScriptReport, trajectory: MotionSimTrajectory) {
        self.report = report
        self.trajectory = trajectory
    }

    enum CodingKeys: String, CodingKey { case script }

    public init(from decoder: Decoder) throws {
        report = try decoder.container(keyedBy: CodingKeys.self).decode(MotionScriptReport.self, forKey: .script)
        trajectory = try MotionSimTrajectory(from: decoder)
    }
}

extension MotionSim {
    /// 대본 글자 수 상한(바이트). Rust 쪽 상한과 같다.
    public static let scriptMaxBytes = 64 * 1024

    /// 마크다운 대본을 모션으로 바꿔 선 자세에서 재생한다. 대본의 잘못은 줄 번호가 든
    /// `MotionSimError.failed` 로 온다. 넘어짐은 오류가 아니라 결과(`trajectory.passed == false`)다.
    public static func playScript(_ markdown: String, model: URL, motions: URL) throws -> MotionScriptResult {
        try call([
            "kind": "script",
            "model": model.path,
            "motions": motions.path,
            "markdown": markdown,
            "every_ticks": 4,
        ], as: MotionScriptResult.self)
    }

    /// 언어 모델에게 줄 안내문(형식·관절 표·예시).
    public static func scriptTemplate() throws -> String {
        struct Template: Decodable { let template: String }
        return try call(["kind": "script_template"], as: Template.self).template
    }
}
