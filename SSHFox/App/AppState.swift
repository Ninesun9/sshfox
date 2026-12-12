import Foundation
import Combine

/// 底部导航的四个位置。
///
/// 顺序按使用频率:服务器和任务是每天要碰的,Skills 一年改两次,设置更少。
/// 高频的靠左,离拇指近。
enum MainTab: Int, Hashable, CaseIterable, Identifiable {
    case servers
    case tasks
    case skills
    case settings

    var id: Int { rawValue }

    /// 标题与图标放在这里,是因为标签栏(紧凑宽度)和侧边栏(常规宽度)要渲染同一份;
    /// 写两遍迟早会改歪一处。
    var title: String {
        switch self {
        case .servers: return "服务器"
        case .tasks: return "任务"
        case .skills: return "Skills"
        case .settings: return "设置"
        }
    }

    var systemImage: String {
        switch self {
        case .servers: return "server.rack"
        case .tasks: return "sparkles"
        case .skills: return "books.vertical"
        case .settings: return "gearshape"
        }
    }
}

/// 全局依赖容器:数据库、Keychain、SSH 会话管理。
@MainActor
final class AppState: ObservableObject {
    let database: AppDatabase
    let keychain: KeychainStore
    let sshSessions: SSHSessionManager
    let forwards = PortForwards()
    /// 内购与 Pro 权益。单独作为 environmentObject 注入——嵌套的 ObservableObject
    /// 不会把变化冒泡到 AppState,视图要直接观察它才会在购买后刷新。
    let store = PurchaseManager()
    /// 任务运行时托管:任务脱离页面存活、可并行。见 `TaskRunHub` 与 docs/CONTROL_PLANE.md §2。
    private(set) lazy var runs = TaskRunHub(appState: self)
    /// 总管的对话控制器(docs/CONTROL_PLANE.md §6b)。第一次打开总管页时才建。
    private(set) lazy var coordinator = CoordinatorViewModel(appState: self)
    /// 本机通知:任务等你确认 / 完成 / 失败 / 暂停时提醒。见 `TaskNotifier`。
    let notifier = TaskNotifier()

    /// 请求第一页打开某台服务器的详情。
    ///
    /// 用来把引导流程的收尾接到真实动作上:三步清单勾完之后,原本只是 dismiss 回一个空列表,
    /// 用户还得自己找入口。现在直接落在刚配好的那台机器上。
    /// 存 UUID 而不是导航路由,免得 App 层反过来依赖 Features 层的类型。
    @Published var pendingServerID: UUID?

    /// 请求第二页打开某个任务。
    ///
    /// 和 `pendingServerID` 同一套路数,用在"动作发生在别的页、落点却在任务页"的场合——
    /// 目前唯一的用户是服务器详情页把远端任务拉到本机之后。
    ///
    /// ⚠️ 配套动作是**同时把 `selectedTab` 切到 `.tasks`**,两件事不能只做一件。
    /// 只改路径不切页,用户会停在服务器页而对话在看不见的地方打开了;
    /// 只切页不改路径,用户得自己在列表里找刚拉下来的那条。
    @Published var pendingTaskID: UUID?

    /// 当前选中的底部页。放在这里是为了让跨页跳转有个统一出口——
    /// 比如任务页空状态上那个「去选一台服务器」。
    @Published var selectedTab: MainTab = .servers

    init() {
        #if os(macOS)
        // Mac 端从第一版起就用这个 service 存主机凭据,沿用它,已保存的密码/私钥才读得回来。
        let keychain = KeychainStore(service: "dev.ninesun.SSHFoxMac")
        #else
        let keychain = KeychainStore(service: "dev.ninesun.sshfox")
        #endif
        self.keychain = keychain
        // 数据库持有 Keychain,删除主机/模型配置时才能连带清掉凭据。
        let database = AppDatabase(keychain: keychain)
        self.database = database
        let sessions = SSHSessionManager(jumpResolver: { target in
            try SSHRoute.gateways(for: target, hosts: database.hosts).map { gateway in
                guard let secret = keychain.read(key: SecretKey.host(gateway.id)), !secret.isEmpty else {
                    throw SSHServiceError.authenticationFailed("请先为跳板机「\(gateway.name)」保存凭据。")
                }
                return SSHRoute.Hop(host: gateway, secret: secret)
            }
        })
        self.sshSessions = sessions

        // 点通知落到对应任务。delegate 要在启动时就位,从通知冷启动的点击才接得住。
        notifier.install()
        notifier.onOpenTask = { [weak self] taskID in
            self?.openTask(taskID)
        }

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

    /// 从别处(通知、别的页)落到某个任务。两件事一起做(硬约束 4f):
    /// iPhone 的任务页消费 `pendingTaskID`,Mac 主窗口消费它打开任务标签页。
    func openTask(_ taskID: UUID) {
        guard database.tasks.contains(where: { $0.id == taskID }) else { return }
        pendingTaskID = taskID
        selectedTab = .tasks
    }

    // MARK: - Secrets 便捷方法

    /// 本机没有凭据,给空串而不是 nil:调用方把 nil 当「缺少凭据」拦下。
    func hostSecret(for host: SSHHost) -> String? {
        if host.isLocal { return "" }
        return keychain.read(key: SecretKey.host(host.id))
    }

    /// 写入凭据后必须丢弃该主机的内存会话,否则会继续使用旧 secret。
    /// 返回是否写入成功——失败时调用方要如实告诉用户,不能让人以为已经存好。
    @discardableResult
    func setHostSecret(_ secret: String, for host: SSHHost) -> Bool {
        let saved = keychain.save(key: SecretKey.host(host.id), value: secret)
        invalidateSSHSession(hostID: host.id)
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
        invalidateSSHSession(hostID: host.id)
    }

    /// 重置指纹后丢弃会话,下次连接重新走 TOFU。
    func resetHostKey(hostID: UUID) {
        database.resetHostKey(hostID: hostID)
        invalidateSSHSession(hostID: hostID)
    }

    /// 删除一台服务器:级联删掉它的工作区、任务与对话转录(不可恢复)。
    ///
    /// 刻意做成 AppState 上的唯一入口,而不是让页面直接调 `database.deleteHost`:
    /// 删掉主机必须同时丢弃它的 SSH 会话(硬约束 4b 的同一类问题)——
    /// 会话里缓存着旧凭据,不丢的话连接会一直活到下次凭据比对为止。
    func deleteHost(_ host: SSHHost) {
        // 先失效会话再删记录:invalidateSSHSession 要顺着 jumpHostID 找下游主机,
        // 记录删掉之后就找不到了。
        invalidateSSHSession(hostID: host.id)
        database.deleteHost(host)
    }

    /// 删除确认框的文案(纯函数,便于单测):把后果说成具体数字(同硬约束 4g)。
    static func hostDeletionMessage(workspaces: Int, tasks: Int) -> String {
        var parts = ["会同时从钥匙串删除保存的密码或私钥。"]
        if workspaces > 0 || tasks > 0 {
            parts.append("它的 \(workspaces) 个工作区、\(tasks) 个任务和对话记录会一并删除,不可恢复。")
        } else {
            parts.append("这个操作不可恢复。")
        }
        return parts.joined()
    }

    /// 主机配置或凭据变更后统一使会话失效。
    func invalidateSSHSession(hostID: UUID) {
        var affected: Set<UUID> = [hostID]
        // 上游凭据变化时，下游仍持有旧连接，沿引用关系一并失效。
        while let next = database.hosts.first(where: { host in
            !affected.contains(host.id) && host.jumpHostID.map(affected.contains) == true
        }) { affected.insert(next.id) }
        for id in affected {
            forwards.invalidate(id)
            Task { await sshSessions.dropSession(hostID: id) }
        }
    }
}
