import Combine
import Foundation
import Metal
import SceneKit

/// 3D 뷰포트 그래픽 품질 단계.
public enum ViewportQualityLevel: String, CaseIterable, Sendable, Identifiable {
    case low, medium, high, ultra

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .low:    return "낮음"
        case .medium: return "보통"
        case .high:   return "높음"
        case .ultra:  return "최고"
        }
    }

    /// 한 단계 아래(이미 최저면 그대로).
    var lowered: ViewportQualityLevel {
        switch self {
        case .ultra:  return .high
        case .high:   return .medium
        case .medium, .low: return .low
        }
    }
}

/// 사용자가 고르는 값 — 단계 하나 또는 "자동".
public enum ViewportQualitySetting: String, CaseIterable, Sendable, Identifiable {
    case auto, low, medium, high, ultra

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: return "자동"
        case .low: return ViewportQualityLevel.low.label
        case .medium: return ViewportQualityLevel.medium.label
        case .high: return ViewportQualityLevel.high.label
        case .ultra: return ViewportQualityLevel.ultra.label
        }
    }

    var fixedLevel: ViewportQualityLevel? {
        switch self {
        case .auto: return nil
        case .low: return .low
        case .medium: return .medium
        case .high: return .high
        case .ultra: return .ultra
        }
    }
}

/// 단계별 렌더 파라미터. **`.high` 는 품질 설정 도입 전의 고정값과 같다**
/// (4× MSAA, 30fps, 그림자 1024/8샘플, PBR + IBL). 60fps 는 "최고"만 —
/// 30 상한은 워크랩에서 메인 스레드 포화를 줄이려고 넣었던 값이다(v1.14.8).
public struct ViewportQualityProfile: Equatable, Sendable {
    public var level: ViewportQualityLevel
    public var antialiasing: SCNAntialiasingMode
    /// 프레임 상한. SceneKit 은 장면이 바뀔 때만 그리므로 정지 상태 비용은 이 값과 무관하다.
    public var framesPerSecond: Int
    public var shadows: Bool
    public var shadowMapSize: CGFloat
    public var shadowSampleCount: Int
    /// true 면 PBR 대신 Blinn + 보조 환경광(IBL 끔).
    public var simpleShading: Bool
    /// true 면 Retina 배율을 무시하고 1배 해상도로 그린다.
    public var halfResolution: Bool

    public static func profile(for level: ViewportQualityLevel) -> ViewportQualityProfile {
        switch level {
        case .low:
            return .init(level: .low, antialiasing: .none, framesPerSecond: 20,
                         shadows: false, shadowMapSize: 512, shadowSampleCount: 1,
                         simpleShading: true, halfResolution: true)
        case .medium:
            return .init(level: .medium, antialiasing: .multisampling2X, framesPerSecond: 30,
                         shadows: true, shadowMapSize: 512, shadowSampleCount: 4,
                         simpleShading: false, halfResolution: false)
        case .high:
            return .init(level: .high, antialiasing: .multisampling4X, framesPerSecond: 30,
                         shadows: true, shadowMapSize: 1024, shadowSampleCount: 8,
                         simpleShading: false, halfResolution: false)
        case .ultra:
            return .init(level: .ultra, antialiasing: .multisampling4X, framesPerSecond: 60,
                         shadows: true, shadowMapSize: 2048, shadowSampleCount: 16,
                         simpleShading: false, halfResolution: false)
        }
    }
}

/// "자동"이 단계를 고를 때 보는 기기 상태.
public struct ViewportQualityEnvironment: Equatable, Sendable {
    /// Metal 장치가 있는가(없으면 소프트웨어 렌더 — 최저).
    public var hasGPU: Bool
    /// 저전력(내장) GPU 인가. Apple Silicon 은 false.
    public var isLowPowerGPU: Bool
    /// macOS 저전력 모드.
    public var lowPowerMode: Bool

    public init(hasGPU: Bool, isLowPowerGPU: Bool, lowPowerMode: Bool) {
        self.hasGPU = hasGPU
        self.isLowPowerGPU = isLowPowerGPU
        self.lowPowerMode = lowPowerMode
    }

    /// 현재 기기 상태를 읽는다.
    public static func current() -> ViewportQualityEnvironment {
        let device = MTLCreateSystemDefaultDevice()
        return ViewportQualityEnvironment(
            hasGPU: device != nil,
            isLowPowerGPU: device?.isLowPower ?? false,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    /// 자동 단계. "최고"는 자동으로 고르지 않는다(사용자가 직접 켤 때만).
    /// 배터리 사용 여부만으로는 낮추지 않는다 — 충전기를 뺐다고 화면이 달라지면 안 되고,
    /// 사용자가 절전을 원하면 macOS 저전력 모드로 알린다(그 전환은 알림으로 즉시 반영).
    public var autoLevel: ViewportQualityLevel {
        guard hasGPU else { return .low }
        let level: ViewportQualityLevel = isLowPowerGPU ? .medium : .high
        return lowPowerMode ? level.lowered : level
    }
}

/// 뷰포트 품질 설정 — 앱 전체에 하나. 모든 3D 화면이 구독한다.
///
/// 저장은 주입받은 `UserDefaults` 에만 한다(테스트는 자기 suite 를 넘긴다).
@MainActor
public final class ViewportQualityStore: ObservableObject {
    public static let shared = ViewportQualityStore(defaults: .standard, observePowerState: true)

    static let settingKey = "df.viewport.quality"
    static let statsKey = "df.viewport.showStats"
    static let reduceKey = "df.viewport.reduceWhileInteracting"

    @Published public var setting: ViewportQualitySetting {
        didSet {
            guard setting != oldValue else { return }
            defaults.set(setting.rawValue, forKey: Self.settingKey)
        }
    }

    /// 프레임·삼각형 수 표시(SceneKit 통계 막대).
    @Published public var showStatistics: Bool {
        didSet {
            guard showStatistics != oldValue else { return }
            defaults.set(showStatistics, forKey: Self.statsKey)
        }
    }

    /// 드래그·줌 하는 동안만 안티앨리어싱과 그림자 샘플을 낮춘다.
    @Published public var reduceWhileInteracting: Bool {
        didSet {
            guard reduceWhileInteracting != oldValue else { return }
            defaults.set(reduceWhileInteracting, forKey: Self.reduceKey)
        }
    }

    /// "자동" 판단에 쓰는 기기 상태. 전원 상태가 바뀌면 갱신된다.
    @Published public private(set) var environment: ViewportQualityEnvironment

    private let defaults: UserDefaults
    private var powerObserver: NSObjectProtocol?

    public init(defaults: UserDefaults,
                environment: ViewportQualityEnvironment = .current(),
                observePowerState: Bool = false) {
        self.defaults = defaults
        self.environment = environment
        setting = defaults.string(forKey: Self.settingKey)
            .flatMap(ViewportQualitySetting.init(rawValue:)) ?? .auto
        showStatistics = defaults.bool(forKey: Self.statsKey)
        reduceWhileInteracting = defaults.bool(forKey: Self.reduceKey)
        if observePowerState {
            powerObserver = NotificationCenter.default.addObserver(
                forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.refreshEnvironment() }
            }
        }
    }

    deinit {
        if let powerObserver { NotificationCenter.default.removeObserver(powerObserver) }
    }

    /// 기기 상태를 다시 읽는다(저전력 모드 전환 알림 · 설정 패널을 열 때).
    public func refreshEnvironment() {
        let next = ViewportQualityEnvironment.current()
        if next != environment { environment = next }
    }

    /// 지금 적용되는 단계.
    public var resolvedLevel: ViewportQualityLevel {
        setting.fixedLevel ?? environment.autoLevel
    }

    /// 지금 적용되는 렌더 파라미터.
    public var profile: ViewportQualityProfile {
        .profile(for: resolvedLevel)
    }
}
