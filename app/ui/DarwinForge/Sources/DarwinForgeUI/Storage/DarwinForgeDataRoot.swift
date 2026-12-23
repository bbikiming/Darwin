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

    /// 이 프로세스가 XCTest 아래에서 도는가. 프로세스 수명 동안 바뀌지 않으므로 1회 계산.
    public static let isRunningUnderXCTest: Bool = detectXCTest(
        environment: ProcessInfo.processInfo.environment,
        processName: ProcessInfo.processInfo.processName,
        xctestClassLoaded: NSClassFromString("XCTestCase") != nil
    )

    /// 기본 저장 루트. 프로세스 수명 동안 고정(기록기들이 같은 루트를 봐야 세션 jsonl 과
    /// trial 의 timeseries 참조가 서로 맞는다).
    public static func defaultRoot() -> URL { cachedDefaultRoot }

    private static let cachedDefaultRoot: URL = resolve(
        isUnderTest: isRunningUnderXCTest,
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
        let name = processName.lowercased()
        return name == "xctest" || name.hasSuffix(".xctest") || name == "swiftpm-testing-helper"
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
