import Foundation
import ForgeCore

/// 게이트를 통과한 페이지가 버스로 나갈 **정확한 쓰기 목록**.
///
/// 재생 중에 시계를 읽어 자세를 계산하지 않고, 보내기 전에 프레임을 전부 만들어
/// 둔다. 그래서
/// - 무엇이 나갈지를 보내기 전에 볼 수 있고 (테스트가 프레임 수와 쓰기 수를 1:1 로 센다),
/// - 타임라인 스크럽·배속·루프가 송출 내용에 끼어들 수 없다.
///
/// 순수 값 타입 — 버스도 시계도 모른다.
public struct MotionFramePlan: Sendable, Equatable {

    /// 한 관절의 목표.
    public struct JointTarget: Sendable, Equatable {
        public let joint: JointID
        public let raw: UInt16
    }

    /// 한 프레임 = 버스 쓰기 한 번(SYNC_WRITE 1패킷).
    public struct Frame: Sendable, Equatable {
        /// 이 프레임이 속한 step.
        public let stepIndex: Int
        /// 이 프레임에서 쓰는 목표 — 관절 ID 오름차순. 마스크된 관절과, 아직 한 번도
        /// 유효한 목표를 받지 않은 관절은 들어 있지 않다.
        public let targets: [JointTarget]
        /// 이 프레임을 **쓰기 전에** 기다릴 시간 (ms). step 의 첫 프레임에는 직전
        /// step 의 pause_time 이 더해진다.
        ///
        /// 기다린 뒤에 쓴다 — 순서가 중요하다. 종전에는 먼저 쓰고 기다렸는데, 그러면
        /// N 프레임짜리 step 이 (N−1) 간격 만에 목표에 닿고, 16 ms 이하의 step 은
        /// 프레임 하나가 t=0 에 변화량 전부를 써 버린다 (play_time 0 과 같은 명령).
        /// 게이트는 `변화량 / play_time` 을 검사하므로, 목표에 닿는 시각이 정확히
        /// play_time 이어야 검사한 속도와 보내는 속도가 같다.
        public let waitBeforeMs: Double
    }

    public let frames: [Frame]
    /// 마지막 프레임을 쓴 뒤 머무는 시간 (ms) — 마지막 step 의 pause_time.
    public let tailPauseMs: Double

    /// 프레임 간격 (ms). 종전 경로의 60 Hz UI 타이머(≈16.7 ms)와 같은 밀도.
    public static let frameIntervalMs: Double = 16

    /// 프레임이 실제로 쓰는 관절 전체.
    public var writtenJoints: Set<JointID> {
        Set(frames.flatMap { $0.targets.map(\.joint) })
    }

    /// 계획의 총 길이 (ms) — 페이지의 play + pause 합과 같다.
    public var totalDurationMs: Double {
        frames.reduce(0) { $0 + $1.waitBeforeMs } + tailPauseMs
    }

    /// 각 프레임이 쓰이는 시각 (ms, 실행 시작 기준) — 프레임 순서대로.
    public var writeTimesMs: [Double] {
        var t = 0.0
        return frames.map { frame in
            t += frame.waitBeforeMs
            return t
        }
    }

    // MARK: - 슬롯 해석

    private static let flagMask = MotionStep.invalidBitMask | MotionStep.torqueOffBitMask

    /// 슬롯 값이 서보로 나가는 목표면 그 값, 아니면 nil.
    /// Rust 게이트(`safety::gate::valid_target`)와 같은 해석이어야 한다 —
    /// 검사한 값과 보내는 값이 달라지면 게이트가 의미를 잃는다.
    static func validTarget(_ raw: UInt16) -> UInt16? {
        (raw & flagMask) != 0 ? nil : (raw & 0x0FFF)
    }

    /// 이 step 에서 INVALID / TORQUE_OFF 로 표시된 관절 — 송출하지 않는다.
    public static func flaggedJoints(in step: MotionStep) -> Set<JointID> {
        Set(JointID.allCases.filter { validTarget(step.raw(for: $0)) == nil })
    }

    /// 페이지가 한 번이라도 유효한 목표를 주는 관절.
    public static func commandedJoints(in page: MotionPage) -> Set<JointID> {
        var out: Set<JointID> = []
        for step in page.steps {
            for j in JointID.allCases where validTarget(step.raw(for: j)) != nil {
                out.insert(j)
            }
        }
        return out
    }

    /// 마스크된 관절을 모든 step 에서 INVALID 로 바꾼 사본.
    ///
    /// 게이트에는 이 사본을 넘긴다 — **보낼 것만 검사한다.** 다리를 마스크하고 상체만
    /// 보낼 때 다리 키프레임의 소견으로 막히지 않고, 반대로 보내는 관절의 소견은
    /// 마스크로 숨길 수 없다.
    public static func masking(_ page: MotionPage, mask: Set<JointID>) -> MotionPage {
        guard !mask.isEmpty else { return page }
        var out = page
        for k in out.steps.indices {
            for j in mask {
                let idx = Int(j.rawValue)
                if idx < out.steps[k].positions.count {
                    out.steps[k].positions[idx] = MotionStep.invalidBitMask
                }
            }
        }
        return out
    }

    // MARK: - 계획 만들기

    /// 페이지 → 프레임 목록.
    ///
    /// - `startPose`: 로봇의 **지금** 자세 (present position). 첫 step 은 여기서 출발한다.
    ///   종전 경로는 항상 `.walkReady` 에서 출발한다고 가정해서, 로봇이 다른 자세에
    ///   있으면 첫 프레임이 점프였다. 출발점을 모르는 관절은 쓰지 않는다.
    /// - 체인 의미: 어떤 step 에서 INVALID 인 관절은 직전 목표를 유지한다
    ///   (ROBOTIS `Action.cpp:554-557`). 종전 미리보기는 그런 관절을 2048 로 보냈다.
    /// - 보간: step 안에서 cubic ease in-out — 종전 `MotionPlayer` 와 같은 곡선.
    /// - `repeat` 는 따르지 않는다 (종전 Swift 경로와 같이 1회).
    public static func build(page: MotionPage,
                             startPose: [JointID: Int],
                             mask: Set<JointID> = []) -> MotionFramePlan {
        // 관절별 "직전 목표". 출발점은 측정된 현재 자세.
        var current: [JointID: Double] = [:]
        for (j, raw) in startPose { current[j] = Double(raw) }
        // 한 번이라도 유효한 목표를 받은 관절 — 이후 프레임마다 (유지 중이어도) 쓴다.
        var active: [JointID] = []
        var frames: [Frame] = []
        // 직전 step 의 pause — 다음 step 의 첫 프레임 앞으로 넘긴다.
        var carriedPauseMs = 0.0

        for (k, step) in page.steps.enumerated() {
            var from: [JointID: Double] = [:]
            var to: [JointID: Double] = [:]
            for j in JointID.allCases {
                guard let target = validTarget(step.raw(for: j)),
                      let start = current[j] else { continue }
                from[j] = start
                to[j] = Double(target)
                if !active.contains(j) { active.append(j) }
            }
            active.sort { $0.rawValue < $1.rawValue }

            let playMs = Double(step.playMs)
            let count = max(1, Int((playMs / frameIntervalMs).rounded(.up)))
            let frameDwell = playMs / Double(count)
            for i in 1...count {
                let eased = cubicEase(Double(i) / Double(count))
                var targets: [JointTarget] = []
                for j in active where !mask.contains(j) {
                    let value: Double
                    if let a = from[j], let b = to[j] {
                        value = a + (b - a) * eased
                    } else if let held = current[j] {
                        value = held
                    } else {
                        continue
                    }
                    targets.append(JointTarget(joint: j, raw: UInt16(clamping: Int(value.rounded()))))
                }
                let wait = frameDwell + (i == 1 ? carriedPauseMs : 0)
                frames.append(Frame(stepIndex: k, targets: targets, waitBeforeMs: wait))
            }
            carriedPauseMs = Double(step.pauseMs)
            for (j, target) in to { current[j] = target }
        }
        return MotionFramePlan(frames: frames, tailPauseMs: carriedPauseMs)
    }

    /// in-out cubic — `MotionPlayer.cubicEase` 와 같은 식.
    static func cubicEase(_ t: Double) -> Double {
        let u = min(1, max(0, t))
        return u < 0.5 ? 4 * u * u * u : 1 - pow(-2 * u + 2, 3) / 2
    }
}
