import Foundation
import Combine

/// macOS 端主机管理的窄接口,背后是与 iPhone 端共用的 `AppDatabase` + `AppState`。
///
/// 第一版 Mac 端自己读写 `hosts.json`。接入 AI 任务之后,工作区、任务都挂在主机上,
/// 主机就必须和它们在同一个数据库里(删主机要级联删工作区和任务)。文件名与格式一直和
/// iOS 相同,所以老数据原样被 `AppDatabase` 读进来;钥匙串 service 也沿用 Mac 第一版的
/// (见 `AppState.init`),已保存的凭据不会丢。
///
/// 保留这一层而不是让页面直接碰 `AppDatabase`:改密码 / 重置指纹之后必须让 AI 用的
/// exec 会话失效(硬约束 4b),这件事收在这里,页面不用记得。
@MainActor
final class HostStore: ObservableObject {
    let appState: AppState
    private var cancellable: AnyCancellable?

    init(appState: AppState) {
        self.appState = appState
        // 数据库变了,依赖主机列表的页面跟着刷新。
        cancellable = appState.database.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    private var db: AppDatabase { appState.database }

    var hosts: [SSHHost] { db.hosts }
    var storageWarning: String? { db.storageWarning }

    func host(id: UUID) -> SSHHost? {
        db.host(id: id)
    }

    /// 新增或更新。`secret` 为 nil 表示不修改已存凭据(编辑时没动密码框)。
    @discardableResult
    func upsert(_ host: SSHHost, secret: String?) -> Bool {
        db.upsertHost(host)
        guard let secret else {
            // 地址、端口、用户名可能变了:旧会话指向旧端点,丢掉。
            appState.invalidateSSHSession(hostID: host.id)
            return true
        }
        if secret.isEmpty {
            appState.deleteSecrets(for: host)
            return true
        }
        return appState.setHostSecret(secret, for: host)
    }

    /// 删除主机:连带删除它的工作区、任务与对话记录、钥匙串凭据。
    func delete(id: UUID) {
        guard let host = db.host(id: id) else { return }
        db.deleteHost(host)
        appState.invalidateSSHSession(hostID: id)
    }

    func secret(for hostID: UUID) -> String? {
        appState.keychain.read(key: SecretKey.host(hostID))
    }

    /// 已有工作区与任务的数量,删除确认框要把后果说成具体数字(同 iOS 硬约束 4g)。
    func dependents(of hostID: UUID) -> (workspaces: Int, tasks: Int) {
        let workspaceIDs = Set(db.workspaces.filter { $0.hostID == hostID }.map(\.id))
        let tasks = db.tasks.filter { workspaceIDs.contains($0.workspaceID) }.count
        return (workspaceIDs.count, tasks)
    }

    // MARK: - Host Key(TOFU)

    func recordHostKeys(hostID: UUID, keys: [HostKeyUtil.ParsedKey]) {
        db.recordHostKeys(hostID: hostID, keys: keys)
    }

    func resetHostKey(hostID: UUID) {
        appState.resetHostKey(hostID: hostID)
    }

    func markConnected(hostID: UUID) {
        guard var host = db.host(id: hostID) else { return }
        host.lastConnectedAt = Date()
        db.upsertHost(host)
    }
}
