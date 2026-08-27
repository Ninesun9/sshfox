import Foundation
import Combine

/// 底部导航的四个位置。
///
/// 顺序按使用频率:服务器和任务是每天要碰的,Skills 一年改两次,设置更少。
/// 高频的靠左,离拇指近。
enum MainTab: Int, Hashable {
    case servers
    case tasks
    case skills
    case settings
}

/// 全局依赖容器:数据库、Keychain、SSH 会话管理。
@MainActor
final class AppState: ObservableObject {
    let database: AppDatabase
    let keychain: KeychainStore
    let sshSessions: SSHSessionManager

    /// 请求第一页打开某台服务器的详情。
    ///
    /// 用来把引导流程的收尾接到真实动作上:三步清单勾完之后,原本只是 dismiss 回一个空列表,
    /// 用户还得自己找入口。现在直接落在刚配好的那台机器上。
    /// 存 UUID 而不是导航路由,免得 App 层反过来依赖 Features 层的类型。
    @Published var pendingServerID: UUID?

    /// 当前选中的底部页。放在这里是为了让跨页跳转有个统一出口——
    /// 比如任务页空状态上那个「去选一台服务器」。
    @Published var selectedTab: MainTab = .servers

    init() {
        let keychain = KeychainStore(service: "dev.ninesun.sshfox")
        self.keychain = keychain
        // 数据库持有 Keychain,删除主机/模型配置时才能连带清掉凭据。
        let database = AppDatabase(keychain: keychain)
        self.database = database
        let sessions = SSHSessionManager()
        self.sshSessions = sessions

        // TOFU:SSH 层捕获到主机公钥后写回数据库(供 UI 展示与后续强校验)。
        // 捕获失败也必须上抛到 UI,否则会永久停留在 acceptAnything。
        Task {
            await sessions.setHostKeyHandler { hostID, keys in
                Task { @MainActor in
                    database.recordHostKeys(hostID: hostID, keys: keys)
                }
            }
            await sessions.setHostKeyFailureHandler { hostID, message in
                Task { @MainActor in
                    database.noteHostKeyCaptureFailure(hostID: hostID, message: message)
                }
            }
        }
    }

    // MARK: - Secrets 便捷方法

    func hostSecret(for host: SSHHost) -> String? {
        keychain.read(key: SecretKey.host(host.id))
    }

    /// 写入凭据后必须丢弃该主机的内存会话,否则会继续使用旧 secret。
    /// 返回是否写入成功——失败时调用方要如实告诉用户,不能让人以为已经存好。
    @discardableResult
    func setHostSecret(_ secret: String, for host: SSHHost) -> Bool {
        let saved = keychain.save(key: SecretKey.host(host.id), value: secret)
        Task { await sshSessions.dropSession(hostID: host.id) }
        return saved
    }

    func modelAPIKey(for config: ModelConfiguration) -> String? {
        keychain.read(key: SecretKey.model(config.id))
    }

    @discardableResult
    func setModelAPIKey(_ key: String, for config: ModelConfiguration) -> Bool {
        keychain.save(key: SecretKey.model(config.id), value: key)
    }

    func deleteSecrets(for host: SSHHost) {
        keychain.delete(key: SecretKey.host(host.id))
        Task { await sshSessions.dropSession(hostID: host.id) }
    }

    /// 重置指纹后丢弃会话,下次连接重新走 TOFU。
    func resetHostKey(hostID: UUID) {
        database.resetHostKey(hostID: hostID)
        Task { await sshSessions.dropSession(hostID: hostID) }
    }

    /// 主机配置或凭据变更后统一使会话失效。
    func invalidateSSHSession(hostID: UUID) {
        Task { await sshSessions.dropSession(hostID: hostID) }
    }
}
