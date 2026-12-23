import Foundation

/// 세션 파일(`.jsonl` + `.summary.json`)의 디스크 배치·조회·보존.
///
/// # 배치 (A01, Phase 0)
///
/// ```
/// <root>/sessions/
///   ├── real/                       ← 실기 세션. 추가만 된다(append-only) — 보존 한도 없음.
///   │     ├── <stamp>-<preset>.jsonl
///   │     └── <stamp>-<preset>.summary.json
///   ├── <stamp>-<preset>.jsonl      ← 시뮬·테스트 세션. 최근 30개만 보존.
///   └── <stamp>-<preset>.summary.json
/// ```
///
/// # 왜 디렉터리를 갈랐는가
///
/// 종전에는 한 디렉터리에서 "최신 30개"만 남겼다. 테스트·시뮬이 만든 헤더뿐인 세션도
/// 한 개로 셌으므로, 그런 세션 30개가 쌓이면 실기 세션이 지워졌다. 실기 기록은 로봇을
/// 다시 걷게 해도 같은 데이터가 나오지 않는다 — 개수 정책의 대상이 아니어야 한다.
///
/// `real/` 도입 전에 평면 디렉터리에 쓰인 실기 세션은 **옮기지 않고 그 자리에서 보호**한다
/// (헤더의 `isRealRobot` 을 읽어 보존 대상에서 제외). 앱이 사용자 데이터를 스스로 옮기지 않는다.
public enum WalkSessionStore {
    /// 시뮬·테스트 세션 보존 한도. 실기 세션에는 적용되지 않는다.
    public static let maxRetainedSessions: Int = 30

    public static let sessionsFolderName = "sessions"
    public static let realFolderName = "real"

    // MARK: - 경로

    /// `<root>/sessions` — 시뮬·테스트 세션 + (legacy) 평면 배치 세션.
    public static func directory(root: URL) -> URL {
        root.appendingPathComponent(sessionsFolderName, isDirectory: true)
    }

    /// `<root>/sessions/real` — 실기 세션 전용.
    public static func realDirectory(root: URL) -> URL {
        directory(root: root).appendingPathComponent(realFolderName, isDirectory: true)
    }

    /// 기본 루트의 `sessions`. (종전 API 유지 — 호출부가 Optional 로 받는다.)
    public static var sessionsDir: URL? {
        directory(root: DarwinForgeDataRoot.defaultRoot())
    }

    /// 기본 루트의 `sessions/real`.
    public static var realSessionsDir: URL? {
        realDirectory(root: DarwinForgeDataRoot.defaultRoot())
    }

    /// 세션 파일이 있을 수 있는 디렉터리 전부(실기 먼저). 읽는 쪽은 둘 다 봐야 한다.
    public static func sessionDirs(root: URL? = nil) -> [URL] {
        let base = root ?? DarwinForgeDataRoot.defaultRoot()
        return [realDirectory(root: base), directory(root: base)]
    }

    /// 두 디렉터리의 파일 목록(하위 디렉터리 제외). 디렉터리가 없으면 그 몫은 빈 목록.
    public static func listSessionFiles(root: URL? = nil) -> [URL] {
        let fm = FileManager.default
        return sessionDirs(root: root).flatMap { dir -> [URL] in
            let items = (try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            return items.filter { !isDirectory($0) }
        }
    }

    // MARK: - 출처 판정

    /// 세션 파일 하나의 출처.
    public enum Provenance: Equatable, Sendable {
        /// 실기. `real/` 안에 있거나 헤더가 `isRealRobot: true`.
        case real
        /// 시뮬·테스트. 헤더가 `isRealRobot: false`.
        case sim
        /// 헤더를 읽을 수 없음(빈 파일·손상). `isEmpty` = 0바이트.
        case unreadable(isEmpty: Bool)
    }

    /// jsonl 한 파일의 출처. `real/` 안의 파일은 위치가 곧 출처다(로거가 실기일 때만 거기 쓴다).
    public static func provenance(ofSessionFile jsonlURL: URL) -> Provenance {
        if jsonlURL.deletingLastPathComponent().lastPathComponent == realFolderName { return .real }
        guard let header = readHeader(jsonlURL: jsonlURL) else {
            let size = (try? jsonlURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return .unreadable(isEmpty: size == 0)
        }
        return header.isRealRobot ? .real : .sim
    }

    /// jsonl 첫 줄(헤더)만 읽어 디코딩. 파일 전체를 올리지 않는다(세션은 수십 MB 일 수 있다).
    public static func readHeader(jsonlURL: URL) -> WalkSessionHeader? {
        guard let handle = try? FileHandle(forReadingFrom: jsonlURL) else { return nil }
        defer { try? handle.close() }
        var accumulated = Data()
        let maxBytes = 1_048_576  // 헤더 안전 한도 — 운영자 메모가 길어도 1MB 를 넘지 않는다.
        while accumulated.count < maxBytes {
            guard let chunk = try? handle.read(upToCount: 8192), !chunk.isEmpty else { break }
            accumulated.append(chunk)
            if let newline = accumulated.firstIndex(of: 0x0a) {
                accumulated = accumulated.prefix(upTo: newline)
                break
            }
        }
        guard !accumulated.isEmpty else { return nil }
        return try? JSONDecoder().decode(WalkSessionHeader.self, from: accumulated)
    }

    /// 앱 UI 가 이 세션 파일을 지워도 되는가. 실기 세션은 앱이 지우지 않는다 —
    /// `real/` 은 추가만 되는 영역이고, 지우려면 사용자가 Finder 에서 직접 한다.
    public static func isAppDeletable(sessionFile jsonlURL: URL) -> Bool {
        provenance(ofSessionFile: jsonlURL) != .real
    }

    // MARK: - 조회

    /// 디스크의 summary 로드(최신 순).
    ///
    /// - Parameter realRobotOnly: true 면 실기 세션의 summary 만. 자동 튜너처럼 **로봇에
    ///   적용될 값을 고르는** 소비자는 true 를 넘긴다. 기본값을 두지 않은 것은 의도다 —
    ///   호출부가 어느 쪽을 원하는지 밝히게 한다.
    public static func loadAllSummaries(realRobotOnly: Bool, root: URL? = nil) -> [WalkSessionSummary] {
        let decoder = JSONDecoder()
        let summaries = listSessionFiles(root: root)
            .filter { $0.lastPathComponent.hasSuffix(".summary.json") }
            .compactMap { url -> WalkSessionSummary? in
                if realRobotOnly {
                    // summary 자체에는 출처가 없다 — 짝 jsonl 의 위치/헤더로 판정.
                    // 짝이 없거나 읽을 수 없으면 실기로 치지 않는다.
                    guard provenance(ofSessionFile: jsonlURL(forSummary: url)) == .real else { return nil }
                }
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? decoder.decode(WalkSessionSummary.self, from: data)
            }
        return summaries.sorted { $0.startTimeIso > $1.startTimeIso }
    }

    // MARK: - 보존

    /// 오래된 **시뮬·테스트** 세션 정리 — 한도 초과분 삭제.
    ///
    /// 지우는 대상은 평면 디렉터리의 파일 중 (a) 헤더가 `isRealRobot: false` 이거나
    /// (b) 0바이트인 것뿐이다. 다음은 건드리지 않고 한도에도 세지 않는다.
    /// - `real/` 전체
    /// - 평면 디렉터리에 남은 legacy 실기 세션(헤더 `isRealRobot: true`)
    /// - 내용은 있는데 헤더를 읽을 수 없는 파일(출처를 모르면 지우지 않는다)
    public static func cleanupOldSessions(root: URL? = nil) {
        let base = root ?? DarwinForgeDataRoot.defaultRoot()
        let dir = directory(root: base)
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]
        ) else { return }
        // jsonl 기준 정렬 (각 session 은 .jsonl + .summary.json 2 파일).
        let evictable = contents
            .filter { $0.pathExtension == "jsonl" && !isDirectory($0) }
            .filter { url in
                switch provenance(ofSessionFile: url) {
                case .sim: return true
                case .unreadable(let isEmpty): return isEmpty
                case .real: return false
                }
            }
            .sorted { modificationDate($0) > modificationDate($1) }
        guard evictable.count > maxRetainedSessions else { return }
        for old in evictable.dropFirst(maxRetainedSessions) {
            try? fm.removeItem(at: old)
            // summary 도 함께.
            try? fm.removeItem(at: summaryURL(forJsonl: old))
        }
    }

    // MARK: - Private

    private static func summaryURL(forJsonl url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("summary.json")
    }

    private static func jsonlURL(forSummary url: URL) -> URL {
        // "<stem>.summary.json" → "<stem>.jsonl"
        let name = url.lastPathComponent
        let stem = String(name.dropLast(".summary.json".count))
        return url.deletingLastPathComponent().appendingPathComponent(stem + ".jsonl")
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }

    private static func modificationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            ?? .distantPast
    }
}
