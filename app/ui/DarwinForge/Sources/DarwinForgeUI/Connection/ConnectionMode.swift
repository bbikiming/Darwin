import Combine
import Foundation

/// 로봇의 두 가지 상호배타 운용 모드 (+ 미연결).
///
/// # 비유
///
/// 한 대의 자동차를 "운전(스스로 달림)" 모드와 "정비(리프트에 올려 바퀴를 직접 돌림)"
/// 모드로 나눠 쓰는 것과 같다. 두 모드는 같은 엔진/바퀴(= CM730 시리얼 `/dev/ttyUSB0`)
/// 를 공유하므로 동시에 쓸 수 없다 — 한쪽을 켜면 반대쪽은 꺼진다.
///
/// # 모드
///
/// - `walk` (보행 / SSH 온보드): 로봇이 `walklab` 데모로 자율 보행. Mac 은 걷기/멈춤
///   명령과 상태(IMU·전압)만 주고받는다. `bus == nil`, `telemetryMode ∈ {.onboard, .onboardStale}`.
///   WalkLab·파일럿이 사용.
/// - `jointEdit` (관절편집 / LAN 버스): forge-bridge(TCP 5530)가 시리얼을 점유, Mac 이
///   `bus` 로 모터를 직접 제어. `bus != nil`, `telemetryMode == .lan`. 스튜디오·티칭이 사용.
/// - `offline`: 라이브 연결 없음.
///
/// 순수 값 타입 — UI import 없이(아이콘은 SF Symbol 문자열) 단위 테스트 가능.
public enum ConnectionMode: String, Equatable, Sendable, CaseIterable {
    case walk
    case jointEdit
    case offline

    /// 파생 규칙 — `ConnectionStore.currentMode` 가 이 헬퍼로 위임해 store 구성 없이
    /// 단위 테스트 가능하게 한다.
    ///
    /// 우선순위:
    ///   1. `busActive` (LAN 버스 존재) → `.jointEdit` — Mac 직접 제어가 최우선 진실.
    ///   2. `telemetryMode` 가 온보드 라이브/지연 → `.walk`.
    ///   3. 그 외 → `.offline`.
    public static func derive(busActive: Bool, telemetryMode: TelemetryMode) -> ConnectionMode {
        if busActive { return .jointEdit }
        switch telemetryMode {
        case .onboard, .onboardStale: return .walk
        case .lan, .offline:          return .offline
        }
    }

    /// 짧은 한국어 라벨 — 세그먼트/배지.
    public var label: String {
        switch self {
        case .walk:      return "보행"
        case .jointEdit: return "관절편집"
        case .offline:   return "오프라인"
        }
    }

    /// SF Symbol 아이콘.
    public var iconSystemName: String {
        switch self {
        case .walk:      return "figure.walk"
        case .jointEdit: return "slider.horizontal.3"
        case .offline:   return "wifi.slash"
        }
    }

    /// 이 모드가 무엇을 하는지 사용자에게 설명하는 한 줄 안내.
    public var guidance: String {
        switch self {
        case .walk:
            return "로봇이 자율 보행 — Mac은 걷기/멈춤 명령과 상태(IMU·전압)만. WalkLab·파일럿 사용."
        case .jointEdit:
            return "Mac이 관절을 직접 제어 — 스튜디오·티칭 사용. (보행은 멈춥니다.)"
        case .offline:
            return "라이브 연결 없음 — 먼저 로봇에 연결하세요."
        }
    }

    /// 두 모드가 같은 모터 버스를 공유한다는 공통 전환 주의 문구.
    public static let switchNote =
        "두 모드는 같은 모터 버스를 공유해 동시 사용 불가 — 전환하면 반대 모드는 종료됩니다(약 10초)."
}

extension ConnectionStore {
    /// `currentMode` 의 변화를 내보낸다 — 구독 즉시 현재 값 1회, 이후 바뀔 때만.
    ///
    /// `@Published` 는 willSet 시점에 발행하므로 sink 안에서 `currentMode` 를 다시 읽으면
    /// 바뀌기 *전* 값이 나온다. 그래서 발행된 새 값으로 직접 파생한다.
    /// 버스도 온보드 텔레메트리도 없는데 **온보드 보행 명령은 나갈 수 있는가**.
    ///
    /// `WalkLabOnboardBridge.shouldSend` 는 텔레메트리를 보지 않는다 — 온보드 엔진이 선택돼
    /// 있고 자동 브로커링이 켜져 있으면(둘 다 사용자가 명시적으로 켠다) SSH 로 명령을 보낸다.
    /// 연결 직후 첫 샘플이 오기 전이나 온보드 E-STOP 직후처럼 `telemetryMode == .offline` 인
    /// 동안에도 그렇다. 이 값이 true 인데 "드라이런 — 명령이 전송되지 않아요" 라고 쓰면
    /// 거짓이다 (통합 리뷰, 2026-12). SSH host 설정 여부는 여기서 알 수 없어 보지 않는다 —
    /// 틀리더라도 "나갈 수 있다" 쪽으로 틀린다.
    public var onboardCommandPathOpen: Bool {
        guard let walk = walkSession else { return false }
        return walk.walkingEngine == .robotisOnboard && walk.autoOnboardBrokering
    }

    public var connectionModePublisher: AnyPublisher<ConnectionMode, Never> {
        $bus.map { $0 != nil }
            .combineLatest($telemetryMode)
            .map { ConnectionMode.derive(busActive: $0, telemetryMode: $1) }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}
