import Foundation
import Security

/// Keychain 条目命名。集中在这里,删除主机/模型配置时才能可靠地把凭据一起清掉。
enum SecretKey {
    static func host(_ id: UUID) -> String { "host-secret-\(id.uuidString)" }
    static func model(_ id: UUID) -> String { "model-key-\(id.uuidString)" }
}

/// SSH 凭据与模型 API Key 只进 Keychain,不进 JSON 数据库。
///
/// **macOS 上用数据保护钥匙串**(`kSecUseDataProtectionKeychain`,与 iOS 同一套)。
/// 原先用的是文件式「登录」钥匙串:它按条目、按代码签名授权,App 不在某条的信任列表里就弹一次
/// 「要使用钥匙串中的机密信息」让用户输 Mac 登录密码——每台服务器一条,看板「刷新全部」一次弹 N 个。
/// 数据保护钥匙串按团队 + 访问组(`SSHFoxMac.entitlements`)授权,不弹框。
///
/// 迁移是**读到时顺手搬**:新钥匙串里没有就去老钥匙串读(这一次可能还会弹框),读到了写进新的、
/// 删掉老的。删除与改写也会清老条目,免得旧密码留在登录钥匙串里。查老条目「在不在」只取属性
/// 不取数据,不会弹框——不在就不去碰它。
/// 拿不到权限(没带 entitlement 的构建)时整体退回老钥匙串,宁可弹框也不能存不进去。
struct KeychainStore {
    let service: String
    /// 本次启动内读到过的值。
    ///
    /// 留着是因为退回老钥匙串时(见上)每读一次就弹一次框,而文件页、目录树、发送、每次建连都会读凭据。
    /// 写入 / 删除同步更新缓存,改密码后不会读到旧值(硬约束 4b)。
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
        #if os(macOS)
        let status = write(key: key, value: value, legacy: false)
        if status == errSecSuccess {
            deleteLegacyIfPresent(key: key)
            return true
        }
        guard status == errSecMissingEntitlement else { return false }
        return write(key: key, value: value, legacy: true) == errSecSuccess
        #else
        return write(key: key, value: value, legacy: false) == errSecSuccess
        #endif
    }

    func read(key: String) -> String? {
        if let cached = cache.value(for: key) { return cached }
        if let value = copy(key: key, legacy: false) {
            cache.set(value, for: key)
            return value
        }
        #if os(macOS)
        guard let value = copy(key: key, legacy: true) else { return nil }
        cache.set(value, for: key)
        // 搬进新钥匙串。写不进(没权限)就继续留在老的,下次还从老的读。
        if write(key: key, value: value, legacy: false) == errSecSuccess {
            deleteLegacyIfPresent(key: key)
        }
        return value
        #else
        return nil
        #endif
    }

    func delete(key: String) {
        cache.remove(key)
        SecItemDelete(baseQuery(key: key, legacy: false) as CFDictionary)
        #if os(macOS)
        deleteLegacyIfPresent(key: key)
        #endif
    }

    // MARK: - 底层

    private func baseQuery(key: String, legacy: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        #if os(macOS)
        // 老钥匙串必须显式写 false:不写这个键时,较新的 macOS 会连数据保护钥匙串一起查,
        // 于是「删老条目」把刚搬过去的新条目也删了(测试实测踩到)。
        query[kSecUseDataProtectionKeychain as String] = !legacy
        #endif
        return query
    }

    private func write(key: String, value: String, legacy: Bool) -> OSStatus {
        let query = baseQuery(key: key, legacy: legacy)
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        guard status == errSecItemNotFound else { return status }
        var addQuery = query
        addQuery.merge(attributes) { _, new in new }
        return SecItemAdd(addQuery as CFDictionary, nil)
    }

    private func copy(key: String, legacy: Bool) -> String? {
        var query = baseQuery(key: key, legacy: legacy)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    #if os(macOS)
    /// 老钥匙串里有这一条才删。只问属性不取数据,不会触发授权弹框。
    private func deleteLegacyIfPresent(key: String) {
        var probe = baseQuery(key: key, legacy: true)
        probe[kSecReturnAttributes as String] = true
        probe[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(probe as CFDictionary, &result) == errSecSuccess else { return }
        SecItemDelete(baseQuery(key: key, legacy: true) as CFDictionary)
    }

    /// 仅测试用:往老的文件式钥匙串里放一条,模拟升级前的数据。
    func writeLegacyForTesting(key: String, value: String) -> Bool {
        write(key: key, value: value, legacy: true) == errSecSuccess
    }

    func legacyValueForTesting(key: String) -> String? {
        copy(key: key, legacy: true)
    }
    #endif
}

/// 线程安全的小字典。凭据只在内存里,进程退出即没。
private final class SecretCache: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func value(for key: String) -> String? { lock.withLock { values[key] } }
    func set(_ value: String, for key: String) { lock.withLock { values[key] = value } }
    func remove(_ key: String) { lock.withLock { _ = values.removeValue(forKey: key) } }
}
