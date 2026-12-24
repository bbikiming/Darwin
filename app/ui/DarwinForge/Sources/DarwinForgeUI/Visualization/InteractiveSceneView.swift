import AppKit
import SceneKit

/// `InteractiveSceneView` 의 좌클릭 드래그를 가로채는 대상.
public protocol SceneDragInterceptor: AnyObject {
    /// 이 지점에서 드래그를 맡을 것이면 true (이후 move/end 가 온다).
    func beginSceneDrag(at point: CGPoint, in view: SCNView) -> Bool
    func continueSceneDrag(to point: CGPoint, in view: SCNView)
    func endSceneDrag()
}

/// 커스텀 인터랙션을 가진 SCNView — Unity / Blender 스타일.
///
/// **인터랙션**
/// - 클릭+드래그 / 휠 클릭+드래그: orbit (target 중심 회전)
/// - 스페이스+드래그 / 우클릭+드래그: pan (object-drag — 드래그 방향으로 robot이 따라옴)
/// - 휠 / 트랙패드 스크롤 / 핀치: zoom
///
/// **부드러움**
/// - 60Hz 별도 타이머가 desired state와 applied state를 lerp으로 보간 → 입력이
///   거칠어도 카메라 동선은 매끄럽게.
/// - 드래그 끝나면 마지막 속도를 inertia로 점진 감속.
/// - 모든 감도는 view 크기에 정규화 (작은 창에서 한 바퀴 = 큰 창에서 한 바퀴).
public final class InteractiveSceneView: SCNView {

    // MARK: - Desired (사용자 입력의 즉각 반영) vs Applied (보간된 카메라 상태)
    //
    // 기본 시점: robot의 정면이 카메라 쪽을 향하도록.
    //
    // ROBOTIS X+(정면) → SceneKit Z-, 카메라는 SceneKit Z- 쪽에 있어야 정면을 봄.
    // 즉 azimuth = π. -0.35 차감으로 우측 isometric.
    //
    // **Sprint 16 revert** (사용자 보고: "원래 앞을 비췄는데 뒤를 비추고있어서"):
    // 한 차례 azimuth=−0.35 로 변경 시도했으나 그게 등쪽이었다 → 원본 `.pi-0.35`
    // 가 정면이었음을 확인. 카메라 azimuth 는 원본 유지.
    //
    // `defaultTarget Y` 와 rig `root.y` 는 새 walkReady (deep squat, hip ±36°
    // /knee ±53°) 자세에 맞춰 0.30→0.20, 0.345→0.265 로 정정 (floor 접지).

    /// 기본 시점: 정면(robot 가슴이 카메라 쪽) + 살짝 우측 isometric.
    /// **v1.11 (2026-05-17 사용자 재요청)**: 1.80 → 1.45 (cinema-fit). 작은 창에서도
    /// 로봇이 화면 ~45% 차지. 더 큰 frame 은 `autoDistance` 가 추가 zoom-in.
    public static let defaultAzimuth: CGFloat = .pi - 0.35
    public static let defaultElevation: CGFloat = 0.05
    public static let defaultDistance: CGFloat = 1.45
    public static let defaultTarget = SCNVector3(0, 0.20, 0)

    /// **v1.11 (2026-05-17 사용자 요청)**: frame width 기준 distance auto-fit.
    /// 사용자가 manual zoom (wheel/trackpad) 한 후엔 비활성 → manual override 우선.
    private var hasUserAdjustedZoom: Bool = false

    /// frame width 에 따른 auto distance. user override 없을 때만 적용.
    /// **공격적 zoom 범위** (재작업):
    ///   - 500pt 이하 → 1.55 (좁은 창, 약간만 가깝게)
    ///   - 800pt   → 1.30
    ///   - 1200pt  → 1.05
    ///   - 1600pt+ → 0.85 (와이드 모니터, 로봇이 화면 ~65% 차지)
    private static func autoDistance(forWidth width: CGFloat) -> CGFloat {
        if width <= 500 { return 1.55 }
        if width >= 1600 { return 0.85 }
        // 500..1600 → 1.55..0.85 선형.
        let t = (width - 500) / 1100
        return 1.55 - t * 0.70
    }

    private var desiredAzimuth:   CGFloat = InteractiveSceneView.defaultAzimuth
    private var desiredElevation: CGFloat = InteractiveSceneView.defaultElevation
    private var desiredDistance:  CGFloat = InteractiveSceneView.defaultDistance
    private var desiredTarget = InteractiveSceneView.defaultTarget

    private var azimuth:    CGFloat = InteractiveSceneView.defaultAzimuth
    private var elevation:  CGFloat = InteractiveSceneView.defaultElevation
    private var distance:   CGFloat = InteractiveSceneView.defaultDistance
    private var target = InteractiveSceneView.defaultTarget

    // MARK: - Inertia 속도

    private var azVelocity: CGFloat = 0
    private var elVelocity: CGFloat = 0
    private var distVelocity: CGFloat = 0           // 거리 배율 속도(곱셈)
    private var panVelocity = SCNVector3(0, 0, 0)   // world-space target 변화량

    // MARK: - Tunables (Unity 스타일)

    /// 한 픽셀 드래그당 회전 (라디안). View 너비로 정규화 — 1000px = 0.5 rad.
    private let orbitSensitivity: CGFloat = 0.0050

    /// 한 픽셀 드래그당 pan (m). distance에 비례. 1m 거리 + 1000px = 1m 이동.
    private let panSensitivity: CGFloat = 0.0010

    /// 휠 한 노치당 줌 비율.
    private let zoomSensitivity: CGFloat = 0.080
    private let trackpadZoomSensitivity: CGFloat = 0.012

    /// 보간/감속.
    private let smoothing: CGFloat = 0.32     // 0=정지, 1=즉시. 0.32면 한 프레임에 32% 따라감
    private let inertiaDecay: CGFloat = 0.88  // 매 프레임 감속
    private let velocityCutoff: CGFloat = 0.0005

    /// **W4 (2026-06-12)** — ViewCube/Home 프리셋 전환용 별도 smoothing.
    /// 기존 0.32 보다 느긋(0.18)해 "툭 끊기는 점프" 대신 부드러운 호를 그린다.
    /// 60fps × 0.18 이면 ~24프레임(≈0.4s) 안에 시각적으로 도달(잔차 <1.5°).
    private let transitionSmoothing: CGFloat = 0.18

    /// 프로그램적 프리셋 전환 진행 플래그. `true` 동안 tick 은 `transitionSmoothing`
    /// 으로 보간하고, 도달(epsilon) 시 해제한다. drag/scroll 같은 사용자 입력은
    /// 즉시 일반 `smoothing` 으로 복귀(전환 인터럽트).
    private var isTransitioning = false

    /// **W4 (2026-06-12)** — 턴테이블 자동 회전 (rad/s, 기본 0=off).
    /// `> 0` 이면 tick 마다 `desiredAzimuth` 를 rate/60 만큼 증가시켜 모델을
    /// 천천히 회전시킨다. **idle CPU 계약 예외**: 사용자가 명시적으로 켰을 때만
    /// 연속 tick 이 도므로 `isFullyIdle` 가 `!= 0` 을 반드시 검사한다(아래).
    /// (Timer 는 항상 60Hz 로 살아있고 `isFullyIdle` 가 body 를 게이트하므로 별도
    /// 재시작이 필요 없다 — `!= 0` 이면 다음 tick 부터 자동으로 body 가 돈다.)
    public var turntableRadPerSec: CGFloat = 0

    /// **W4 (2026-06-12)** — DOF(피사계 심도) 시네마틱 토글 (기본 off, 옵트인).
    /// Studio/Motion 의 "시네마틱" 토글에서만 켜며, **헤드리스 스냅샷 renderer 에는
    /// 미적용**(`renderImage` 는 `InteractiveSceneView` 를 만들지 않으므로 자동 제외 —
    /// 스냅샷 결정성 보존). 초점거리는 tick 에서 카메라-타깃 거리로 갱신.
    public var depthOfFieldEnabled: Bool = false {
        didSet {
            if depthOfFieldEnabled != oldValue { applyDepthOfFieldState() }
        }
    }

    /// 줌 한계.
    public var minDistance: CGFloat = 0.20
    public var maxDistance: CGFloat = 5.00

    /// 스페이스가 지금 물리적으로 눌려 있는가. 키 이벤트로 추적하지 않고 드래그 시작
    /// 시점에 직접 묻는다 — 포커스가 없어도 동작하고, 키 뗌을 놓쳐 "이동 모드"가
    /// 굳는 일이 없다. 테스트는 이 클로저를 바꿔 끼운다.
    var isSpaceHeld: () -> Bool = {
        CGEventSource.keyState(.combinedSessionState, key: 49)
    }
    /// 이번 드래그가 이동(pan)인가 — 누르는 순간에 정하고 놓을 때까지 유지.
    private var dragIsPan = false
    /// 이 뷰가 커서 스택에 올린 개수. 올린 만큼만 내린다(남의 커서를 pop 하지 않게).
    private var pushedCursorCount = 0
    /// 스페이스를 누르고 있는 동안의 손 커서를 올렸는가.
    private var spaceCursorShown = false
    private var lastDragLocation: NSPoint?
    private var isDragging: Bool { lastDragLocation != nil }

    /// 할 일이 없으면 10 Hz 로 늦추는 tick 루프(`AdaptiveTickLoop`).
    private(set) lazy var tickLoop = AdaptiveTickLoop(
        isQuiet: { [weak self] in self.map { $0.isOccluded || $0.isFullyIdle } ?? true },
        tick: { [weak self] in self?.tick() }
    )

    // MARK: - 그래픽 품질 · 렌더 절약

    /// 적용 중인 품질. nil 이면(테스트·직접 생성) 뷰 설정을 건드리지 않는다.
    private(set) var qualityProfile: ViewportQualityProfile?
    private var reduceWhileInteracting = false
    /// 조작 중이라 품질을 임시로 낮춘 상태.
    private(set) var interactionReduced = false
    /// 마지막 조작 뒤 품질을 되돌리기까지 남은 tick (60Hz 기준 15 = 0.25초).
    private var interactionHoldTicks = 0
    private static let interactionHoldDuration = 15
    /// 낮춤 상태가 바뀔 때 장면 쪽(그림자 샘플)에 알린다.
    var onInteractionReducedChange: ((Bool) -> Void)?
    /// 창이 가려져 보이지 않는 상태 — 카메라 tick 을 쉬고 프레임 상한을 1 로 낮춘다.
    private(set) var isOccluded = false
    private var occlusionObserver: NSObjectProtocol?

    // MARK: - 투영 · 초점 · 클릭 선택 · 시점 저장

    /// 직교 투영(원근 없음). 앞·옆·위 시점에서 자세를 정확히 맞출 때.
    public var orthographic = false {
        didSet {
            guard orthographic != oldValue else { return }
            pointOfView?.camera?.usesOrthographicProjection = orthographic
            applyCameraInternal()
        }
    }
    /// "초점 맞추기"가 향할 점(선택된 관절 위치). nil 을 돌려주면 로봇 전체를 맞춘다.
    var focusPointProvider: (() -> SCNVector3?)?
    /// 끌지 않고 누르기만 했을 때(4pt 미만 이동) 호출 — 모델 클릭 선택용.
    var onClickWithoutDrag: ((CGPoint) -> Void)?
    private var dragTravel: CGFloat = 0
    /// 지금 드래그를 쥐고 있는 마우스 버튼(0 좌 · 1 우 · 2 휠). 없으면 nil.
    private var dragButton: Int?
    /// 마지막 줌의 기준점 — 휠 관성도 같은 점을 기준으로 이어지게 한다.
    private var zoomAnchor: NSPoint?
    private static let clickTravelThreshold: CGFloat = 4
    /// 시점을 저장·복원할 곳. nil 이면 저장하지 않는다(테스트 기본).
    private var cameraPersistence: (defaults: UserDefaults, key: String)?
    private var cameraDirty = false

    // MARK: - Init

    public override init(frame: CGRect, options: [String: Any]? = nil) {
        super.init(frame: frame, options: options)
        configure()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    deinit {
        if let occlusionObserver { NotificationCenter.default.removeObserver(occlusionObserver) }
    }

    private func configure() {
        allowsCameraControl = false
        wantsLayer = true
        startTickLoop()
    }

    private func startTickLoop() {
        tickLoop.start()
    }

    // MARK: - First responder + key tracking

    public override var acceptsFirstResponder: Bool { true }
    public override func becomeFirstResponder() -> Bool { true }

    public override func resignFirstResponder() -> Bool {
        hideSpaceCursor()
        return super.resignFirstResponder()
    }

    // 2026-12-24: 화면에 나타날 때 스스로 포커스를 잡던 코드를 뺐다. 뷰포트가 다른
    // 컨트롤(워크랩 키보드 조종 패널 — 스페이스가 긴급 정지)의 포커스를 빼앗았다.

    /// 클릭 시 포커스를 가져와도 되는가 — 아무도 포커스를 쥐고 있지 않거나 다른
    /// 3D 뷰가 쥐고 있을 때만. 입력 칸·키보드 조종 패널의 포커스는 건드리지 않는다.
    private func claimFocusIfUnowned() {
        guard let window else { return }
        let current = window.firstResponder
        if current == nil || current === window || current is InteractiveSceneView {
            window.makeFirstResponder(self)
        }
    }

    private func pushCursor(_ cursor: NSCursor) {
        cursor.push()
        pushedCursorCount += 1
    }

    private func popCursor() {
        guard pushedCursorCount > 0 else { return }
        NSCursor.pop()
        pushedCursorCount -= 1
    }

    private func hideSpaceCursor() {
        guard spaceCursorShown else { return }
        spaceCursorShown = false
        popCursor()
    }

    public override func keyDown(with event: NSEvent) {
        tickLoop.wake()
        if event.keyCode == 49 {            // space
            // 키 반복마다 커서를 쌓지 않는다.
            if !event.isARepeat, !spaceCursorShown {
                spaceCursorShown = true
                pushCursor(.openHand)
            }
            return                          // beep 방지
        }
        // F = 초점 맞추기 (선택 관절, 없으면 로봇 전체). 수식키가 있으면 양보.
        if event.keyCode == 3,
           event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            focusOnSelection()
            return
        }
        super.keyDown(with: event)
    }

    public override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 {
            hideSpaceCursor()
            return
        }
        super.keyUp(with: event)
    }

    // MARK: - Mouse

    /// 좌클릭 드래그를 카메라보다 먼저 받을 대상(IK 핸들). 핸들을 집었을 때만 가로채고,
    /// 빈 곳을 끌면 종전대로 카메라가 돈다.
    public weak var dragInterceptor: SceneDragInterceptor?
    private var interceptedDrag = false

    public override func mouseDown(with event: NSEvent) {
        tickLoop.wake()
        let point = convert(event.locationInWindow, from: nil)
        let pan = isSpaceHeld()
        if !pan, let interceptor = dragInterceptor,
           interceptor.beginSceneDrag(at: point, in: self) {
            interceptedDrag = true
            claimFocusIfUnowned()
            return
        }
        guard beginDrag(at: point, pan: pan, button: 0) else { return }
        if pan { pushCursor(.closedHand) }
    }

    /// 뷰가 창에서 떨어질 때(탭 전환·종료) 아직 저장하지 못한 시점을 내보낸다.
    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { saveCameraIfNeeded() }
    }

    /// 창 점유 상태 추적 — 가려지면 쉬고, 다시 보이면 이어간다.
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let occlusionObserver {
            NotificationCenter.default.removeObserver(occlusionObserver)
            self.occlusionObserver = nil
        }
        guard let window else { return }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshOcclusion() }
        }
        refreshOcclusion()
        applyRenderScale()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyRenderScale()
    }

    private func refreshOcclusion() {
        setOccluded(!(window?.occlusionState.contains(.visible) ?? true))
    }

    /// 테스트 가시성 위해 internal.
    func setOccluded(_ occluded: Bool) {
        guard occluded != isOccluded else { return }
        isOccluded = occluded
        applyRenderSettings()
    }

    public override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if interceptedDrag {
            dragInterceptor?.continueSceneDrag(to: point, in: self)
            return
        }
        guard dragButton == 0 else { return }
        handleDrag(to: point)
    }

    public override func mouseUp(with event: NSEvent) {
        if interceptedDrag {
            interceptedDrag = false
            dragInterceptor?.endSceneDrag()
            return
        }
        guard dragButton == 0 else { return }
        let wasPan = dragIsPan
        let travel = dragTravel
        endDrag()
        if wasPan { popCursor() }
        if !wasPan, travel < Self.clickTravelThreshold {
            onClickWithoutDrag?(convert(event.locationInWindow, from: nil))
        }
    }

    /// 우클릭 드래그 = pan. 스페이스 없이도 한 손으로 이동할 수 있게(3D 툴 관례).
    public override func rightMouseDown(with event: NSEvent) {
        tickLoop.wake()
        guard beginDrag(at: convert(event.locationInWindow, from: nil), pan: true, button: 1)
        else { return }
        pushCursor(.closedHand)
    }

    public override func rightMouseDragged(with event: NSEvent) {
        guard dragButton == 1 else { return }
        handleDrag(to: convert(event.locationInWindow, from: nil))
    }

    public override func rightMouseUp(with event: NSEvent) {
        guard dragButton == 1 else { return }
        endDrag()
        popCursor()
    }

    /// 휠 클릭 (middle mouse button) — 사용자 요청: orbit (앞뒤·좌우 회전).
    public override func otherMouseDown(with event: NSEvent) {
        tickLoop.wake()
        guard event.buttonNumber == 2 else { super.otherMouseDown(with: event); return }
        // 휠 클릭 드래그 = orbit (사용자 요청). 스페이스 무시.
        guard beginDrag(at: convert(event.locationInWindow, from: nil), pan: false, button: 2)
        else { return }
        pushCursor(.crosshair)
    }

    public override func otherMouseDragged(with event: NSEvent) {
        guard event.buttonNumber == 2 else { super.otherMouseDragged(with: event); return }
        guard dragButton == 2 else { return }
        handleDrag(to: convert(event.locationInWindow, from: nil))
    }

    public override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2 else { super.otherMouseUp(with: event); return }
        guard dragButton == 2 else { return }
        endDrag()
        popCursor()
    }

    // MARK: - Drag core (shared between left + middle buttons)

    /// 드래그를 시작한다. 이미 다른 버튼(또는 IK 핸들)으로 끄는 중이면 무시하고 false —
    /// 두 버튼의 상태가 섞이면 끈 거리가 0 으로 되돌아가 "클릭"으로 잘못 읽힌다.
    @discardableResult
    private func beginDrag(at point: NSPoint, pan: Bool, button: Int) -> Bool {
        guard dragButton == nil, !interceptedDrag else { return false }
        dragButton = button
        zoomAnchor = nil
        lastDragLocation = point
        dragIsPan = pan
        dragTravel = 0
        claimFocusIfUnowned()
        // **W4**: 사용자 입력이 프로그램적 전환을 인터럽트 → 일반 smoothing 복귀.
        isTransitioning = false
        // 드래그 시작 시 inertia 차단.
        azVelocity = 0
        elVelocity = 0
        distVelocity = 0
        panVelocity = SCNVector3(0, 0, 0)
        return true
    }

    private func handleDrag(to point: NSPoint) {
        let forcePan = dragIsPan
        guard let last = lastDragLocation else { return }
        let dx = point.x - last.x
        let dy = point.y - last.y
        lastDragLocation = point
        dragTravel += hypot(dx, dy)
        cameraDirty = true

        let normW = max(bounds.width, 1)
        let nx = dx / normW * 1000.0
        let ny = dy / normW * 1000.0

        if forcePan {
            panInObjectDirection(nx: nx, ny: ny)
        } else {
            // orbit
            let azDelta = -nx * orbitSensitivity
            let elDelta = -ny * orbitSensitivity
            desiredAzimuth   += azDelta
            desiredElevation = clampElevation(desiredElevation + elDelta)
            azVelocity = azDelta
            elVelocity = elDelta
        }
    }

    private func endDrag() {
        lastDragLocation = nil
        dragIsPan = false
        dragButton = nil
    }

    public override func scrollWheel(with event: NSEvent) {
        tickLoop.wake()
        let raw = event.scrollingDeltaY
        let factor: CGFloat = event.hasPreciseScrollingDeltas
            ? trackpadZoomSensitivity
            : zoomSensitivity
        // 반전: 위로 스크롤 → 줌 아웃 (멀어짐), 아래로 → 줌 인 (가까워짐).
        let scale = exp(raw * factor)
        zoom(by: scale, around: convert(event.locationInWindow, from: nil))
        // 관성: 스크롤한 방향으로 조금 더 미끄러진다.
        // - 트랙패드는 시스템이 momentum 이벤트를 이미 보내므로 자체 관성을 더하지 않는다.
        // - 휠은 한 칸(8%)에 약 8% 가 더 붙어 부드럽게 멈춘다(0.12 / (1 − 0.88) ≈ 1).
        // 2026-12-24: 종전 식은 `(1 − scale)` 로 부호가 반대라, 줌 직후 반대 방향으로
        // 더 크게 튀었다(휠 한 칸: 8% 멀어졌다가 23% 가까워짐).
        if event.hasPreciseScrollingDeltas {
            distVelocity = 0
        } else {
            distVelocity = (distVelocity + (scale - 1)) * 0.12
        }
    }

    /// 트랙패드 핀치 줌 — 벌리면 가까이, 오므리면 멀리.
    public override func magnify(with event: NSEvent) {
        tickLoop.wake()
        distVelocity = 0
        zoom(by: exp(-event.magnification), around: convert(event.locationInWindow, from: nil))
    }

    /// 거리를 `scale` 배로 바꾼다. `point` 가 뷰 안이면 그 아래의 지점이 화면에서
    /// 제자리에 머물도록 타깃도 함께 옮긴다(커서 기준 줌 — 3D 툴 관례).
    func zoom(by scale: CGFloat, around point: NSPoint?) {
        isTransitioning = false        // **W4**: zoom 입력도 전환 인터럽트.
        // v1.11: 사용자가 manual zoom 한 후로는 frame-adaptive auto-fit 비활성.
        hasUserAdjustedZoom = true
        noteInteraction()
        cameraDirty = true
        zoomAnchor = point
        scaleDistance(by: scale, around: point)
    }

    /// 줌의 실제 계산 — 사용자 입력과 휠 관성(tick)이 함께 쓴다.
    private func scaleDistance(by scale: CGFloat, around point: NSPoint?) {
        let old = desiredDistance
        let new = clampDistance(old * scale)
        desiredDistance = new
        guard let point, bounds.contains(point), bounds.height > 1, old > 0,
              let cam = pointOfView else { return }
        // 타깃 평면에서 1pt 가 차지하는 길이(m). 직교 투영도 같은 식(scale = 반높이).
        let worldPerPoint = 2 * old * tan(halfFieldOfView) / bounds.height
        let dx = (point.x - bounds.midX) * worldPerPoint
        let dy = (point.y - bounds.midY) * worldPerPoint
        let keep = 1 - new / old
        let m = cam.worldTransform
        let right = SCNVector3(m.m11, m.m12, m.m13)
        let up    = SCNVector3(m.m21, m.m22, m.m23)
        desiredTarget = SCNVector3(
            desiredTarget.x + (right.x * dx + up.x * dy) * keep,
            desiredTarget.y + (right.y * dx + up.y * dy) * keep,
            desiredTarget.z + (right.z * dx + up.z * dy) * keep
        )
    }

    /// 세로 화각의 절반(라디안).
    private var halfFieldOfView: CGFloat {
        let degrees = pointOfView?.camera?.fieldOfView ?? 28
        return degrees * .pi / 360
    }

    // MARK: - 초점 맞추기

    /// 선택된 관절이 있으면 그 관절로, 없으면 로봇 전체가 들어오게 시점을 옮긴다.
    /// 보는 방향(방위·고도)은 그대로 둔다.
    public func focusOnSelection() {
        if let point = focusPointProvider?() {
            hasUserAdjustedZoom = true
            transitionTo(azimuth: azimuth, elevation: elevation,
                         distance: Self.jointFocusDistance, target: point)
        } else {
            // 전체 맞춤 — 창 폭에 맞춘 자동 거리로 돌아가고, 이후 창 크기 변화도 다시 따라간다.
            hasUserAdjustedZoom = false
            let width = bounds.width
            lastAppliedAutoFitWidth = width
            transitionTo(azimuth: azimuth, elevation: elevation,
                         distance: width > 10 ? Self.autoDistance(forWidth: width) : Self.defaultDistance,
                         target: Self.defaultTarget)
        }
    }

    /// 관절 하나에 초점을 맞출 때의 거리(m).
    static let jointFocusDistance: CGFloat = 0.55

    // MARK: - 그래픽 품질 적용

    /// 품질 단계의 뷰 쪽 파라미터(안티앨리어싱·프레임·해상도·통계 막대)를 적용한다.
    public func applyQuality(_ profile: ViewportQualityProfile,
                             showStatistics: Bool,
                             reduceWhileInteracting: Bool) {
        qualityProfile = profile
        self.reduceWhileInteracting = reduceWhileInteracting
        if showsStatistics != showStatistics { showsStatistics = showStatistics }
        if !reduceWhileInteracting { setInteractionReduced(false) }
        applyRenderSettings()
        applyRenderScale()
    }

    private func applyRenderSettings() {
        guard let profile = qualityProfile else { return }
        let aa: SCNAntialiasingMode = interactionReduced ? .none : profile.antialiasing
        if antialiasingMode != aa { antialiasingMode = aa }
        // 가려진 창은 초당 1프레임이면 충분하다(0 은 "기본값"을 뜻해 쓸 수 없다).
        let fps = isOccluded ? 1 : profile.framesPerSecond
        if preferredFramesPerSecond != fps { preferredFramesPerSecond = fps }
    }

    /// "낮음"은 Retina 배율을 무시하고 1배로 그린다.
    private func applyRenderScale() {
        guard let profile = qualityProfile, let layer else { return }
        let native = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
        let scale = profile.halfResolution ? 1 : native
        if layer.contentsScale != scale { layer.contentsScale = scale }
    }

    /// 사용자가 방금 조작했다 — 조작 중 품질 낮추기의 유지 시간을 다시 잰다.
    private func noteInteraction() {
        interactionHoldTicks = Self.interactionHoldDuration
    }

    private func setInteractionReduced(_ reduced: Bool) {
        guard reduced != interactionReduced else { return }
        interactionReduced = reduced
        applyRenderSettings()
        onInteractionReducedChange?(reduced)
    }

    /// tick 마다 — 조작 중이면 낮추고, 움직임이 멎고 0.25초가 지나면 되돌린다.
    private func updateInteractionReduction() {
        // 실제로 끌고 있을 때만(누르기만 한 클릭은 제외). IK 핸들 드래그도 포함.
        let dragging = interceptedDrag || (isDragging && dragTravel >= Self.clickTravelThreshold)
        // 손을 뗀 뒤에도 관성으로 카메라가 움직이는 동안은 낮춘 채로 둔다.
        let coasting = azVelocity != 0 || elVelocity != 0 || distVelocity != 0
            || panVelocity.x != 0 || panVelocity.y != 0 || panVelocity.z != 0
        if dragging || coasting {
            interactionHoldTicks = Self.interactionHoldDuration
        } else if interactionHoldTicks > 0 {
            interactionHoldTicks -= 1
        }
        guard reduceWhileInteracting else { return }
        setInteractionReduced(dragging || interactionHoldTicks > 0)
    }

    // MARK: - 시점 저장

    /// 시점을 `defaults[key]` 에 저장·복원하게 한다. 저장된 값이 있으면 즉시 적용.
    public func enableCameraPersistence(defaults: UserDefaults, key: String) {
        cameraPersistence = (defaults, key)
        guard let saved = defaults.array(forKey: key) as? [Double], saved.count == 7,
              saved.allSatisfy(\.isFinite) else { return }
        desiredAzimuth = CGFloat(saved[0])
        desiredElevation = clampElevation(CGFloat(saved[1]))
        desiredDistance = clampDistance(CGFloat(saved[2]))
        desiredTarget = SCNVector3(saved[3], saved[4], saved[5])
        hasUserAdjustedZoom = saved[6] != 0
        isTransitioning = false
        applyCamera()
    }

    private func saveCameraIfNeeded() {
        guard cameraDirty else { return }
        cameraDirty = false
        guard let (defaults, key) = cameraPersistence else { return }
        defaults.set([Double(desiredAzimuth), Double(desiredElevation), Double(desiredDistance),
                      Double(desiredTarget.x), Double(desiredTarget.y), Double(desiredTarget.z),
                      hasUserAdjustedZoom ? 1 : 0], forKey: key)
    }

    /// 테스트·진단용 — 사용자 입력이 반영된 목표 거리.
    var desiredDistanceForTesting: CGFloat { desiredDistance }
    /// 테스트용 — 휠 한 칸이 남기는 관성만 건다(`scrollWheel` 의 뒷부분과 같은 식).
    func scrollWheelInertiaForTesting(scale: CGFloat, precise: Bool) {
        distVelocity = precise ? 0 : (distVelocity + (scale - 1)) * 0.12
    }
    /// 테스트용 — 타이머 없이 한 프레임 진행.
    func tickForTesting() { tick() }

    /// **v1.11 (2026-05-17 사용자 요청)**: frame width 변경 시 distance auto-fit.
    /// macOS HSplitView drag 으로 detail 폭이 늘어나면 로봇이 가운데 작게 보이지 않게
    /// distance 를 자동으로 줄여서 (zoom in) 빈 영역 해소. 사용자가 한 번이라도
    /// manual zoom 한 후엔 override 됨 (`hasUserAdjustedZoom`).
    public override func setFrameSize(_ newSize: NSSize) {
        tickLoop.wake()
        super.setFrameSize(newSize)
        guard !hasUserAdjustedZoom else { return }
        let target = Self.autoDistance(forWidth: newSize.width)
        // tick loop 가 smoothing 으로 따라감 (즉시 jerk 없음).
        desiredDistance = clampDistance(target)
    }

    // MARK: - Pan helpers

    /// Pan — 좌우는 viewport-drag, 상하는 object-drag (사용자 요청 비대칭 반전).
    private func panInObjectDirection(nx: CGFloat, ny: CGFloat) {
        guard let cam = pointOfView else { return }
        let m = cam.worldTransform
        let right = SCNVector3(m.m11, m.m12, m.m13)
        let up    = SCNVector3(m.m21, m.m22, m.m23)
        let factor = panSensitivity * desiredDistance
        let mx = -nx * factor      // 좌우: viewport-drag (그대로)
        let my = -ny * factor      // 상하: 반전 (사용자 요청 — drag 방향과 같이 robot 움직임)
        let dt = SCNVector3(
            right.x * mx + up.x * my,
            right.y * mx + up.y * my,
            right.z * mx + up.z * my
        )
        desiredTarget = SCNVector3(
            desiredTarget.x + dt.x,
            desiredTarget.y + dt.y,
            desiredTarget.z + dt.z
        )
        panVelocity = dt
    }

    // MARK: - 60Hz tick (smoothing + inertia)

    /// **v1.11 (2026-05-17)**: frame width auto-fit 의 last applied snapshot.
    /// `tick` 에서 5pt 이상 변경 감지하면 `desiredDistance` 업데이트 (`setFrameSize`
    /// 가 SwiftUI Representable 라이프사이클에서 안정적으로 호출되지 않을 수도 있어서
    /// 60Hz tick 가 source of truth — 강력한 보장).
    private var lastAppliedAutoFitWidth: CGFloat = -1

    /// **v1.14.8.1 (2026-05-21) — critic HIGH fix**: idle early-return.
    /// 종전: 60Hz Timer 가 view init 시 무조건 시작 → 미연결/정지 상태에서도
    ///       60 wake-ups/s × applyCameraInternal (SCNTransaction begin/commit) 실행.
    ///       app-wide idle CPU floor 의 가장 큰 원인.
    /// 신규: 모든 velocity 0 + applied==desired + auto-fit width 동일 = "변화 없음" →
    ///       tick body 전체 skip. Timer.fire wake 자체는 남지만 (~5µs/tick) CPU 작업
    ///       (~50-100µs/tick) 의 95%+ 절감. 사용자가 drag / scroll 시 즉시 복귀.
    /// **v1.14.8.2 (2026-05-21) — 2차 code-reviewer HIGH fix**: epsilon 비교.
    /// 종전 `==` 는 smoothing snap (line 336-358 cutoff 0.0008 → 직접 assign) 덕분에
    /// 작동했으나 fragile — cutoff 변경 또는 외부 desired-set 시 영구 non-idle 위험.
    /// 신규: epsilon = cutoff (0.0008) 와 일관. 동일 효과 + 방어적.
    private static let idleEpsilon: CGFloat = 0.0008
    /// **W4 (2026-06-12)**: 턴테이블이 켜져 있으면 절대 idle 이 아니다 — `desiredAzimuth`
    /// 를 매 tick 증가시켜야 하므로 idle skip 과 정면 충돌. **반드시** 이 조건 선행.
    /// (테스트 가시성 위해 `internal` — `InteractiveSceneViewBehaviorTests` 에서 검증.)
    var isFullyIdle: Bool {
        guard turntableRadPerSec == 0 else { return false }
        guard !isTransitioning else { return false }
        guard !isDragging else { return false }
        guard abs(azVelocity) < Self.idleEpsilon,
              abs(elVelocity) < Self.idleEpsilon,
              abs(distVelocity) < Self.idleEpsilon else { return false }
        guard abs(panVelocity.x) < Self.idleEpsilon,
              abs(panVelocity.y) < Self.idleEpsilon,
              abs(panVelocity.z) < Self.idleEpsilon else { return false }
        guard abs(azimuth - desiredAzimuth) < Self.idleEpsilon,
              abs(elevation - desiredElevation) < Self.idleEpsilon,
              abs(distance - desiredDistance) < Self.idleEpsilon else { return false }
        guard abs(target.x - desiredTarget.x) < Self.idleEpsilon,
              abs(target.y - desiredTarget.y) < Self.idleEpsilon,
              abs(target.z - desiredTarget.z) < Self.idleEpsilon else { return false }
        // auto-fit: bounds width 변경 5pt 이내면 idle 로 간주 (변경 임계 line 299와 정합).
        if !hasUserAdjustedZoom {
            let w = bounds.width
            if w > 10 && abs(w - lastAppliedAutoFitWidth) > 5 { return false }
        }
        return true
    }

    private func tick() {
        // 창이 가려져 있으면 아무것도 하지 않는다 — 상태는 그대로 두고 보일 때 이어간다.
        if isOccluded { return }
        updateInteractionReduction()
        // **v1.14.8.1 (2026-05-21) perf — critic HIGH fix**: idle 시 작업 skip.
        // 움직임이 멎은 첫 tick 에 시점을 한 번 저장한다.
        if isFullyIdle { saveCameraIfNeeded(); return }
        // 턴테이블은 사용자가 정한 시점이 아니므로 저장 대상이 아니다.
        if turntableRadPerSec == 0 { cameraDirty = true }

        // 0) **v1.11 frame-adaptive zoom** — manual override 없을 때만, 매 tick frame 감지.
        if !hasUserAdjustedZoom {
            let w = bounds.width
            if w > 10, abs(w - lastAppliedAutoFitWidth) > 5 {
                lastAppliedAutoFitWidth = w
                desiredDistance = clampDistance(Self.autoDistance(forWidth: w))
            }
        }

        // 0.5) **W4 턴테이블** — 켜져 있으면 매 tick desiredAzimuth 를 한 스텝 회전.
        // 60Hz 기준 rate/60. 누적이라 사용자 orbit 입력과 자연스럽게 합산된다.
        if turntableRadPerSec != 0 {
            desiredAzimuth += turntableRadPerSec / 60.0
        }

        // 1) Inertia — 드래그 중이 아니면 마지막 속도를 desired에 적용 후 감속.
        if !isDragging {
            desiredAzimuth   += azVelocity
            desiredElevation = clampElevation(desiredElevation + elVelocity)
            // 휠 관성도 마지막 줌과 같은 기준점으로 — 아니면 커서 아래 지점이 밀린다.
            if distVelocity != 0 { scaleDistance(by: 1 + distVelocity, around: zoomAnchor) }
            desiredTarget = SCNVector3(
                desiredTarget.x + panVelocity.x,
                desiredTarget.y + panVelocity.y,
                desiredTarget.z + panVelocity.z
            )

            azVelocity   *= inertiaDecay
            elVelocity   *= inertiaDecay
            distVelocity *= inertiaDecay
            panVelocity = SCNVector3(
                panVelocity.x * inertiaDecay,
                panVelocity.y * inertiaDecay,
                panVelocity.z * inertiaDecay
            )

            if abs(azVelocity)   < velocityCutoff { azVelocity = 0 }
            if abs(elVelocity)   < velocityCutoff { elVelocity = 0 }
            if abs(distVelocity) < velocityCutoff { distVelocity = 0 }
            if hypot(panVelocity.x, hypot(panVelocity.y, panVelocity.z)) < velocityCutoff {
                panVelocity = SCNVector3(0, 0, 0)
            }
        }

        // 2) Smoothing — applied state가 desired에 점진 접근.
        //    Cutoff: lerp이 아주 가까워지면 정확히 desired로 snap (무한 접근 방지).
        //    **W4**: 프로그램적 프리셋 전환 중에는 느긋한 `transitionSmoothing` 사용.
        let s = isTransitioning ? transitionSmoothing : smoothing
        azimuth   = lerp(azimuth, desiredAzimuth, s)
        if abs(desiredAzimuth - azimuth) < 0.0008 { azimuth = desiredAzimuth }
        elevation = lerp(elevation, desiredElevation, s)
        if abs(desiredElevation - elevation) < 0.0008 { elevation = desiredElevation }
        distance  = lerp(distance, desiredDistance, s)
        if abs(desiredDistance - distance) < 0.0008 { distance = desiredDistance }
        let tdx = desiredTarget.x - target.x
        let tdy = desiredTarget.y - target.y
        let tdz = desiredTarget.z - target.z
        if (tdx*tdx + tdy*tdy + tdz*tdz) < 0.000001 {
            target = desiredTarget
        } else {
            target = SCNVector3(
                lerp(target.x, desiredTarget.x, s),
                lerp(target.y, desiredTarget.y, s),
                lerp(target.z, desiredTarget.z, s)
            )
        }

        // **W4**: 전환이 도달하면 플래그 해제 → 다음 사용자 입력은 일반 smoothing.
        if isTransitioning,
           azimuth == desiredAzimuth, elevation == desiredElevation,
           distance == desiredDistance, target.x == desiredTarget.x,
           target.y == desiredTarget.y, target.z == desiredTarget.z {
            isTransitioning = false
        }

        applyCameraInternal()

        // **W4 DOF**: 초점거리 = 카메라-타깃 거리. 켜져 있을 때만 갱신.
        if depthOfFieldEnabled { updateFocusDistance() }
    }

    // MARK: - Camera apply

    /// orbit/pan/zoom state → 카메라 transform.
    public func applyCamera() {
        // 외부 호출용 — desired/applied를 동시 set 후 즉시 반영.
        azimuth = desiredAzimuth
        elevation = desiredElevation
        distance = desiredDistance
        target = desiredTarget
        applyCameraInternal()
    }

    private func applyCameraInternal() {
        guard let cam = pointOfView else { return }
        let cosE = cos(elevation)
        let x = distance * cosE * sin(azimuth)
        let y = distance * sin(elevation)
        let z = distance * cosE * cos(azimuth)
        cam.position = SCNVector3(target.x + x,
                                  target.y + y,
                                  target.z + z)
        cam.look(at: target)
        // 직교 투영의 크기 = 원근 투영이 타깃 평면에서 보던 반높이 → 전환해도 크기가 같다.
        if orthographic, let camera = cam.camera {
            camera.usesOrthographicProjection = true
            camera.orthographicScale = Double(distance * tan(halfFieldOfView))
        }
    }

    /// 정면 기본 view로 부드럽게 복귀.
    /// **W4 (2026-06-12)**: 종전 `instant: true` 점프 → ease 전환(`transitionSmoothing`).
    /// 롤백이 필요하면 `instant: true` 한 줄로 복원 가능.
    public func resetCamera() {
        transitionTo(
            azimuth: Self.defaultAzimuth,
            elevation: Self.defaultElevation,
            distance: Self.defaultDistance,
            target: Self.defaultTarget,
            instant: false
        )
    }

    /// 카메라를 (azimuth, elevation, distance, target)로 전환.
    ///
    /// `instant=true`: applied state를 desired와 동일하게 즉시 set.
    ///                 lerp 우회 → 1프레임에 절대 view로 jump.
    ///                 face/reset 버튼처럼 정확도가 우선인 호출에 사용.
    /// `instant=false`(기본): desired만 갱신 → 60Hz lerp이 부드럽게 따라감.
    public func transitionTo(azimuth: CGFloat,
                              elevation: CGFloat,
                              distance: CGFloat? = nil,
                              target: SCNVector3? = nil,
                              instant: Bool = false) {
        // **W4 최단경로 보정**: azimuth 를 절대값으로 대입하면 현재값과 목표값이
        // 2π 경계를 사이에 둘 때 카메라가 한 바퀴 가까이 도는 케이스가 생긴다.
        // 현재 applied azimuth 기준 최단 delta 를 더해 desired 를 잡는다.
        desiredAzimuth = self.azimuth + shortestAngleDelta(from: self.azimuth, to: azimuth)
        desiredElevation = clampElevation(elevation)
        if let d = distance { desiredDistance = clampDistance(d) }
        if let t = target { desiredTarget = t }

        azVelocity = 0; elVelocity = 0; distVelocity = 0
        panVelocity = SCNVector3(0, 0, 0)

        if instant {
            // 롤백 경로: 절대값으로 즉시 이동. lerp 우회.
            isTransitioning = false
            self.azimuth = desiredAzimuth
            self.elevation = desiredElevation
            self.distance = desiredDistance
            self.target = desiredTarget
            applyCameraInternal()
        } else {
            // **W4**: 부드러운 호 전환. tick 이 transitionSmoothing 으로 보간.
            isTransitioning = true
        }
    }

    /// ViewCube의 6 face + isometric preset으로 부드럽게 전환.
    /// **W4 (2026-06-12)**: 종전 `instant: true` 점프 → ease 전환. 롤백은 1줄.
    public func goToFace(_ face: CameraFace) {
        transitionTo(
            azimuth: face.azimuth,
            elevation: face.elevation,
            distance: Self.defaultDistance,
            target: Self.defaultTarget,
            instant: false
        )
    }

    /// 현재 카메라 상태 (외부 ViewCube 위젯이 회전 동기화에 사용).
    public var currentAzimuth: CGFloat { azimuth }
    public var currentElevation: CGFloat { elevation }

    // MARK: - Helpers

    @inline(__always)
    private func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    @inline(__always)
    private func clampElevation(_ v: CGFloat) -> CGFloat {
        let limit: CGFloat = .pi / 2 - 0.05
        return max(-limit, min(limit, v))
    }

    @inline(__always)
    private func clampDistance(_ v: CGFloat) -> CGFloat {
        max(minDistance, min(maxDistance, v))
    }

    // MARK: - DOF (W4 시네마틱)

    /// DOF on/off 토글 시 카메라 플래그 일괄 적용. 초점거리는 즉시 1회 갱신.
    private func applyDepthOfFieldState() {
        guard let cam = pointOfView?.camera else { return }
        cam.wantsDepthOfField = depthOfFieldEnabled
        if depthOfFieldEnabled {
            cam.fStop = 5.6
            cam.apertureBladeCount = 6
            updateFocusDistance()
        }
    }

    /// 초점거리 = 현재 카메라-타깃 거리. tick + 토글 시점에 호출.
    private func updateFocusDistance() {
        pointOfView?.camera?.focusDistance = distance
    }
}

// MARK: - CameraFace

/// ViewCube의 6 면 + isometric preset.
public enum CameraFace: String, CaseIterable, Identifiable, Sendable {
    case front, back, left, right, top, bottom, isometric

    public var id: String { rawValue }

    /// orbit azimuth (라디안). 좌표 매핑 (MeshRig axis-angle 120° 후):
    /// ROS X+(robot 정면) → SceneKit Z-, ROS Y-(robot 우측) → SceneKit X+.
    /// 카메라 위치 = (d·cos(el)·sin(az), y, d·cos(el)·cos(az)):
    /// - az = π:   cam at (0, y, -d) = SceneKit Z- → robot 정면 보임
    /// - az = 0:   cam at (0, y,  d) = SceneKit Z+ → robot 등 보임
    /// - az = π/2: cam at (d, y,  0) = SceneKit X+ → robot 우측면 보임
    public var azimuth: CGFloat {
        switch self {
        case .front:     return .pi                // robot의 가슴·눈
        case .back:      return 0                   // robot의 등
        case .right:     return .pi / 2             // robot의 우측면
        case .left:      return -.pi / 2            // robot의 좌측면
        case .top:       return .pi                 // 위에서 — 정면 az 기준
        case .bottom:    return .pi
        case .isometric: return .pi - 0.55          // 정면 + 살짝 우측 (기본)
        }
    }

    public var elevation: CGFloat {
        switch self {
        case .front, .back, .left, .right: return 0
        case .top:        return  .pi / 2 - 0.05
        case .bottom:     return -.pi / 2 + 0.05
        case .isometric:  return 0.16
        }
    }

    public var label: String {
        switch self {
        case .front:     return "앞"
        case .back:      return "뒤"
        case .left:      return "왼쪽"
        case .right:     return "오른쪽"
        case .top:       return "위"
        case .bottom:    return "아래"
        case .isometric: return "기본"
        }
    }

    public var icon: String {
        switch self {
        case .front:     return "person.fill"
        case .back:      return "figure.stand"
        case .left:      return "arrowshape.left.fill"
        case .right:     return "arrowshape.right.fill"
        case .top:       return "arrow.down.to.line.compact"
        case .bottom:    return "arrow.up.to.line.compact"
        case .isometric: return "cube.fill"
        }
    }
}
