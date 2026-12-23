import Foundation
import Security

/// 登录态放在 Keychain，不写 UserDefaults（后者是明文 plist，越狱/备份可读）
enum Keychain {
    private static let service = "com.pheapp.fishspot"

    static func save(_ value: String, for key: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func read(_ key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    static func delete(_ key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// 本机信任凭证：滑块通过或登录成功后由服务端签发，存 Keychain。
/// 30 天内同一台设备免滑块，凭证失效/被服务端拒绝时自动退回滑块验证。
enum DeviceTrust {
    private static let key = "fs_device_token"

    static var token: String? {
        guard let t = Keychain.read(key), !t.isEmpty else { return nil }
        return t
    }

    static var hasToken: Bool { token != nil }

    static func save(_ token: String) {
        guard !token.isEmpty else { return }
        Keychain.save(token, for: key)
    }

    static func clear() {
        Keychain.delete(key)
    }
}
