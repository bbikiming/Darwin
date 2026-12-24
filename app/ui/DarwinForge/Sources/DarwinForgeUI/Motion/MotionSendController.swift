import Foundation
import ForgeCore

/// 인터록 판정에 필요한 연결 상태. `ConnectionStore` 가 채택한다 (아래 extension).
///
/// 프로토콜로 뺀 이유는 테스트다 — E-STOP 래치·버스 교체·보행 중 세 조건을
/// `ConnectionStore` 전체(와 보행 세션)를 띄우지 않고 확인하려고.
@MainActor
public protocol MotionSendInterlockSource: AnyObject {
    /// E-STOP 래치가 걸려 있다.
    var emergencyStopActive: Bool { get }
    /// 지금 연결된 버스 (재연결하면 다른 인스턴스가 된다).
    var bus: (any BusInterface)? { get }
    /// 같은 버스의 서보를 **다른 무언가가 움직이고 있다** — 보행 스트리밍, 넘어짐 뒤 자동
    /// 기립, 부드러운 자세 이동. (이름은 처음 조건이 보행뿐이던 때의 것.)
    var motionSendWalkActive: Bool { get }
}

extension ConnectionStore: MotionSendInterlockSource {
    public var motionSendWalkActive: Bool {
        Self.motionSendBlockedByOtherWriter(
            walkActive: walkSession?.isWalkActive ?? false,
            recoveryPhase: walkSession?.autoRecoveryPhase ?? .idle,
            movingPose: isMovingPose)
    }

    /// 인터록의 "다른 송신자" 항. 순수 함수로 둔 것은 조건 조합을 `ConnectionStore` 와
    /// 보행 세션을 띄우지 않고 테스트하려고.
    ///
    /// - `walkActive` 만으로는 부족하다: 자동 기립 중에는 `isWalkActive` 가 false 다
    ///   (E-STOP 위임 조건이 `isWalkActive || autoRecoveryPhase != .idle` 인 이유와 같다).
    ///   기립 모션은 `bus.motionPlaySlot` 으로 serialLock 을 거치지 않고 나가므로, 여기서
    ///   막지 않으면 Motion Studio 프레임과 기립 모션이 같은 서보에 번갈아 쓴다.
    /// - `.done`(2초 표시) · `.failed`(RECOVER 전까지 유지)도 막는다 — motorGate 와 같은 기준.
    /// - `movingPose`: `applyPoseSmoothly` 가 진행 중 (Motion Studio 송신은 이 경로를 쓰지
    ///   않으므로 자기 자신을 막지 않는다).
    nonisolated static func motionSendBlockedByOtherWriter(
        walkActive: Bool,
        recoveryPhase: AutoFallRecovery.RecoveryPhase,
        movingPose: Bool
    ) -> Bool {
        walkActive || recoveryPhase != .idle || movingPose
    }
}

/// Motion Studio 의 로봇 송신 **흐름** — 실행 Task 의 수명, 정지, HighRisk 확인,
/// 거부·권고 표시.
///
/// `MotionExecutor` 가 "무엇을 어떻게 쓰는가" 라면 이쪽은 "언제 시작하고 언제 반드시
/// 멈추는가" 다. 처음에는 이 흐름이 `MotionStudioView` 안에 있었고, 그래서 테스트할
/// 수 없었다. 리뷰에서 나온 문제가 전부 여기였다:
///
/// - 실행 Task 가 view 보다 오래 살았다 — 다른 탭으로 가면 정지 버튼은 사라졌는데
///   프레임은 계속 나갔다. 지금은 `viewDisappeared()` 가 멈추고, 그것이 불리지
///   않더라도 이 객체가 해제되면 Task 가 취소된다 (Task 는 이 객체를 붙잡지 않는다).
/// - Space(재생/일시정지)가 로봇 실행을 멈추지 못했다 → `playPauseAction`.
/// - E-STOP 뒤에 슬라이더를 건드리면 goal position 이 나갔다 → 인터록이 필수 인자.
/// - HighRisk 페이지의 키프레임을 "로봇에 적용" 으로 확인 없이 보낼 수 있었다.
@MainActor
public final class MotionSendController: ObservableObject {

    public typealias Interlock = @MainActor () -> Bool
    public typealias FrameHandler = @MainActor (MotionFramePlan.Frame) -> Void

    /// 확인을 기다리는 자세 한 장.
    public struct PoseRequest {
        public let pose: RobotPose
        public let mask: Set<JointID>
        let page: PageKey?
        public let safetyClass: MotionSafetyClass
    }

    /// HighRisk 확인을 기다리는 송신.
    public enum PendingConfirmation {
        case run(MotionExecutor.RunRequest)
        case pose(PoseRequest)
    }

    /// 재생/일시정지 버튼(Space)이 할 일.
    public enum PlayPauseAction: Equatable {
        /// 로봇으로 보내는 중 — 멈춘다.
        case stopRobotRun
        /// 미리보기 재생 중 — 일시정지.
        case pausePreview
        /// 아무것도 재생 중이 아니다 — 재생 시작.
        case startPlayback
    }

    /// ▶ 재생이 갈 곳.
    public enum PlaybackRoute: Equatable {
        /// 로봇 실행 중 — 미리보기도 새 실행도 시작하지 않는다.
        case none
        /// LIVE — 로봇으로 보낸다.
        case robot
        /// 화면 미리보기만.
        case preview
    }

    /// HighRisk 자세 확인의 유효 범위 — 같은 페이지.
    struct PageKey: Equatable {
        let id: UInt8
        let name: String
        init(_ page: MotionPage) {
            id = page.id
            name = page.name
        }
    }

    /// 로봇으로 페이지를 보내는 중 (시작 요청 직후부터 Task 가 끝날 때까지).
    @Published public private(set) var isSending = false
    /// 보여 줄 검사 결과 (거부 사유 또는 "검사" 버튼의 결과). nil = sheet 닫힘.
    @Published public var sheet: MotionGateSheet?
    /// HighRisk 확인 대기. nil = 확인 dialog 닫힘.
    @Published public private(set) var pendingConfirmation: PendingConfirmation?
    /// 보낸 뒤 알려 줄 권고 소견 한 줄. 막지 않는 소견이 조용히 사라지지 않게.
    @Published public private(set) var notice: String?
    /// 쓰기 실패 메시지.
    @Published public var busError: String?

    public let executor: MotionExecutor
    private var runTask: Task<Void, Never>?
    /// HighRisk 자세 송신을 사용자가 확인한 페이지. 다른 페이지의 자세를 보내거나
    /// 화면을 떠나면 지운다.
    private var confirmedPosePage: PageKey?

    public init(executor: MotionExecutor? = nil) {
        self.executor = executor ?? MotionExecutor()
    }

    deinit {
        // view 가 사라졌는데 `viewDisappeared()` 가 불리지 않은 경우의 마지막 방어선.
        // Task 는 self 를 약하게만 잡으므로 여기까지 온다. `Task.cancel()` 은 thread-safe.
        runTask?.cancel()
    }

    // MARK: - 판정 (순수)

    /// 재생/일시정지 버튼(Space)의 동작. 로봇 실행이 우선이다 — 로봇이 움직이는
    /// 동안 이 키는 "멈춤" 이어야 한다.
    public nonisolated static func playPauseAction(robotRunActive: Bool,
                                                   previewPlaying: Bool) -> PlayPauseAction {
        if robotRunActive { return .stopRobotRun }
        return previewPlaying ? .pausePreview : .startPlayback
    }

    /// ▶ 재생이 갈 곳. 로봇으로 보내는 중에는 어디로도 가지 않는다 (미리보기를 같이
    /// 돌리면 3D 화면을 두 곳에서 움직인다).
    public func playbackRoute(live: Bool, hasBus: Bool) -> PlaybackRoute {
        if isSending { return .none }
        return (live && hasBus) ? .robot : .preview
    }

    /// 표준 인터록: E-STOP 래치, 버스 교체, 보행 중, 또는 연결 상태를 물어볼 곳이
    /// 없어진 경우에 true (= 보내지 않는다).
    public static func interlock(for source: any MotionSendInterlockSource,
                                 bus: any BusInterface) -> Interlock {
        { [weak source] in
            guard let source else { return true }
            return source.emergencyStopActive || source.bus !== bus || source.motionSendWalkActive
        }
    }

    // MARK: - 페이지 실행

    /// 페이지를 처음부터 끝까지 1회 보낸다 ("로봇에 실행", LIVE ▶).
    public func runPage(_ page: MotionPage,
                        mask: Set<JointID>,
                        on bus: any BusInterface,
                        interlock: @escaping Interlock,
                        onFrame: FrameHandler? = nil) {
        start(MotionExecutor.RunRequest(page: page, mask: mask),
              on: bus, interlock: interlock, onFrame: onFrame)
    }

    private func start(_ request: MotionExecutor.RunRequest,
                       on bus: any BusInterface,
                       interlock: @escaping Interlock,
                       onFrame: FrameHandler?) {
        guard !isSending else { return }
        isSending = true
        notice = nil
        stopRequestedByUser = false
        let executor = self.executor
        runTask = Task { @MainActor [weak self] in
            let outcome = await executor.run(request, on: bus, shouldAbort: interlock, onFrame: onFrame)
            self?.finishRun(outcome, request: request)
        }
    }

    private func finishRun(_ outcome: MotionExecutor.Outcome, request: MotionExecutor.RunRequest) {
        isSending = false
        runTask = nil
        switch outcome {
        case .needsConfirmation:
            pendingConfirmation = .run(request)
        case .completed(_, let report):
            notice = Self.advisoryNotice(report)
        case .cancelled where !stopRequestedByUser:
            // 사용자가 멈춘 것이 아니다 — 인터록이 도중에 끊었다. 종전에는 아무 안내 없이
            // 끝나서 "다 보냈다" 와 구분되지 않았다 (통합 리뷰, 2026-12).
            notice = Self.interlockAbortNotice
        default:
            present(outcome)
        }
    }

    /// 실행 도중 인터록(E-STOP · 연결 변경 · 보행/자동 기립/자세 이동)이 끊었을 때의 안내.
    static let interlockAbortNotice =
        "실행이 도중에 중단됐어요 — 비상정지, 연결 변경, 또는 보행·자동 기립·자세 이동 때문에 나머지를 보내지 않았습니다."

    /// 진행 중인 실행을 멈춘다 (정지 버튼, Space). 다음 쓰기 전에 반영된다.
    public func stop() {
        // Task 취소와 실행기 플래그 둘 다 — Task 가 아직 `run` 에 들어가지 않았으면
        // 플래그는 `run` 시작에서 지워지므로 취소가 막고, 이미 돌고 있으면 둘 다 본다.
        stopRequestedByUser = true
        runTask?.cancel()
        executor.cancel()
    }

    /// 지금(또는 방금 끝난) 실행을 사용자가 멈췄는가 — 인터록 중단과 구분하려고.
    private var stopRequestedByUser = false

    /// 화면을 떠난다 — 실행을 멈추고, 떠 있던 확인과 자세 확인 기록을 버린다.
    public func viewDisappeared() {
        stop()
        pendingConfirmation = nil
        confirmedPosePage = nil
    }

    /// 실행 Task 가 끝날 때까지 기다린다 (테스트용).
    func waitUntilIdle() async {
        await runTask?.value
    }

    // MARK: - 자세 한 장

    /// 편집 중인 자세 하나를 보낸다 (인스펙터 "로봇에 적용", LIVE 슬라이더 편집).
    ///
    /// - `page` / `stepIndex`: 이 자세가 속한 페이지와 step. 페이지의 안전 분류가
    ///   HighRisk 면 확인을 요구하고, 그 step 에서 INVALID / TORQUE_OFF 로 표시된
    ///   관절은 보내지 않는다 (화면의 자세는 그런 관절을 2048 로 채워 보여 주지만
    ///   그것은 표시용이다).
    public func applyPose(_ pose: RobotPose,
                          of page: MotionPage?,
                          stepIndex: Int,
                          mask: Set<JointID>,
                          on bus: any BusInterface,
                          interlock: Interlock) {
        guard !isSending else { return }   // 페이지 실행 중 — 조용히 무시.
        var sendMask = mask
        if let page, page.steps.indices.contains(stepIndex) {
            sendMask.formUnion(MotionFramePlan.flaggedJoints(in: page.steps[stepIndex]))
        }
        let key = page.map(PageKey.init)
        if key != confirmedPosePage { confirmedPosePage = nil }
        let request = PoseRequest(pose: pose, mask: sendMask, page: key,
                                  safetyClass: page?.safetyClass ?? .safe)
        sendPose(request, confirmed: key != nil && key == confirmedPosePage,
                 on: bus, interlock: interlock)
    }

    private func sendPose(_ request: PoseRequest, confirmed: Bool,
                          on bus: any BusInterface, interlock: Interlock) {
        let outcome = executor.applyPose(request.pose, mask: request.mask,
                                         safetyClass: request.safetyClass,
                                         confirmHighRisk: confirmed,
                                         on: bus, shouldAbort: interlock)
        switch outcome {
        case .needsConfirmation:
            // 슬라이더를 끄는 동안에는 마지막 자세로 갱신한다 — 확인하면 그 자세가 나간다.
            // 페이지 실행 확인이 떠 있으면 건드리지 않는다.
            if case .run = pendingConfirmation { return }
            pendingConfirmation = .pose(request)
        case .completed:
            break   // 자세 한 장마다 권고를 띄우면 슬라이더를 끄는 내내 뜬다.
        default:
            present(outcome)
        }
    }

    // MARK: - HighRisk 확인

    /// 사용자가 확인했다 — 대기 중이던 송신을 확인 표시와 함께 다시 보낸다.
    public func confirmPending(on bus: any BusInterface,
                               interlock: @escaping Interlock,
                               onFrame: FrameHandler? = nil) {
        guard let pending = pendingConfirmation else { return }
        pendingConfirmation = nil
        switch pending {
        case .run(var request):
            request.confirmHighRisk = true
            start(request, on: bus, interlock: interlock, onFrame: onFrame)
        case .pose(let request):
            confirmedPosePage = request.page
            sendPose(request, confirmed: true, on: bus, interlock: interlock)
        }
    }

    /// 사용자가 취소했다 — 아무것도 보내지 않는다.
    public func cancelPending() {
        pendingConfirmation = nil
    }

    // MARK: - 보내지 않고 검사만

    /// 로봇 없이 페이지를 검사해 결과를 보여 준다 ("검사" 버튼). 버스를 건드리지 않는다.
    public func inspect(_ page: MotionPage, mask: Set<JointID>) {
        switch executor.inspect(page, mask: mask) {
        case .success(let report):
            sheet = MotionGateSheet(kind: .inspection,
                                    summary: Self.inspectionSummary(report, masked: !mask.isEmpty),
                                    report: report)
        case .failure(let refusal):
            sheet = MotionGateSheet(kind: .inspection, summary: refusal.koreanSummary, report: nil)
        }
    }

    public func dismissNotice() {
        notice = nil
    }

    // MARK: - 표시

    private func present(_ outcome: MotionExecutor.Outcome) {
        switch outcome {
        case .completed, .cancelled, .needsConfirmation, .refused(.busy):
            break
        case .refused(let refusal):
            // 슬라이더를 끄는 동안 거부가 연달아 나도 sheet 를 다시 띄우지 않는다 —
            // 이미 보여 주고 있는 이유를 사용자가 읽고 닫을 때까지 둔다.
            if sheet == nil {
                sheet = MotionGateSheet(kind: .refused, summary: refusal.koreanSummary,
                                        report: refusal.report)
            }
        case .busError(_, let message):
            busError = "로봇으로 보내는 중 오류가 났어요: \(message)"
        }
    }

    /// 보낸 뒤 알릴 권고 한 줄. "사용자가 확인함" 기록(확인된 high_risk)은 방금 본인이
    /// 누른 것이라 뺀다. 알릴 것이 없으면 nil.
    static func advisoryNotice(_ report: MotionGateReport) -> String? {
        let advisories = report.advisoryFindings.filter { $0.rule != .highRisk }
        guard let first = advisories.first else { return nil }
        let more = advisories.count > 1 ? " 외 \(advisories.count - 1)건" : ""
        return "보냈어요 · 참고: \(first.koreanDescription)\(more)"
    }

    static func inspectionSummary(_ report: MotionGateReport, masked: Bool) -> String {
        let verdict: String
        if !report.isBlocked {
            verdict = "막는 소견이 없습니다."
        } else if report.isBlockedOnlyByHighRiskConfirmation {
            verdict = "HighRisk 동작입니다 — 로봇에 보낼 때 확인을 묻습니다. 그 밖에 막는 소견은 없습니다."
        } else {
            let n = report.hardFindings.filter { $0.rule != .highRisk }.count
            verdict = "\(n)건이 걸렸습니다 — 고치기 전에는 로봇으로 보낼 수 없어요."
        }
        let scope = masked ? " (다리 제외 기준)" : ""
        return verdict + scope
            + " 지금 자세에서 첫 자세로 들어가는 전이는 로봇에 보낼 때 그 순간의 자세로 검사합니다."
    }
}
