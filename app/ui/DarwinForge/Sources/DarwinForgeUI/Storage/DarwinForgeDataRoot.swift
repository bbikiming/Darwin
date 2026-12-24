import Foundation

/// **A01 (Phase 0) — DarwinForge 로컬 데이터 저장 루트의 단일 결정 지점.**
///
/// # 왜 필요한가
///
/// 종전에는 기록기마다 `~/Library/Application Support/DarwinForge/...` 를 직접 계산했다
/// (세션 로거·trial 저장소·낙상 기록기·하네스·콕핏·분석 결과). 주입 인자가 없는 기록기는
/// 테스트에서 기본 이니셜라이저로 만들어지는 순간 **운영 저장소**에 파일을 썼고, 세션
/// 보존 한도(30개)가 그 테스트 부산물을 세면서 실기 세션을 밀어냈다. 실기 기록은 다시
/// 얻을 수 없는 데이터다.
///
/// # 규칙
///
/// - 앱 실행: 루트 = 운영 저장소(`Application Support/DarwinForge`). 종전 경로와 동일.
///   앱 진입점은 `pinOperatingRoot()` 로 이를 **명시**한다.
/// - XCTest 프로세스: 루트 = **프로세스별 임시 디렉터리**. 테스트가 주입을 잊어도
///   운영 저장소에 닿지 않는다(fail-closed).
///
/// 저장 경로를 새로 만드는 코드는 `FileManager.url(for: .applicationSupportDirectory…)` 를
/// 직접 부르지 말고 반드시 `defaultRoot()` 를 거친다.
public enum DarwinForgeDataRoot {

    /// Application Support 아래 앱 폴더 이름.
    public static let folderName = "DarwinForge"

    /// 운영 저장소 경로. **디렉터리를 만들지 않는다** — 경로 계산만 한다(테스트가 이 값을
    /// 읽는 것만으로 운영 저장소가 생기면 안 된다).
    public static func operatingRoot() -> URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent(folderName, isDirectory: true)
    }

    /// 이 프로세스가 XCTest 아래에서 도는가(신호 하나라도 있으면 true). 1회 계산.
    public static let isRunningUnderXCTest: Bool = detectXCTest(
        environment: ProcessInfo.processInfo.environment,
        processName: ProcessInfo.processInfo.processName,
        xctestClassLoaded: NSClassFromString("XCTestCase") != nil
    )

    /// 이 프로세스가 **테스트 러너 실행 파일 자체**인가(`xctest`, swift-testing 헬퍼).
    /// 클래스 로드·환경 변수와 달리 앱 프로세스에서는 참이 될 수 없는 신호다.
    public static let isTestRunnerProcess: Bool =
        isTestRunnerProcessName(ProcessInfo.processInfo.processName)

    // MARK: - 앱의 명시적 고정 (A01 리뷰 수정)

    /// **앱 진입점 전용** — "이 프로세스는 앱이고 운영 저장소를 쓴다"를 명시한다.
    /// 어떤 기록기보다 먼저(= `defaultRoot()` 가 처음 불리기 전에) 호출해야 한다.
    ///
    /// # 왜 필요한가
    ///
    /// 고정이 없으면 앱이 운영 저장소를 쓰는 근거는 "XCTest 신호가 하나도 없다"는 부정뿐이다.
    /// 그 부정이 깨지는 경우 — 앱 타깃에 XCTest 를 링크하는 의존성이 들어오거나(이 패키지는
    /// 이미 ViewInspector 를 테스트 타깃에 쓴다), `XCTestConfigurationFilePath` 같은 변수가
    /// export 된 셸에서 앱을 띄우는 경우 — 실기 세션·trial·낙상 기록이 **아무 경고 없이**
    /// 실행마다 새로 생기는 임시 디렉터리로 가고, OS 가 그것을 지운다.
    ///
    /// # 테스트는 이것으로 운영 저장소에 닿을 수 없다
    ///
    /// 러너 프로세스(`xctest` 등)에서는 고정을 **거부**한다. 테스트 코드가 실수로 불러도
    /// 기본 루트는 임시 디렉터리로 남는다.
    ///
    /// - Returns: 고정이 받아들여져 기본 루트가 운영 저장소로 풀리는가. false 인 경우:
    ///   러너 프로세스이거나, 이미 다른 루트로 결정된 뒤에 불렸거나, 운영 저장소 경로를
    ///   얻지 못했다. 앱은 false 를 받으면 기록이 운영 저장소로 가지 않는다는 뜻이므로 알린다.
    /// 고정이 거부됐을 때 사용자에게 보일 문구. 앱이 시작할 때 경고창으로 띄운다 —
    /// 종전에는 로그 한 줄뿐이어서, 실기 세션 전체가 임시 폴더에 기록되고도 화면에는
    /// 아무 표시가 없었다 (통합 리뷰, 2026-12).
    public static func nonOperatingRootWarning(root: URL = defaultRoot()) -> String {
        "이번 실행의 보행·낙상 기록이 평소 저장소가 아니라 임시 위치에 저장됩니다. "
            + "임시 위치의 기록은 보존되지 않을 수 있어요. 실기 실험 전에 앱을 종료하고 "
            + "Finder 나 scripts/run-app.sh 로 다시 실행해 주세요.\n\n저장 위치: \(root.path)"
    }

    @discardableResult
    public static func pinOperatingRoot() -> Bool {
        if !isTestRunnerProcess { pinState.set() }
        guard let operating = operatingRoot() else { return false }
        return defaultRoot().standardizedFileURL == operating.standardizedFileURL
    }

    /// 고정 여부(프로세스 전역, 한 번 켜지면 꺼지지 않는다). 잠금으로 보호.
    private final class PinState: @unchecked Sendable {
        private let lock = NSLock()
        private var pinned = false
        func set() { lock.lock(); pinned = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return pinned }
    }
    private static let pinState = PinState()

    /// 기본 저장 루트. 프로세스 수명 동안 고정(기록기들이 같은 루트를 봐야 세션 jsonl 과
    /// trial 의 timeseries 참조가 서로 맞는다).
    public static func defaultRoot() -> URL { cachedDefaultRoot }

    private static let cachedDefaultRoot: URL = resolve(
        isUnderTest: shouldUseTestRoot(anyXCTestSignal: isRunningUnderXCTest,
                                       isTestRunnerProcess: isTestRunnerProcess,
                                       pinnedByApp: pinState.isSet),
        operatingRoot: operatingRoot(),
        temporaryDirectory: FileManager.default.temporaryDirectory,
        processToken: processToken
    )

    /// 프로세스 1회 실행을 식별하는 토큰. pid 만 쓰면 pid 재사용 때 이전 테스트 실행의
    /// 잔여 파일을 "기존 기록"으로 읽게 되므로(자동 튜너가 디스크 요약을 로드한다) 난수를 덧붙인다.
    private static let processToken: String =
        "\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(8))"

    // MARK: - Pure helpers (테스트 가능)

    /// XCTest 감지. 신호 하나라도 맞으면 true — 놓쳐서 운영 저장소에 쓰는 쪽이 비용이 크다.
    ///
    /// - `xctestClassLoaded`: XCTest 프레임워크가 프로세스에 로드됨(`swift test`, Xcode 모두).
    ///   앱 타깃은 XCTest 를 링크하지 않으므로 실제 앱에서는 false.
    /// - 환경 변수: Xcode / xcodebuild 가 테스트 러너에 설정.
    /// - 프로세스 이름: `swift test` 의 러너(`xctest`), swift-testing 헬퍼.
    static func detectXCTest(environment: [String: String],
                             processName: String,
                             xctestClassLoaded: Bool) -> Bool {
        if xctestClassLoaded { return true }
        let keys = ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
        if keys.contains(where: { environment[$0] != nil }) { return true }
        return isTestRunnerProcessName(processName)
    }

    /// 프로세스 이름이 테스트 러너인가 — `swift test`/Xcode 의 `xctest`, swift-testing 헬퍼.
    static func isTestRunnerProcessName(_ processName: String) -> Bool {
        let name = processName.lowercased()
        return name == "xctest" || name.hasSuffix(".xctest") || name == "swiftpm-testing-helper"
    }

    /// 테스트 루트(임시 디렉터리)를 쓸 것인가.
    ///
    /// - 러너 프로세스: 항상 테스트 루트. 앱의 고정으로도 뒤집히지 않는다.
    /// - 앱이 고정함: 운영 저장소. 약한 신호(XCTest 클래스 로드·환경 변수)는 무시한다 —
    ///   그 신호들은 앱 프로세스에서도 참이 될 수 있다.
    /// - 그 밖: 신호가 하나라도 있으면 테스트 루트(놓쳐서 운영 저장소에 쓰는 쪽이 비용이 크다).
    static func shouldUseTestRoot(anyXCTestSignal: Bool,
                                  isTestRunnerProcess: Bool,
                                  pinnedByApp: Bool) -> Bool {
        if isTestRunnerProcess { return true }
        if pinnedByApp { return false }
        return anyXCTestSignal
    }

    /// 루트 결정 순수 함수.
    ///
    /// - 테스트: `<tmp>/DarwinForge-xctest-<token>`. 만에 하나 임시 디렉터리가 운영 저장소
    ///   안쪽으로 잡히면(비정상 환경) `/private/tmp` 로 물러난다 — 테스트 루트가 운영
    ///   저장소 안에 놓이는 경우는 없어야 한다.
    /// - 앱: 운영 저장소. 조회 실패 시 임시 디렉터리(종전 `WalkTrialStore` 폴백과 동일).
    static func resolve(isUnderTest: Bool,
                        operatingRoot: URL?,
                        temporaryDirectory: URL,
                        processToken: String) -> URL {
        if isUnderTest {
            let leaf = "\(folderName)-xctest-\(processToken)"
            let candidate = temporaryDirectory.appendingPathComponent(leaf, isDirectory: true)
            if let operating = operatingRoot, isInside(candidate, root: operating) {
                return URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                    .appendingPathComponent(leaf, isDirectory: true)
            }
            return candidate
        }
        return operatingRoot
            ?? temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
    }

    /// `url` 이 `root` 와 같거나 그 아래인가. 심볼릭 링크(`/var` ↔ `/private/var`)를 풀고
    /// 경로 성분 단위로 비교한다(`DarwinForge-xctest…` 가 `DarwinForge` 의 하위로 오판되지 않게).
    public static func isInside(_ url: URL, root: URL) -> Bool {
        let target = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let base = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard target.count >= base.count else { return false }
        return Array(target.prefix(base.count)) == base
    }
}
