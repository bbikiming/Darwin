import Foundation
import Security

/// **로봇 sudo 비밀번호 Keychain 저장소 (2026-07-21, Gen2)**.
///
/// Gen2 로봇의 sudo 는 비밀번호를 요구한다. 사용자가 연결 마법사에서 1회 입력하면
/// macOS Keychain(generic password) 에 저장하고, `RemoteShell` 이 sudo 포함 명령 실행 시
/// stdin 으로 주입한다. **코드/설정파일 하드코딩 금지** 요구사항의 구현체.
///
/// - service: 앱 고유 네임스페이스. account: 프로파일 id (기종별 분리).
/// - 같은 앱이 생성한 항목은 재접근 시 사용자 프롬프트 없이 읽힌다.
public enum RobotSudoSecretStore {

    private static let service = "DarwinForge.robot-sudo"

    /// 저장 (기존 항목 있으면 교체). 실패 시 false — 호출자가 사용자에게 알린다.
    @discardableResult
    public static func save(password: String, profileId: String) -> Bool {
        guard let data = password.data(using: .utf8), !password.isEmpty else { return false }
        delete(profileId: profileId)
        let attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileId,
            kSecValueData as String: data,
            // 이 Mac 에서만 사용 — iCloud/다른 기기 동기화 안 함.
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        return SecItemAdd(attrs as CFDictionary, nil) == errSecSuccess
    }

    /// 조회 — 미저장이면 nil.
    public static func load(profileId: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileId,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let pw = String(data: data, encoding: .utf8), !pw.isEmpty
        else { return nil }
        return pw
    }

    /// 저장 여부만 확인 (비밀번호 값을 메모리에 올리지 않음 — UI 표시용).
    public static func exists(profileId: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileId,
            kSecReturnData as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    /// 삭제 (미저장이어도 조용히 성공 취급).
    public static func delete(profileId: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileId,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
