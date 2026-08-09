import Foundation
import Security

/// Keychain 条目命名。集中在这里,删除主机/模型配置时才能可靠地把凭据一起清掉。
enum SecretKey {
    static func host(_ id: UUID) -> String { "host-secret-\(id.uuidString)" }
    static func model(_ id: UUID) -> String { "model-key-\(id.uuidString)" }
}

/// SSH 凭据与模型 API Key 只进 Keychain,不进 JSON 数据库。
struct KeychainStore {
    let service: String

    /// 写入失败必须让调用方知道。
    ///
    /// 原来这里把 `SecItemUpdate` / `SecItemAdd` 的 OSStatus 全丢了:
    /// 用户以为密码已保存,直到下一次连接才看到「缺少凭据」,而且无从排查。
    @discardableResult
    func save(key: String, value: String) -> Bool {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }

        var addQuery = query
        addQuery.merge(attributes) { _, new in new }
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    func read(key: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func delete(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
