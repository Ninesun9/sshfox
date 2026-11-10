import Foundation
import Combine

/// macOS 端的主机列表与凭据。
///
/// 数据格式与 iOS 端一致(`[SSHHost]` 存 `hosts.json`,凭据进 Keychain,键名同 `SecretKey.host`),
/// 但两端**不互通**:项目明确不做云同步,Mac 上的主机在 Mac 上单独维护。
/// 格式保持一致是为了以后真要做「从 iPhone 导出 / 导入」时不用再转换一次。
///
/// 同 iOS 端的硬约束:解码失败绝不当成"没有数据",见 `JSONStore`。
@MainActor
final class HostStore: ObservableObject {
    @Published private(set) var hosts: [SSHHost] = []
    /// 主机文件损坏被隔离时给用户看的提示。非 nil 时本次运行不会写回主机文件。
    @Published private(set) var storageWarning: String?

    private static let filename = "hosts.json"
    private let keychain = KeychainStore(service: "dev.ninesun.SSHFoxMac")
    /// 主机文件解码失败时置位:此时再保存会用空列表盖掉用户还没导出的原数据。
    private var saveBlocked = false

    init() {
        switch JSONStore.loadResult([SSHHost].self, from: Self.filename) {
        case .value(let list):
            hosts = list
        case .missing:
            hosts = []
        case .corrupted(let backup):
            saveBlocked = true
            storageWarning = "主机列表无法读取,原文件已备份到 "
                + (backup?.path ?? "数据目录")
                + "。本次运行中的修改不会被保存。"
        }
    }

    func host(id: UUID) -> SSHHost? {
        hosts.first { $0.id == id }
    }

    // MARK: - 增删改

    /// 新增或更新。`secret` 为 nil 表示不修改已存凭据(编辑时没动密码框)。
    @discardableResult
    func upsert(_ host: SSHHost, secret: String?) -> Bool {
        if let index = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[index] = host
        } else {
            hosts.append(host)
        }
        save()
        guard let secret else { return true }
        if secret.isEmpty {
            keychain.delete(key: SecretKey.host(host.id))
            return true
        }
        return keychain.save(key: SecretKey.host(host.id), value: secret)
    }

    func delete(id: UUID) {
        hosts.removeAll { $0.id == id }
        keychain.delete(key: SecretKey.host(id))
        save()
    }

    func secret(for hostID: UUID) -> String? {
        keychain.read(key: SecretKey.host(hostID))
    }

    // MARK: - Host Key(TOFU)

    /// 首次连接采到的服务器公钥。已有记录时不覆盖——那是强校验的依据,
    /// 只有用户显式「重置指纹」才能清掉。
    func recordHostKeys(hostID: UUID, keys: [HostKeyUtil.ParsedKey]) {
        guard !keys.isEmpty,
              let index = hosts.firstIndex(where: { $0.id == hostID }),
              !hosts[index].hasTrustedHostKey
        else { return }
        hosts[index].hostPublicKeys = keys.map(\.normalizedLine)
        hosts[index].hostKeyFingerprints = keys.map { "\($0.keyType) \($0.fingerprint)" }
        save()
    }

    func resetHostKey(hostID: UUID) {
        guard let index = hosts.firstIndex(where: { $0.id == hostID }) else { return }
        hosts[index].hostPublicKeys = nil
        hosts[index].hostKeyFingerprints = nil
        hosts[index].hostPublicKey = nil
        hosts[index].hostKeyFingerprint = nil
        save()
    }

    func markConnected(hostID: UUID) {
        guard let index = hosts.firstIndex(where: { $0.id == hostID }) else { return }
        hosts[index].lastConnectedAt = Date()
        save()
    }

    // MARK: -

    private func save() {
        guard !saveBlocked else { return }
        JSONStore.save(hosts, to: Self.filename)
    }
}
