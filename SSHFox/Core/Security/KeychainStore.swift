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
    /// 本次启动内读到过的值。
    ///
    /// macOS 的(文件式)钥匙串按**代码签名**授权:换了签名的构建(开发版 ↔ 公证版)去读老条目,
    /// 系统每读一次就弹一次「要使用钥匙串中的机密信息」让用户输 Mac 登录密码。
    /// 而文件页、目录树、发送、每次建连都会读凭据,于是变成「每个操作都要输密码」。
    /// 缓存后每条凭据每次启动最多问一次;写入 / 删除同步更新缓存,改密码后不会读到旧值(硬约束 4b)。
    /// 只缓存读成功的结果:用户在弹窗里点了拒绝,下次还会再问,而不是一直当作「没有凭据」。
    private let cache = SecretCache()

    init(service: String) {
        self.service = service
    }

    /// 写入失败必须让调用方知道。
    ///
    /// 原来这里把 `SecItemUpdate` / `SecItemAdd` 的 OSStatus 全丢了:
    /// 用户以为密码已保存,直到下一次连接才看到「缺少凭据」,而且无从排查。
    @discardableResult
    func save(key: String, value: String) -> Bool {
        cache.remove(key)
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
        if let cached = cache.value(for: key) { return cached }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8)
        else { return nil }
        cache.set(value, for: key)
        return value
    }

    func delete(key: String) {
        cache.remove(key)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// 线程安全的小字典。凭据只在内存里,进程退出即没。
private final class SecretCache: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func value(for key: String) -> String? { lock.withLock { values[key] } }
    func set(_ value: String, for key: String) { lock.withLock { values[key] = value } }
    func remove(_ key: String) { lock.withLock { _ = values.removeValue(forKey: key) } }
}
