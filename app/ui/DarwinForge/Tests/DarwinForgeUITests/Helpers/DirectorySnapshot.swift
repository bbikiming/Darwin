import CryptoKit
import Foundation

/// **A01 (Phase 0)** — 디렉터리 트리의 "지금 상태"를 떠서 전후 비교하는 테스트 헬퍼.
///
/// # 용도
///
/// "이 코드가 저 디렉터리에 썼는가"를 검증한다. 호출 전후로 `capture` 하고 `digest` 나
/// `diff(from:)` 를 비교한다. 파일 내용은 읽지 않는다 — 상대 경로 + 크기 + 수정 시각만 본다
/// (운영 저장소를 상대로 써도 읽기 전용이고, 수십 MB 세션 파일을 올리지 않는다).
///
/// # 필터
///
/// 운영 저장소는 실행 중인 앱이 계속 쓰므로 전체 비교는 이 테스트와 무관한 변화에 깨진다.
/// `where:` 로 "이 테스트가 썼다면 생겼을 항목"만 골라 비교한다.
struct DirectorySnapshot: Equatable {

    struct Entry: Equatable {
        let size: Int
        let modifiedAt: Date
    }

    /// 상대 경로 → 항목. 디렉터리 자신도 항목으로 들어간다(크기 0) — 빈 디렉터리 생성도 잡는다.
    let entries: [String: Entry]
    /// 루트가 존재했는가. 없으면 `entries` 는 비어 있다.
    let rootExists: Bool

    /// `root` 아래를 재귀로 훑는다.
    /// - Parameter include: 상대 경로를 받아 포함 여부를 정한다(기본: 전부).
    static func capture(root: URL, where include: (String) -> Bool = { _ in true }) -> DirectorySnapshot {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            return DirectorySnapshot(entries: [:], rootExists: false)
        }
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        var entries: [String: Entry] = [:]
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey]
        guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: keys) else {
            return DirectorySnapshot(entries: [:], rootExists: true)
        }
        for case let url as URL in walker {
            let full = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard full.hasPrefix(rootPath) else { continue }
            let relative = String(full.dropFirst(rootPath.count))
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !relative.isEmpty, include(relative) else { continue }
            let values = try? url.resourceValues(forKeys: Set(keys))
            let isDirectory = values?.isDirectory ?? false
            entries[relative] = Entry(
                size: isDirectory ? 0 : (values?.fileSize ?? 0),
                modifiedAt: values?.contentModificationDate ?? .distantPast
            )
        }
        return DirectorySnapshot(entries: entries, rootExists: true)
    }

    /// 목록 전체의 해시. 경로·크기·수정 시각 중 하나라도 다르면 달라진다.
    var digest: String {
        var hasher = SHA256()
        hasher.update(data: Data((rootExists ? "root:1\n" : "root:0\n").utf8))
        for path in entries.keys.sorted() {
            guard let entry = entries[path] else { continue }
            let line = "\(path)|\(entry.size)|\(entry.modifiedAt.timeIntervalSince1970)\n"
            hasher.update(data: Data(line.utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// `earlier` 이후 새로 생겼거나 바뀐 상대 경로(정렬).
    func addedOrModified(since earlier: DirectorySnapshot) -> [String] {
        entries.compactMap { path, entry in
            earlier.entries[path] == entry ? nil : path
        }.sorted()
    }

    /// `earlier` 에는 있었는데 지금은 없는 상대 경로(정렬).
    func removed(since earlier: DirectorySnapshot) -> [String] {
        earlier.entries.keys.filter { entries[$0] == nil }.sorted()
    }
}
