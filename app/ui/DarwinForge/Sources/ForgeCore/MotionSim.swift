import CForgeCore
import Foundation

/// 물리 시뮬레이션(MuJoCo)으로 공식 동작을 돌려 보는 창구 — `fc_sim_run` 의 Swift 래퍼.
///
/// 로봇에는 아무것도 보내지 않는다. 계산은 길면 수 초가 걸리므로 주 스레드에서 부르지 않는다.
/// Apple Silicon 빌드에만 들어 있고, 그 밖에서는 `isAvailable` 이 `false` 다.
public enum MotionSim {
    /// 이 빌드에 물리 시뮬레이션이 들어 있는가.
    public static var isAvailable: Bool { fc_sim_available() }

    /// 요청 JSON 을 그대로 보내고 응답 JSON 을 그대로 받는다. 형식은 Rust `sim::request` 문서.
    public static func runJSON(_ requestJSON: String) throws -> String {
        let raw = requestJSON.withCString { fc_sim_run($0) }
        guard let text = consumeForgeString(raw) else {
            throw MotionSimError.decodeFailed("null response")
        }
        return text
    }

    /// 들어 있는 MuJoCo 의 버전 (예: "4.2.0").
    public static func mujocoVersion() throws -> String {
        struct Version: Decodable { let mujoco: String }
        return try call(["kind": "version"], as: Version.self).mujoco
    }

    /// 공식 동작 파일의 쪽 하나를, 그 쪽이 쓰이는 맥락(시작 자세·앞 쪽)으로 돌린다.
    ///
    /// - Parameters:
    ///   - page: 쪽 번호 (1...255).
    ///   - model: MuJoCo 장면 파일(scene.xml).
    ///   - motions: 공식 동작 파일(motion_4096.bin).
    ///   - seed: 0 이면 기준 조건, 그 밖이면 그 씨앗으로 마찰·게인·질량 등을 흔든다.
    public static func checkOfficialPage(_ page: Int, model: URL, motions: URL,
                                         seed: UInt64 = 0) throws -> MotionSimReport {
        try call([
            "kind": "official",
            "model": model.path,
            "motions": motions.path,
            "page": page,
            "options": ["seed": seed],
        ], as: MotionSimReport.self)
    }

    /// 기준 시나리오 22개를 한 번에 돌린다. `seeds` 가 0 이면 기준 조건 한 번,
    /// 아니면 시나리오마다 씨앗 1...seeds 로 흔들어 돌린다(1000 이하).
    public static func sweep(model: URL, motions: URL, seeds: Int = 0) throws -> MotionSimSweep {
        try call([
            "kind": "sweep",
            "model": model.path,
            "motions": motions.path,
            "seeds": seeds,
        ], as: MotionSimSweep.self)
    }

    private struct Envelope: Decodable {
        let ok: Bool
        let error: String?
        let unavailable: Bool?
    }

    private static func call<T: Decodable>(_ request: [String: Any], as type: T.Type) throws -> T {
        guard isAvailable else { throw MotionSimError.unavailable }
        let requestData: Data
        do {
            requestData = try JSONSerialization.data(withJSONObject: request)
        } catch {
            throw MotionSimError.encodeFailed(error.localizedDescription)
        }
        guard let requestText = String(data: requestData, encoding: .utf8) else {
            throw MotionSimError.encodeFailed("utf8")
        }
        let response = Data(try runJSON(requestText).utf8)
        let envelope: Envelope
        do {
            envelope = try JSONDecoder().decode(Envelope.self, from: response)
        } catch {
            throw MotionSimError.decodeFailed(String(describing: error))
        }
        guard envelope.ok else {
            if envelope.unavailable == true { throw MotionSimError.unavailable }
            throw MotionSimError.failed(envelope.error ?? "unknown")
        }
        do {
            return try JSONDecoder().decode(T.self, from: response)
        } catch {
            throw MotionSimError.decodeFailed(String(describing: error))
        }
    }
}

/// 시뮬 실행 실패. 로봇이 넘어진 것은 실패가 아니라 결과(`MotionSimReport.passed == false`)다.
public enum MotionSimError: Error, Equatable {
    /// 이 빌드에는 물리 시뮬레이션이 없다(인텔 맥 등).
    case unavailable
    /// 요청을 만들지 못했다.
    case encodeFailed(String)
    /// 응답을 읽지 못했다.
    case decodeFailed(String)
    /// 시뮬이 돌지 못했다 — 모델·동작 파일 문제, 빈 쪽 등. 사유는 Rust 가 준 문장.
    case failed(String)
}

/// 쪽 하나를 재생한 결과.
public struct MotionSimPage: Decodable, Equatable, Sendable {
    /// 쪽 번호.
    public let page: Int
    /// 동작 파일에 적힌 쪽 이름.
    public let name: String
    /// 재생에 걸린 시간(초).
    public let seconds: Double
    /// 끝났을 때 서 있는가.
    public let upright: Bool
    /// 끝났을 때 몸통 기울기(도).
    public let endTiltDeg: Double
    /// 끝났을 때 몸통 높이(m).
    public let endHeight: Double
    /// 재생 중 가장 크게 기운 각도(도).
    public let maxTiltDeg: Double
    /// 재생 중 몸통이 가장 낮았던 높이(m).
    public let minHeight: Double
    /// 가장 크게 걸린 관절 토크(N·m).
    public let maxTorque: Double
    /// 어느 관절이든 토크 한계에 닿아 있던 시간(초).
    public let saturatedSeconds: Double
    /// 목표가 관절 범위 밖이라 잘린 틱 수.
    public let clippedTicks: Int
    /// 재생하는 동안 수평으로 밀린 거리(m).
    public let drift: Double
    /// 재생하는 동안 돌아간 방향(도).
    public let yawChangeDeg: Double
    /// 목표와 실제 관절각의 가장 큰 차이(도).
    public let maxTrackingErrorDeg: Double
    /// 그 차이가 난 관절 ID.
    public let maxTrackingJoint: Int

    public init(page: Int, name: String, seconds: Double, upright: Bool, endTiltDeg: Double,
                endHeight: Double, maxTiltDeg: Double, minHeight: Double, maxTorque: Double,
                saturatedSeconds: Double, clippedTicks: Int, drift: Double, yawChangeDeg: Double,
                maxTrackingErrorDeg: Double, maxTrackingJoint: Int) {
        self.page = page
        self.name = name
        self.seconds = seconds
        self.upright = upright
        self.endTiltDeg = endTiltDeg
        self.endHeight = endHeight
        self.maxTiltDeg = maxTiltDeg
        self.minHeight = minHeight
        self.maxTorque = maxTorque
        self.saturatedSeconds = saturatedSeconds
        self.clippedTicks = clippedTicks
        self.drift = drift
        self.yawChangeDeg = yawChangeDeg
        self.maxTrackingErrorDeg = maxTrackingErrorDeg
        self.maxTrackingJoint = maxTrackingJoint
    }

    enum CodingKeys: String, CodingKey {
        case page, name, seconds, upright, drift
        case endTiltDeg = "end_tilt_deg"
        case endHeight = "end_height"
        case maxTiltDeg = "max_tilt_deg"
        case minHeight = "min_height"
        case maxTorque = "max_torque"
        case saturatedSeconds = "saturated_seconds"
        case clippedTicks = "clipped_ticks"
        case yawChangeDeg = "yaw_change_deg"
        case maxTrackingErrorDeg = "max_tracking_error_deg"
        case maxTrackingJoint = "max_tracking_joint"
    }
}

/// 공식 쪽 하나를 돌린 결과.
public struct MotionSimReport: Decodable, Equatable, Sendable {
    /// 모든 쪽이 끝까지 서서 끝났는가.
    public let passed: Bool
    /// 요청한 쪽.
    public let page: Int
    /// 시작 자세: "stand" / "prone" / "supine".
    public let start: String
    /// 검증된 기준 시나리오에 든 쪽인가. 아니면 선 자세에서 그 쪽만 돌린 것이다.
    public let inReferenceSet: Bool
    /// 재생 전, 가만히 세워 둔 뒤의 몸통 높이(m).
    public let settledHeight: Double
    /// 수치 경고 횟수. 0 이 아니면 결과를 믿지 않는다.
    public let warnings: Int
    /// 상태가 끝까지 유한했는가.
    public let finite: Bool
    /// 재생한 쪽들(앞 쪽 포함, 재생 순서).
    public let pages: [MotionSimPage]

    public init(passed: Bool, page: Int, start: String, inReferenceSet: Bool, settledHeight: Double,
                warnings: Int, finite: Bool, pages: [MotionSimPage]) {
        self.passed = passed
        self.page = page
        self.start = start
        self.inReferenceSet = inReferenceSet
        self.settledHeight = settledHeight
        self.warnings = warnings
        self.finite = finite
        self.pages = pages
    }

    /// 결과를 믿을 수 있는가(수치 문제 없음).
    public var trustworthy: Bool { warnings == 0 && finite }

    enum CodingKeys: String, CodingKey {
        case passed, page, start, warnings, finite, pages
        case inReferenceSet = "in_reference_set"
        case settledHeight = "settled_height"
    }
}

/// 기준 시나리오 묶음을 돌린 집계.
public struct MotionSimSweep: Decodable, Equatable, Sendable {
    /// 시나리오 하나의 집계.
    public struct Scenario: Decodable, Equatable, Sendable {
        /// 시작 자세.
        public let start: String
        /// 재생한 쪽들.
        public let pages: [Int]
        /// 돌린 횟수.
        public let runs: Int
        /// 서서 끝난 횟수.
        public let passed: Int
        /// 수치 경고·오류 횟수.
        public let errors: Int
    }

    /// 전체 실행 수.
    public let total: Int
    /// 서서 끝난 실행 수.
    public let passed: Int
    /// 수치 경고·오류 수.
    public let errors: Int
    /// 시나리오별 집계.
    public let scenarios: [Scenario]
}
