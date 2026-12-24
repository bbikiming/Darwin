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
///    전이를 검사하고, 보간도 거기서 출발한다. 지금 자세는 **보내기 직전에 버스에서
///    읽는다** — 호출자가 넘기는 캐시는 받지 않는다 (텔레메트리 캐시는 기본 cadence
///    에서 20 관절 중 4개만 갱신되고 나머지는 재연결 때까지 묵는다). 읽지 못했거나
///    0...4095 밖의 값이면 보내지 않는다.
/// 4. **관절 마스크.** 마스크된 ID 에는 쓰지 않는다 (게이트도 보낼 것만 본다).
/// 5. **프레임당 쓰기 1회.** `bus.setPositions` (SYNC_WRITE 1패킷) 한 번.
///    단일 관절 `setPosition` 은 부르지 않는다.
/// 6. **인터록.** `shouldAbort` (E-STOP 래치·버스 교체 등)가 true 면 시작하지 않고,
///    실행 중이면 다음 쓰기 전에 멈춘다. 기본값이 없다 — 호출자가 빠뜨릴 수 없다.
///
/// # 보장하지 않는 것 (실기 확인 필요)
///
/// - SYNC_WRITE 는 status 응답이 없다. 20회 개별 쓰기와 달리 관절별 실패를 알 수
///   없고, 관절이 목표를 받는 시점도 달라진다 (20개가 한 패킷으로 동시에). 실제
///   동작 차이는 로봇 없이는 측정할 수 없다.
/// - 프레임 간격은 `Task.sleep` 이다. 각 프레임은 자기 몫의 시간을 **기다린 뒤에**
///   쓰므로 step 의 목표에 닿는 시각은 play_time 보다 이를 수 없다 (늦을 수는 있다).
///   다만 게이트가 보는 것은 step 평균 속도고, step 안의 cubic ease 는 순간 최대가
///   평균의 3배다.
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

    /// 두 관절 자기충돌 규칙(팔-머리: 어깨 pitch + 팔꿈치)의 짝.
    ///
    /// 한쪽만 보내는 송신(다른 쪽은 마스크됐거나 INVALID)에서도 금지 자세가 될 수
    /// 있다 — 로봇의 어깨가 실제로 −100° 에 있는데 팔꿈치만 +100° 로 굽히는 경우.
    /// 그래서 보내지 않는 짝의 **현재 위치도 읽어** 게이트에 넘긴다 (읽기만 한다).
    static let collisionPartner: [JointID: JointID] = [
        .rShoulderPitch: .rElbow, .rElbow: .rShoulderPitch,
        .lShoulderPitch: .lElbow, .lElbow: .lShoulderPitch,
    ]

    /// 현재 위치를 알아야 하는 관절 = 보낼 관절 + 그 관절의 자기충돌 짝.
    static func jointsToRead(for commanded: Set<JointID>) -> Set<JointID> {
        commanded.union(commanded.compactMap { collisionPartner[$0] })
    }

    /// 송신 요청.
    public struct RunRequest: Sendable {
        public var page: MotionPage
        /// 쓰지 않을 관절.
        public var mask: Set<JointID>
        /// 사용자가 HighRisk 실행을 **이 요청에 대해** 확인했다.
        public var confirmHighRisk: Bool

        public init(page: MotionPage,
                    mask: Set<JointID> = [],
                    confirmHighRisk: Bool = false) {
            self.page = page
            self.mask = mask
            self.confirmHighRisk = confirmHighRisk
        }
    }

    /// 보내지 않은 이유.
    public enum Refusal: Error, Equatable, Sendable {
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
        /// 인터록이 걸려 있다 — E-STOP 래치, 버스 교체, 보행 중 등.
        case interlocked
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
    /// - `shouldAbort`: 인터록. 시작할 때와 쓰기 직전마다 확인한다 — true 면 시작하지
    ///   않거나 즉시 멈춘다 (E-STOP, 버스 교체 등). 기본값을 두지 않았다: 빠뜨리면
    ///   컴파일이 안 된다.
    /// - `onFrame`: 프레임을 쓴 직후 호출 — 3D 미리보기를 따라 움직이는 용도.
    public func run(_ request: RunRequest,
                    on bus: any BusInterface,
                    shouldAbort: @MainActor () -> Bool,
                    onFrame: (@MainActor (MotionFramePlan.Frame) -> Void)? = nil) async -> Outcome {
        guard !isRunning else { return .refused(.busy) }
        guard !shouldAbort() else { return .refused(.interlocked) }
        // 시작도 하기 전에 취소된 Task (화면을 떠남 등) — 버스를 읽지도 않는다.
        guard !Task.isCancelled else { return .cancelled(framesSent: 0) }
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
        // (보낼 관절의 자기충돌 짝도 읽는다 — 그 위치를 모르면 충돌을 판단할 수 없다.)
        let needed = Self.jointsToRead(for: commanded)
        let pose = await Self.readPose(of: needed, bus: bus)
        let missing = needed.filter { pose[$0] == nil }.sorted { $0.rawValue < $1.rawValue }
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
            if frame.waitBeforeMs > 0 {
                // 먼저 기다리고 쓴다 — 프레임 i 는 i × 간격에 나간다. 쓰기가 늦어지면
                // 재생이 늘어질 뿐, 밀린 프레임을 몰아 보내는 일은 없다.
                // (취소되면 sleep 이 바로 돌아오고 아래 검사에서 멈춘다.)
                try? await Task.sleep(nanoseconds: UInt64(frame.waitBeforeMs * 1_000_000))
            }
            // 쓰기 직전 — 여기서 걸리면 이 프레임부터는 나가지 않는다.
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
        }
        if plan.tailPauseMs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(plan.tailPauseMs * 1_000_000))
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
    /// - `safetyClass`: 이 자세가 속한 **페이지의** 안전 분류. HighRisk 페이지의
    ///   키프레임은 한 장씩 보내도 HighRisk 다 — `confirmHighRisk` 없이는
    ///   `.needsConfirmation` 만 돌려준다. (종전에는 자세를 Safe 페이지로 감싸서
    ///   킥 페이지의 키프레임을 확인 없이 하나씩 보낼 수 있었다.)
    /// - `shouldAbort`: 인터록 (E-STOP 래치 등). true 면 쓰지 않는다. E-STOP 뒤에
    ///   goal position 을 쓰면 서보 토크가 다시 켜질 수 있다 — 기본값이 없다.
    ///
    /// 현재 자세는 매번 버스에서 읽는다. 동기 함수다 — 슬라이더를 끄는 동안 연달아
    /// 불려도 호출 순서대로 나간다 (읽기 최대 20회 + 쓰기 1회. 종전의 status 응답
    /// 있는 개별 쓰기 20회와 같은 규모의 왕복이다).
    public func applyPose(_ pose: RobotPose,
                          mask: Set<JointID> = [],
                          safetyClass: MotionSafetyClass = .safe,
                          confirmHighRisk: Bool = false,
                          on bus: any BusInterface,
                          shouldAbort: @MainActor () -> Bool) -> Outcome {
        guard !isRunning else { return .refused(.busy) }
        guard !shouldAbort() else { return .refused(.interlocked) }

        // play_time 255 (2040 ms) 는 "시간은 모른다" 는 자리표시다. 속도 규칙이
        // 끼어들지 않게 길게 두고, 판정은 entry_max_delta_raw 가 한다.
        let step = MotionStep.from(pose: pose, playMs: 255 * 8, pauseMs: 0)
        let sendPage = MotionFramePlan.masking(
            MotionPage(id: 1, name: "single pose", steps: [step], safetyClass: safetyClass),
            mask: mask)
        let commanded = MotionFramePlan.commandedJoints(in: sendPage)
        guard !commanded.isEmpty else { return .refused(.nothingToSend) }

        let needed = Self.jointsToRead(for: commanded)
        var current: [JointID: Int] = [:]
        for j in needed {
            if let raw = Self.presentPosition(of: j, bus: bus) { current[j] = raw }
        }
        let missing = needed.filter { current[$0] == nil }.sorted { $0.rawValue < $1.rawValue }
        guard missing.isEmpty else { return .refused(.currentPoseUnknown(missing)) }

        let report: MotionGateReport
        switch evaluate(page: sendPage,
                        options: MotionGateOptions(confirmRisk: confirmHighRisk,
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

    // MARK: - 보내지 않고 검사만

    /// 로봇 없이 페이지를 게이트에 통과시킨다 — 버스를 읽지도 쓰지도 않는다.
    ///
    /// 종전에는 검사 결과를 보려면 로봇을 연결하고 실제로 보내 봐야 했다 (연결이
    /// 없으면 터미널의 `cargo run … synth validate` 가 유일한 길). 현재 자세가
    /// 없으므로 진입 전이는 보지 못한다 — 리포트의 `entryChecked` 가 false 다.
    /// `mask` 는 송신과 같은 의미: 보낼 관절만 검사한다.
    public func inspect(_ page: MotionPage, mask: Set<JointID> = []) -> Result<MotionGateReport, Refusal> {
        do {
            return .success(try gate(MotionDoc(pages: [MotionFramePlan.masking(page, mask: mask)]),
                                     MotionGateOptions()))
        } catch {
            return .failure(.gateUnavailable(Self.describe(error)))
        }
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

    /// 관절 하나의 present position. 읽기 실패 **또는 0...4095 밖의 값** 이면 nil.
    ///
    /// 범위 밖 값(멀티턴 모드, 깨진 읽기)을 "아는 자세" 로 받으면, 게이트는 그 관절의
    /// 진입을 보지 못하는데 프레임 계획은 그 값에서 보간을 시작한다 — 첫 프레임부터
    /// 한계로 clamp 된 목표가 나간다. 모르는 것으로 치고 보내지 않는다.
    private nonisolated static func presentPosition(of joint: JointID, bus: any BusInterface) -> Int? {
        guard let state = try? bus.readState(joint) else { return nil }
        let raw = Int(state.presentPosition)
        return (0...4095).contains(raw) ? raw : nil
    }

    /// 필요한 관절의 현재 자세를 버스에서 읽는다. 쓰기는 없다.
    /// 읽기는 관절당 왕복이라 느릴 수 있어 MainActor 밖에서 한다.
    private nonisolated static func readPose(of needed: Set<JointID>,
                                             bus: any BusInterface) async -> [JointID: Int] {
        let toRead = needed.sorted { $0.rawValue < $1.rawValue }
        return await Task.detached(priority: .userInitiated) {
            var out: [JointID: Int] = [:]
            for j in toRead {
                if let raw = presentPosition(of: j, bus: bus) { out[j] = raw }
            }
            return out
        }.value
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
        case .interlocked:
            return "비상정지(E-STOP) 상태이거나, 연결이 바뀌었거나, 보행·자동 기립·자세 이동 중이라 로봇으로 보내지 않았습니다."
        }
    }

    /// 함께 보여 줄 게이트 리포트 (있으면).
    public var report: MotionGateReport? {
        if case .hardFindings(let report) = self { return report }
        return nil
    }
}
