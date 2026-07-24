import SwiftUI
import MobilePilotKit

// MARK: - DirectPilotScreen (SPEC-P3 §4·§5, 수정: §1 connect 버그 수정)
//
// 폰↔로봇 직결 FPV 조종 화면.
// 구성: FPV 뷰 + 비전 오버레이 + cam.healthy 배지 + 연결 상태 배지 +
//       모드 세그먼트 + E-STOP + 조이스틱.
//
// 비유: 드론 조종기 모니터처럼 — 카메라 영상 위에 상태 HUD를 겹쳐 보여준다.
//
// 버그 수정: init(robotHost:port:) 가 robotHost/port 를 무시하고 connect() 를 호출하지 않던
// 문제를 수정. onAppear() 에서 RelayEndpoint(host:port:)로 connect 를 실행하고,
// 연결 실패/끊김 시 ReconnectPolicy 백오프로 재시도한다.

/// 직결 FPV 조종 ViewModel.
@MainActor
public final class DirectPilotViewModel: ObservableObject {

    // MARK: - Published 상태

    @Published public private(set) var fpvFrame: Data?
    @Published public private(set) var visionStatus: VisionStatusPayload?
    @Published public private(set) var tel2AgeMs: Double?
    @Published public private(set) var isCamOk: Bool = false
    @Published public private(set) var modeChanged: ModeChangedPayload?
    @Published public var selectedMode: DirectPilotUIMode = .manual
    @Published public private(set) var optimisticMessage: String?
    /// 추종 모드 전환 confirmationDialog 트리거.
    @Published public var pendingVisionMode: DirectPilotUIMode? = nil
    /// WebSocket 연결 상태 배지용.
    @Published public private(set) var connectionStatus: DirectConnectionStatus = .idle

    // MARK: - Dependencies

    private let client: MobileRelayClient
    private let builder: CommandBuilder
    private let udp: UDPHotpathController
    private let senderFactory: UDPSenderFactory
    private let streamAdapter: MJPEGStreamAdapter
    private let clock: PilotClock
    /// 자동 connect + 재연결 대상 endpoint. nil 이면 onAppear 시 connect 미호출 (테스트 DI 경로).
    private let endpoint: RelayEndpoint?
    private let reconnectPolicy: ReconnectPolicy

    // MARK: - 내부 상태

    private var eventTask: Task<Void, Never>?
    private var healthTask: Task<Void, Never>?
    private var transportTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt: Int = 0

    public init(
        client: MobileRelayClient,
        endpoint: RelayEndpoint? = nil,
        builder: CommandBuilder = CommandBuilder(),
        clock: PilotClock = LiveClock(),
        senderFactory: UDPSenderFactory = NWUDPSenderFactory(),
        reconnectPolicy: ReconnectPolicy = .standard
    ) {
        self.client = client
        self.endpoint = endpoint
        self.builder = builder
        self.clock = clock
        self.senderFactory = senderFactory
        self.reconnectPolicy = reconnectPolicy

        // 초기 더미 송신기 — walklab.channel 수신 시 replaceSenders 로 교체.
        self.udp = UDPHotpathController(
            cmdSender: RecordingUDPSender(),
            estopSender: RecordingUDPSender(),
            clock: clock
        )
        self.streamAdapter = MJPEGStreamAdapter { _ in }
    }

    // MARK: - 생명주기

    public func onAppear() {
        startEventLoop()
        startHealthLoop()
        startFramePoll()
        if let ep = endpoint {
            startTransportObserver(endpoint: ep)
            Task { [weak self] in
                await self?.initiateConnect(endpoint: ep)
            }
        }
    }

    public func onDisappear() {
        eventTask?.cancel(); eventTask = nil
        healthTask?.cancel(); healthTask = nil
        transportTask?.cancel(); transportTask = nil
        reconnectTask?.cancel(); reconnectTask = nil
        streamAdapter.stop()
        udp.stopLoop()
        Task { [client] in await client.close(reason: "onDisappear") }
    }

    // MARK: - 연결 (SPEC-P3 §1 수정)

    /// transportStream 을 구독해 연결 상태 변화를 connectionStatus 에 반영하고
    /// 끊김 시 ReconnectPolicy 백오프로 재시도를 예약한다.
    private func startTransportObserver(endpoint: RelayEndpoint) {
        transportTask = Task { [weak self] in
            guard let self else { return }
            for await state in client.transportStream {
                if Task.isCancelled { return }
                await MainActor.run { self.handleTransportState(state, endpoint: endpoint) }
            }
        }
    }

    private func handleTransportState(_ state: TransportState, endpoint: RelayEndpoint) {
        switch state {
        case .connected:
            connectionStatus = .connected
            reconnectAttempt = 0
        case .disconnected:
            guard !Task.isCancelled else { return }
            reconnectAttempt += 1
            let attempt = reconnectAttempt
            let delayMs = reconnectPolicy.delayMs(attempt: attempt)
            connectionStatus = .retrying(attempt: attempt)
            scheduleReconnect(endpoint: endpoint, afterMs: delayMs)
        case .connecting, .handshaking:
            connectionStatus = .connecting
        case .idle:
            break
        }
    }

    private func scheduleReconnect(endpoint: RelayEndpoint, afterMs: Int) {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(afterMs) * 1_000_000)
            if Task.isCancelled { return }
            await self?.initiateConnect(endpoint: endpoint)
        }
    }

    /// hello 페이로드를 빌드하고 connect() 를 호출한다.
    /// 성공 시 transportStream → .connected 경로로 connectionStatus 갱신.
    /// alreadyConnected 는 무시, 그 외 에러는 WebSocketRelayClient 가 .disconnected 를
    /// transportStream 에 방출하므로 startTransportObserver 가 재시도를 예약한다.
    private func initiateConnect(endpoint: RelayEndpoint) async {
        connectionStatus = .connecting
        let request = RelayConnectRequest(endpoint: endpoint, hello: buildHello())
        do {
            try await client.connect(request)
        } catch RelayClientError.alreadyConnected {
            // 이미 연결됨 — 무시.
        } catch {
            // 실패 처리는 transportStream .disconnected 경유 (startTransportObserver).
        }
    }

    /// HelloPayload 빌드 — AppState 와 동일한 관례.
    private func buildHello() -> HelloPayload {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "0.1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion")
            as? String ?? "1"
        let deviceId = UserDefaults.standard.string(forKey: "darwinforge.deviceId")
            ?? "direct-\(UUID().uuidString)"
        #if canImport(UIKit)
        let deviceName = UIDevice.current.name
        #else
        let deviceName = ProcessInfo.processInfo.hostName
        #endif
        return HelloPayload(
            appVersion: "\(version)+\(build)",
            deviceName: deviceName,
            deviceId: deviceId,
            pairingCode: "")
    }

    // MARK: - 이벤트 루프

    private func startEventLoop() {
        eventTask = Task { [weak self] in
            guard let self else { return }
            for await msg in client.eventStream {
                if Task.isCancelled { return }
                await MainActor.run { self.handle(msg) }
            }
        }
    }

    private func handle(_ msg: InboundMessage) {
        switch msg {
        case .walklabChannel(let env):
            let ch = env.payload
            // Fix 1: 실 NW 송신기로 교체 (walklab.channel 핸들러 직접, onAppear 의존 없음).
            udp.configure(token: ch.token, cmdPort: ch.cmdPort, estopPort: ch.estopPort)
            udp.replaceSenders(
                using: senderFactory,
                host: ch.robotHost,
                cmdPort: UInt16(ch.cmdPort),
                estopPort: UInt16(ch.estopPort)
            )
            // Fix 2: MJPEG 스트림 시작을 채널 핸들러에서 직접 보장 (onAppear 레이스 제거).
            if let url = URL(string: ch.mjpegUrl) {
                streamAdapter.start(url: url)
            }

        case .modeChanged(let env):
            modeChanged = env.payload
            udp.setVisionActive(env.payload.writer == .vision)
            switch env.payload.mode {
            case .manual: selectedMode = .manual
            case .color:  selectedMode = .color
            case .face:   selectedMode = .face
            }
            if optimisticMessage != nil { optimisticMessage = nil }

        case .visionStatus(let env):
            visionStatus = env.payload

        case .telemetryTel2(let env):
            tel2AgeMs = env.payload.ageMs
            updateCamHealth()

        default:
            break
        }
    }

    // MARK: - cam.healthy

    private func updateCamHealth() {
        let frameAge: Double? = streamAdapter.lastFrameDate.map {
            Date().timeIntervalSince($0)
        }
        isCamOk = isCamHealthy(frameAgeSec: frameAge, tel2AgeMs: tel2AgeMs)
    }

    // MARK: - 프레임 폴링 (~30Hz)

    private func startFramePoll() {
        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 33_000_000)
                guard let self else { return }
                if let frame = self.streamAdapter.lastFrame {
                    self.fpvFrame = frame
                }
                self.updateCamHealth()
            }
        }
    }

    // MARK: - 건강 체크 루프 (1s 보조)

    private func startHealthLoop() {
        healthTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                await MainActor.run { self?.updateCamHealth() }
            }
        }
    }

    // MARK: - 모드 전환 (세그먼트 탭, SPEC-P3 §5)

    /// 수동 모드는 즉시 전환. 추종 모드(color/face)는 confirmationDialog 경유.
    public func requestMode(_ mode: DirectPilotUIMode) {
        switch mode {
        case .manual:
            commitMode(.manual)
        case .color, .face:
            // Fix 3: 추종 모드 진입 전 E-STOP 확인 dialog 트리거.
            pendingVisionMode = mode
        }
    }

    /// confirmationDialog "확인" → 실제 모드 전환 실행.
    public func confirmPendingVisionMode() {
        guard let mode = pendingVisionMode else { return }
        pendingVisionMode = nil
        commitMode(mode)
    }

    /// dialog "취소" → 세그먼트 원복.
    public func cancelPendingVisionMode() {
        pendingVisionMode = nil
        // selectedMode 를 현재 확정된 모드로 원복.
        switch modeChanged?.mode {
        case .color:  selectedMode = .color
        case .face:   selectedMode = .face
        default:      selectedMode = .manual
        }
    }

    private func commitMode(_ mode: DirectPilotUIMode) {
        selectedMode = mode
        let envelope = builder.pilotMode(mode.pilotMode)
        Task { try? await client.sendFireAndForget(envelope) }
    }

    // MARK: - 조이스틱 터치 → 수동 전환 (SPEC-P3 §5)

    public func onJoystickTouch() {
        guard modeChanged?.writer == .vision else { return }
        let result = joystickTouchResult()
        optimisticMessage = result.optimisticMessage
        let envelope = builder.pilotMode(result.modePayload.mode)
        Task { try? await client.sendFireAndForget(envelope) }
    }

    // MARK: - 조이스틱 입력 → UDP

    public func onJoystickChange(x: Double, y: Double) {
        let input = V2TwistInput(
            enabled: x != 0 || y != 0,
            xMm: (-y) * 25.0,
            yMm: x * 15.0,
            aDeg: 0,
            periodMs: 700,
            footHeightMm: 35,
            hipPitchOffsetDeg: 13
        )
        let tTxMs = Int64(clock.now().timeIntervalSince1970 * 1000)
        Task { await udp.sendOnce(input: input, tTxMs: tTxMs) }
    }

    // MARK: - E-STOP (SPEC-P3 §3 — 모드/ARM 무관 상시)

    public func performEstop() {
        let ms = Int64(clock.now().timeIntervalSince1970 * 1000)
        udp.sendEstop(unixMillis: ms)
        let wsEnvelope = builder.estop()
        Task { try? await client.sendFireAndForget(wsEnvelope) }
    }

    // MARK: - ARM

    public func arm()   { udp.arm() }
    public func disarm() { udp.disarm() }
}

// MARK: - DirectPilotScreen

public struct DirectPilotScreen: View {

    @StateObject private var vm: DirectPilotViewModel

    /// 프로덕션 진입 — robotHost/port 로 RelayEndpoint 를 구성해 onAppear 시 자동 connect.
    public init(robotHost: String = RelayEndpoint.robotDirectDefaultHost,
                port: Int = RelayEndpoint.robotDirectDefaultPort) {
        let client = WebSocketRelayClient()
        let endpoint = RelayEndpoint(host: robotHost, port: port, pairingCode: "")
        _vm = StateObject(wrappedValue: DirectPilotViewModel(client: client, endpoint: endpoint))
    }

    /// 테스트용 DI 진입점 — endpoint nil 이므로 onAppear 시 자동 connect 미실행.
    /// 테스트가 MockRelayClient.connect() 를 직접 제어한다.
    public init(client: MobileRelayClient,
                senderFactory: UDPSenderFactory = NWUDPSenderFactory()) {
        _vm = StateObject(wrappedValue: DirectPilotViewModel(
            client: client, senderFactory: senderFactory))
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                // ─── FPV 뷰 + 오버레이 ───
                FPVLayerView(
                    frame: vm.fpvFrame,
                    visionStatus: vm.visionStatus,
                    isCamOk: vm.isCamOk
                )
                .frame(maxWidth: .infinity)
                .aspectRatio(4/3, contentMode: .fit)

                // ─── 제어 패널 ───
                controlPanel
                    .padding(.vertical, 12)
                    .background(Color.black.opacity(0.85))
            }
        }
        .navigationTitle("FPV 직결")
        #if canImport(UIKit)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color.black.opacity(0.8), for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        #endif
        .onAppear { vm.onAppear() }
        .onDisappear { vm.onDisappear() }
        .accessibilityIdentifier("directpilot.root")
        // Fix 3: 추종 모드 진입 확인 dialog (색상/얼굴)
        .confirmationDialog(
            "추종 모드를 켭니다",
            isPresented: Binding(
                get: { vm.pendingVisionMode != nil },
                set: { if !$0 { vm.cancelPendingVisionMode() } }
            ),
            titleVisibility: .visible
        ) {
            Button("확인") { vm.confirmPendingVisionMode() }
            Button("취소", role: .cancel) { vm.cancelPendingVisionMode() }
        } message: {
            Text("E-STOP 버튼 위치를 확인하세요. 추종 중 조이스틱을 건드리면 수동으로 자동 전환됩니다.")
        }
    }

    // MARK: - 제어 패널

    private var controlPanel: some View {
        VStack(spacing: 12) {
            // ─── 연결 상태 배지 ───
            ConnectionStatusBadge(status: vm.connectionStatus)
                .padding(.horizontal)
                .accessibilityIdentifier("directpilot.connectionBadge")

            // 모드 세그먼트 + 낙관적 메시지
            VStack(spacing: 4) {
                Picker("모드", selection: $vm.selectedMode) {
                    ForEach(DirectPilotUIMode.allCases, id: \.self) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: vm.selectedMode) { old, new in
                    // onChange 로 requestMode 호출 — 취소 시 selectedMode 가 원복됨.
                    if new != old { vm.requestMode(new) }
                }

                if let msg = vm.optimisticMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(DS.Color.warning)
                }
            }
            .padding(.horizontal)

            // E-STOP + 조이스틱
            HStack(alignment: .center, spacing: 24) {
                EmergencyStopButton(mode: .estop) { vm.performEstop() }
                    .scaleEffect(1.6)
                    .accessibilityIdentifier("directpilot.estop")

                Spacer()

                DSJoystick(size: 160) { vec in
                    vm.onJoystickTouch()
                    vm.onJoystickChange(x: vec.x, y: vec.y)
                } onRelease: {
                    vm.onJoystickChange(x: 0, y: 0)
                }
                .padding(.trailing, 8)
            }
            .padding(.horizontal, 24)
        }
    }
}

// MARK: - 연결 상태 배지

private struct ConnectionStatusBadge: View {
    let status: DirectConnectionStatus

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
            Text(label)
                .font(.caption.bold())
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(bgColor.opacity(0.8))
        .clipShape(Capsule())
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var label: String {
        switch status {
        case .idle:              return "대기 중"
        case .connecting:        return "연결 중…"
        case .connected:         return "연결됨"
        case .retrying(let n):   return "재시도 \(n)회…"
        }
    }

    private var dotColor: Color {
        switch status {
        case .connected:  return DS.Color.success
        case .retrying:   return DS.Color.warning
        default:          return DS.Color.secondaryText
        }
    }

    private var bgColor: Color {
        switch status {
        case .connected:  return DS.Color.success
        case .retrying:   return DS.Color.warning
        default:          return Color.gray
        }
    }
}

// MARK: - FPV 레이어 뷰

private struct FPVLayerView: View {
    let frame: Data?
    let visionStatus: VisionStatusPayload?
    let isCamOk: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                if let data = frame, let img = platformImage(from: data) {
                    makeSwiftUIImage(img)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    VStack {
                        Image(systemName: "video.slash.fill")
                            .font(.system(size: 48))
                            .foregroundStyle(.white.opacity(0.5))
                        Text("카메라 연결 중…")
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.5))
                    }
                }

                if let status = visionStatus, let box = status.box {
                    VisionOverlayView(box: box, state: status.state, viewSize: geo.size)
                }

                if !isCamOk {
                    VStack {
                        HStack {
                            Spacer()
                            Label("영상 끊김", systemImage: "wifi.slash")
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(DS.Color.danger.opacity(0.85))
                                .clipShape(Capsule())
                                .padding(8)
                        }
                        Spacer()
                    }
                }
            }
        }
    }

    private func platformImage(from data: Data) -> PlatformImage? {
        PlatformImage(data: data)
    }
}

// MARK: - 비전 오버레이 뷰

private struct VisionOverlayView: View {
    let box: VisionBox
    let state: VisionState
    let viewSize: CGSize

    var body: some View {
        let rect = overlayRect(from: box, viewWidth: viewSize.width, viewHeight: viewSize.height)
        let badgeText = visionBadgeText(for: state)
        let badgeColor: Color = {
            switch visionBadgeColor(for: state) {
            case .success: return DS.Color.success
            case .warning: return DS.Color.warning
            case .danger:  return DS.Color.danger
            case .neutral: return DS.Color.secondaryText
            }
        }()

        ZStack(alignment: .topLeading) {
            Rectangle()
                .stroke(badgeColor, lineWidth: 2)
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.x, y: rect.y)

            Text(badgeText)
                .font(.caption2.bold())
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(badgeColor)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .offset(x: rect.x, y: max(0, rect.y - 20))
        }
        .frame(width: viewSize.width, height: viewSize.height, alignment: .topLeading)
    }
}

// MARK: - 플랫폼 이미지 (macOS/iOS 공유)

#if canImport(UIKit)
import UIKit
private typealias PlatformImage = UIImage
private func makeSwiftUIImage(_ img: PlatformImage) -> Image { Image(uiImage: img) }
#elseif canImport(AppKit)
import AppKit
private typealias PlatformImage = NSImage
private func makeSwiftUIImage(_ img: PlatformImage) -> Image { Image(nsImage: img) }
#endif
