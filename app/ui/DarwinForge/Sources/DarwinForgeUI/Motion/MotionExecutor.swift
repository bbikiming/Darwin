import Foundation
import ForgeCore

/// Motion Studio 가 저작한 모션을 로봇으로 보내는 **유일한 경로**.
///
/// # 왜 있는가
///
/// 종전에는 Motion Studio 의 "로봇에 실행" · LIVE 토글 · 인스펙터의 "로봇에 적용"
/// 이 모두 자세마다 `bus.setPosition` 을 20번 불렀고, 그 앞에 어떤 검사도 없었다
/// (관절 한계는 Rust 가 조용히 clamp 할 뿐, HighRisk 확인도 속도 검사도 없음).
/// 출발 자세는 로봇이 어디 있든 `.walkReady` 라고 가정했다.
///
/// # 보장하는 것
///
/// 1. **게이트 먼저.** 하드 소견이 하나라도 있으면 버스에 아무것도 쓰지 않는다.
///    게이트를 부를 수 없거나 리포트를 못 읽어도 쓰지 않는다 (fail-closed).
/// 2. **HighRisk 는 명시적 확인.** 확인 없이는 `.needsConfirmation` 만 돌려준다.
/// 3. **진입 전이.** 로봇의 지금 자세(present position)에서 첫 step 으로 가는
///    전이를 검사하고, 보간도 거기서 출발한다. 지금 자세를 알 수 없으면 보내지 않는다.
/// 4. **관절 마스크.** 마스크된 ID 에는 쓰지 않는다 (게이트도 보낼 것만 본다).
/// 5. **프레임당 쓰기 1회.** `bus.setPositions` (SYNC_WRITE 1패킷) 한 번.
///    단일 관절 `setPosition` 은 부르지 않는다.
///
/// # 보장하지 않는 것 (실기 확인 필요)
///
/// - SYNC_WRITE 는 status 응답이 없다. 20회 개별 쓰기와 달리 관절별 실패를 알 수
///   없고, 관절이 목표를 받는 시점도 달라진다 (20개가 한 패킷으로 동시에). 실제
///   동작 차이는 로봇 없이는 측정할 수 없다.
/// - 프레임 간격은 `Task.sleep` 이다. 쓰기에 걸린 시간만큼 재생이 **느려질** 수는
///   있어도 검사한 것보다 빨라지지는 않는다.
///
/// 실행 대상은 항상 호스트 스트리밍이다 — 로봇의 `Action::Start` 로 bin 페이지를
/// 재생하는 경로와 다르다. UI 는 `targetLabel` 로 이를 밝힌다.
@MainActor
public final class MotionExecutor: ObservableObject {

    /// 게이트 함수 — 기본은 FFI(`MotionGate.validate`). 테스트가 "게이트 불능" 을
    /// 흉내 낼 수 있게 주입 가능.
    public typealias Gate = @Sendable (MotionDoc, MotionGateOptions) throws -> MotionGateReport

    /// UI 라벨 — 이 실행기가 보내는 방식.
    public static let targetLabel = "호스트 스트리밍"

    /// 단일 자세 적용에서 한 관절이 한 번에 움직일 수 있는 최대 변화 (raw).
    /// `SafeMotion.maxStepDegrees` (60°) 와 같은 기준 — 그보다 크면 분할해야 한다.
    public static let singlePoseMaxDeltaRaw: Int = Int((SafeMotion.maxStepDegrees / 360.0 * 4096.0).rounded())

    /// 송신 요청.
    public struct RunRequest: Sendable {
        public var page: MotionPage
        /// 쓰지 않을 관절.
        public var mask: Set<JointID>
        /// 사용자가 HighRisk 실행을 **이 요청에 대해** 확인했다.
        public var confirmHighRisk: Bool
        /// 호출자가 이미 아는 현재 자세. nil 이면 버스에서 새로 읽는다 (권장).
        public var knownPose: [JointID: Int]?

        public init(page: MotionPage,
                    mask: Set<JointID> = [],
                    confirmHighRisk: Bool = false,
                    knownPose: [JointID: Int]? = nil) {
            self.page = page
            self.mask = mask
            self.confirmHighRisk = confirmHighRisk
            self.knownPose = knownPose
        }
    }

    /// 보내지 않은 이유.
    public enum Refusal: Equatable, Sendable {
        /// 게이트에 하드 소견이 있다 — 리포트를 사용자에게 보여 준다.
        case hardFindings(MotionGateReport)
        /// 게이트를 부르지 못했거나 리포트를 믿을 수 없다.
        case gateUnavailable(String)
        /// 보낼 관절의 현재 자세를 읽지 못했다.
        case currentPoseUnknown([JointID])
        /// 이미 다른 송신이 진행 중이다.
        case busy
        /// 마스크를 적용하면 보낼 관절이 없다.
        case nothingToSend
    }

    /// 송신 결과.
    public enum Outcome: Equatable, Sendable {
        /// 끝까지 보냈다.
        case completed(framesSent: Int, report: MotionGateReport)
        /// HighRisk — 확인을 받은 뒤 `confirmHighRisk: true` 로 다시 요청해야 한다.
        case needsConfirmation(MotionGateReport)
        /// 보내지 않았다 (버스 쓰기 0회).
        case refused(Refusal)
        /// 도중에 멈췄다 (사용자 정지 · E-STOP · 버스 교체).
        case cancelled(framesSent: Int)
        /// 쓰기 실패로 멈췄다.
        case busError(framesSent: Int, message: String)

        /// 버스에 한 번도 쓰지 않고 끝났는가.
        public var wroteNothing: Bool {
            switch self {
            case .needsConfirmation, .refused: return true
            case .completed(let n, _), .cancelled(let n), .busError(let n, _): return n == 0
            }
        }
    }

    /// 송신 중인가.
    @Published public private(set) var isRunning: Bool = false
    /// 지금 보내고 있는 step (UI 표시용).
    @Published public private(set) var currentStepIndex: Int?

    private let gate: Gate
    private var cancelRequested = false

    public init(gate: @escaping Gate = { doc, options in try MotionGate.validate(doc, options: options) }) {
        self.gate = gate
    }

    /// 진행 중인 송신을 멈춘다. 다음 프레임 전에 반영된다 — 로봇은 마지막으로 받은
    /// 목표에서 멈춘다 (토크는 건드리지 않는다. 토크를 끄는 것은 E-STOP 의 일이다).
    public func cancel() {
        cancelRequested = true
    }

    // MARK: - 페이지 실행

    /// 페이지를 처음부터 끝까지 1회 보낸다.
    ///
    /// - `shouldAbort`: 프레임마다 확인 — true 면 즉시 멈춘다 (E-STOP, 버스 교체 등).
    /// - `onFrame`: 프레임을 쓴 직후 호출 — 3D 미리보기를 따라 움직이는 용도.
    public func run(_ request: RunRequest,
                    on bus: any BusInterface,
                    shouldAbort: @MainActor () -> Bool = { false },
                    onFrame: (@MainActor (MotionFramePlan.Frame) -> Void)? = nil) async -> Outcome {
        guard !isRunning else { return .refused(.busy) }
        isRunning = true
        cancelRequested = false
        defer {
            isRunning = false
            currentStepIndex = nil
        }

        // 보낼 것만 남긴 페이지. 게이트도 이것을 본다.
        let sendPage = MotionFramePlan.masking(request.page, mask: request.mask)
        let commanded = MotionFramePlan.commandedJoints(in: sendPage)
        guard !commanded.isEmpty else { return .refused(.nothingToSend) }

        // 현재 자세 — 읽기만 한다. 모르는 관절이 하나라도 남으면 보내지 않는다.
        let pose = await Self.resolvePose(known: request.knownPose ?? [:], needed: commanded, bus: bus)
        let missing = commanded.filter { pose[$0] == nil }.sorted { $0.rawValue < $1.rawValue }
        guard missing.isEmpty else { return .refused(.currentPoseUnknown(missing)) }

        let report: MotionGateReport
        switch evaluate(page: sendPage,
                        options: MotionGateOptions(confirmRisk: request.confirmHighRisk, currentPose: pose)) {
        case .proceed(let r): report = r
        case .stop(let outcome): return outcome
        }

        let plan = MotionFramePlan.build(page: sendPage, startPose: pose, mask: request.mask)
        guard !plan.writtenJoints.isEmpty else { return .refused(.nothingToSend) }

        var sent = 0
        for frame in plan.frames {
            if cancelRequested || Task.isCancelled || shouldAbort() {
                return .cancelled(framesSent: sent)
            }
            if !frame.targets.isEmpty {
                do {
                    // 프레임당 정확히 한 번 — SYNC_WRITE 1패킷.
                    try bus.setPositions(frame.targets.map { ($0.joint, $0.raw) })
                } catch {
                    return .busError(framesSent: sent, message: Self.describe(error))
                }
                sent += 1
            }
            currentStepIndex = frame.stepIndex
            onFrame?(frame)
            if frame.dwellMs > 0 {
                // 고정 간격으로 쉰다. 쓰기가 늦어지면 재생이 늘어질 뿐, 밀린 프레임을
                // 몰아 보내 검사한 속도보다 빨라지는 일은 없다.
                try? await Task.sleep(nanoseconds: UInt64(frame.dwellMs * 1_000_000))
            }
        }
        return .completed(framesSent: sent, report: report)
    }

    // MARK: - 단일 자세 적용

    /// 자세 하나를 한 번에 보낸다 (인스펙터 "로봇에 적용", LIVE 자세 편집).
    ///
    /// 보간이 없으므로 서보는 자기 속도로 목표까지 간다. 그래서 시간 대신 **변화량**
    /// 으로 막는다: 어느 관절이든 지금 자세에서 `singlePoseMaxDeltaRaw` (60°) 넘게
    /// 떨어져 있으면 보내지 않는다. 관절 한계·자기충돌도 같은 게이트로 본다.
    ///
    /// 동기 함수다 — 슬라이더를 끄는 동안 연달아 불려도 호출 순서대로 나간다.
    public func applyPose(_ pose: RobotPose,
                          mask: Set<JointID> = [],
                          knownPose: [JointID: Int] = [:],
                          on bus: any BusInterface) -> Outcome {
        guard !isRunning else { return .refused(.busy) }

        // play_time 255 (2040 ms) 는 "시간은 모른다" 는 자리표시다. 속도 규칙이
        // 끼어들지 않게 길게 두고, 판정은 entry_max_delta_raw 가 한다.
        let step = MotionStep.from(pose: pose, playMs: 255 * 8, pauseMs: 0)
        let sendPage = MotionFramePlan.masking(
            MotionPage(id: 1, name: "single pose", steps: [step]), mask: mask)
        let commanded = MotionFramePlan.commandedJoints(in: sendPage)
        guard !commanded.isEmpty else { return .refused(.nothingToSend) }

        var current = knownPose.filter { commanded.contains($0.key) }
        for j in commanded where current[j] == nil {
            if let state = try? bus.readState(j) { current[j] = Int(state.presentPosition) }
        }
        let missing = commanded.filter { current[$0] == nil }.sorted { $0.rawValue < $1.rawValue }
        guard missing.isEmpty else { return .refused(.currentPoseUnknown(missing)) }

        let report: MotionGateReport
        switch evaluate(page: sendPage,
                        options: MotionGateOptions(confirmRisk: false,
                                                   currentPose: current,
                                                   entryMaxDeltaRaw: Self.singlePoseMaxDeltaRaw)) {
        case .proceed(let r): report = r
        case .stop(let outcome): return outcome
        }

        let targets: [(JointID, UInt16)] = commanded
            .sorted { $0.rawValue < $1.rawValue }
            .compactMap { j in
                MotionFramePlan.validTarget(step.raw(for: j)).map { (j, $0) }
            }
        do {
            try bus.setPositions(targets)
        } catch {
            return .busError(framesSent: 0, message: Self.describe(error))
        }
        return .completed(framesSent: 1, report: report)
    }

    // MARK: - 내부

    private enum Evaluation {
        case proceed(MotionGateReport)
        case stop(Outcome)
    }

    /// 게이트 호출 + 판정 해석. 여기서 `.proceed` 가 나오지 않으면 호출자는 쓰지 않는다.
    private func evaluate(page: MotionPage, options: MotionGateOptions) -> Evaluation {
        let report: MotionGateReport
        do {
            report = try gate(MotionDoc(pages: [page]), options)
        } catch {
            return .stop(.refused(.gateUnavailable(Self.describe(error))))
        }
        if report.isBlocked {
            // 확인으로 풀 수 있는 것은 "HighRisk 확인 요구뿐" 일 때 하나다.
            if report.isBlockedOnlyByHighRiskConfirmation {
                return .stop(.needsConfirmation(report))
            }
            return .stop(.refused(.hardFindings(report)))
        }
        // 현재 자세를 넘겼는데 게이트가 진입을 보지 않았다면 뭔가 어긋난 것 —
        // "진입 소견 없음" 을 "안전" 으로 읽지 않는다.
        guard report.entryChecked else {
            return .stop(.refused(.gateUnavailable("gate did not check the entry transition")))
        }
        return .proceed(report)
    }

    /// 아는 자세에, 모르는 관절만 버스에서 읽어 채운다. 쓰기는 없다.
    /// 읽기는 관절당 왕복이라 느릴 수 있어 MainActor 밖에서 한다.
    private nonisolated static func resolvePose(known: [JointID: Int],
                                                needed: Set<JointID>,
                                                bus: any BusInterface) async -> [JointID: Int] {
        var pose = known.filter { needed.contains($0.key) }
        let toRead = needed.filter { pose[$0] == nil }.sorted { $0.rawValue < $1.rawValue }
        guard !toRead.isEmpty else { return pose }
        let read: [JointID: Int] = await Task.detached(priority: .userInitiated) {
            var out: [JointID: Int] = [:]
            for j in toRead {
                if let state = try? bus.readState(j) { out[j] = Int(state.presentPosition) }
            }
            return out
        }.value
        pose.merge(read) { old, _ in old }
        return pose
    }

    private nonisolated static func describe(_ error: Error) -> String {
        if let forge = error as? ForgeError { return forge.localizedDescription }
        return String(describing: error)
    }
}

// MARK: - 사용자에게 보여 줄 문구

extension MotionExecutor.Refusal {
    /// 거부 사유 한 줄 (한국어).
    public var koreanSummary: String {
        switch self {
        case .hardFindings(let report):
            return "안전 검사에서 \(report.hardFindings.count)건이 걸려 로봇으로 보내지 않았습니다."
        case .gateUnavailable(let why):
            return "안전 검사를 실행할 수 없어 로봇으로 보내지 않았습니다. (\(why))"
        case .currentPoseUnknown(let joints):
            let names = joints.prefix(3).map(\.koreanLabel).joined(separator: ", ")
            let more = joints.count > 3 ? " 외 \(joints.count - 3)개" : ""
            return "로봇의 지금 자세를 읽지 못해 보내지 않았습니다: \(names)\(more)"
        case .busy:
            return "이미 다른 동작을 보내는 중입니다."
        case .nothingToSend:
            return "보낼 관절이 없습니다 (모두 제외됐거나 비어 있는 동작)."
        }
    }

    /// 함께 보여 줄 게이트 리포트 (있으면).
    public var report: MotionGateReport? {
        if case .hardFindings(let report) = self { return report }
        return nil
    }
}
