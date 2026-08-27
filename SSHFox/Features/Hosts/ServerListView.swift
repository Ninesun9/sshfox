import SwiftUI

/// 导航路由。
///
/// 刻意只存 **id** 而不是整个值:`SSHHost` / `TaskRecord` 是值类型,
/// 把它们放进导航路径后,用户在详情页里改了名字或标题,路径里那份就成了旧快照。
/// 存 id、在目标页现查,顺带还能优雅处理"页面还开着但对象已被删除"。
enum ServerRoute: Hashable {
    case server(hostID: UUID)
    case task(taskID: UUID)
}

/// 第一页:服务器。
///
/// ⚠️ 这一页**不发任何 SSH 请求**。卡片上的每一项都来自本地:
/// 上次连接时间是 `SSHHost` 的已有字段,连接状态是会话管理器的内存快照,
/// 工作区与任务从本地数据库聚合。
/// 机器指标要连上去才知道,所以放在服务器详情页——点进去才付这个代价。
/// 不要为了"顺手看一眼负载"在这里偷偷拉一次:一台连不上就要处理超时与失败态,
/// 多台就要处理并发,再为了冷启动不空白加缓存,一路滑回不必要的复杂度。
struct ServerTabView: View {
    @State private var path: [ServerRoute] = []
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase

    var body: some View {
        NavigationStack(path: $path) {
            ServerListView()
                // 引导流程收尾时会把刚配好的服务器塞进来,直接落到它的详情页,
                // 而不是把用户丢在一个空列表前自己找入口。
                .onChange(of: appState.pendingServerID) { _, hostID in
                    guard let hostID, db.host(id: hostID) != nil else { return }
                    path = [.server(hostID: hostID)]
                    appState.pendingServerID = nil
                }
                .navigationDestination(for: ServerRoute.self) { route in
                    switch route {
                    case .server(let hostID):
                        if let host = db.host(id: hostID) {
                            ServerDetailView(host: host, path: $path)
                        } else {
                            ContentUnavailableView(
                                "服务器已删除",
                                systemImage: "server.rack",
                                description: Text("这台服务器已经不在列表里了。")
                            )
                        }
                    case .task(let taskID):
                        if let task = db.tasks.first(where: { $0.id == taskID }) {
                            TaskChatView(task: task)
                        } else {
                            ContentUnavailableView(
                                "任务已删除",
                                systemImage: "sparkles",
                                description: Text("这个任务已经不存在了。")
                            )
                        }
                    }
                }
        }
    }
}

/// 需要用户处理的任务(跨全部服务器)。
///
/// `waitingApproval` 排在最前:审批一旦没人点,`AgentRuntime` 会一直挂在
/// `CheckedContinuation` 上,表现成「AI 不动了」。
///
/// ⚠️ 但按当前架构,`waitingApproval` **只在对话页开着时存在**——
/// 离开页面 `detach()` 会把它转成 paused,冷启动 `reconcileInterruptedTasks` 也会。
/// 也就是说"任务在另一台服务器上等你确认"这个场景现在不可能出现,
/// 这一条要等 `AgentRuntime` 提升到 `AppState`(见 AGENTS.md P1)之后才会真正亮起。
/// 所以这里同时收集 `failed`:那是今天就会发生、而且第一页原本看不见的情况。
@MainActor
func tasksNeedingAttention(in db: AppDatabase) -> [TaskRecord] {
    db.tasks
        .filter { $0.status == .waitingApproval || $0.status == .failed }
        .sorted { lhs, rhs in
            if lhs.status != rhs.status { return lhs.status == .waitingApproval }
            return lhs.updatedAt > rhs.updatedAt
        }
}

struct ServerListView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @State private var showingAddHost = false
    @State private var connectedHosts: Set<UUID> = []

    var body: some View {
        List {
            attentionSection

            if db.hosts.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("还没有服务器", systemImage: "server.rack")
                    } description: {
                        Text("添加你的 Mac mini、Linux 主机或云服务器。远端只需要开启标准 SSH。")
                    } actions: {
                        Button("添加服务器") { showingAddHost = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }

            ForEach(db.hosts) { host in
                NavigationLink(value: ServerRoute.server(hostID: host.id)) {
                    ServerRowView(host: host, isConnected: connectedHosts.contains(host.id))
                }
            }
            .onDelete { indexSet in
                for index in indexSet { db.deleteHost(db.hosts[index]) }
            }
        }
        .navigationTitle("服务器")
        .toolbar {
            Button { showingAddHost = true } label: { Image(systemName: "plus") }
        }
        .sheet(isPresented: $showingAddHost) {
            NavigationStack { HostEditView(host: nil) }
        }
        // 纯内存查询,不发网络请求。回到本页时刷新一次即可覆盖
        // 「刚从详情页连过、退回来状态该变绿」这个主要场景。
        .task { connectedHosts = await appState.sshSessions.connectedHostIDs() }
    }

    @ViewBuilder
    private var attentionSection: some View {
        let items = tasksNeedingAttention(in: db)
        if !items.isEmpty {
            Section {
                ForEach(items) { task in
                    NavigationLink(value: ServerRoute.task(taskID: task.id)) {
                        AttentionRowView(task: task)
                    }
                }
            } header: {
                Label("需要你处理", systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
            }
        }
    }
}

// MARK: - 行

/// 服务器卡片。所有内容都是本地数据,渲染这一行不需要连接服务器。
private struct ServerRowView: View {
    @EnvironmentObject private var db: AppDatabase
    let host: SSHHost
    let isConnected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 7) {
                Circle()
                    .fill(isConnected ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 7, height: 7)
                Text(host.name)
                    .font(.headline)
                Spacer()
                Text(lastConnectedText)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Text("\(host.username)@\(host.hostname):\(String(host.port))")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            summaryLine
        }
        .padding(.vertical, 3)
    }

    private var lastConnectedText: String {
        guard let date = host.lastConnectedAt else { return "尚未连接过" }
        return date.formatted(.relative(presentation: .named))
    }

    private var summaryLine: some View {
        let workspaces = db.workspaces.filter { $0.hostID == host.id }
        let ids = Set(workspaces.map(\.id))
        let tasks = db.tasks.filter { ids.contains($0.workspaceID) }
        let failed = tasks.filter { $0.status == .failed }.count
        let waiting = tasks.filter { $0.status == .waitingApproval }.count

        return HStack(spacing: 6) {
            Text("\(workspaces.count) 个工作区 · \(tasks.count) 个任务")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if waiting > 0 {
                Text("\(waiting) 个等待确认")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.orange)
            }
            if failed > 0 {
                Text("\(failed) 个失败")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.red)
            }
        }
    }
}

/// 「需要你处理」里的一行:除了任务本身,还要说清它在哪台机器的哪个工作区,
/// 因为这一条是跨服务器聚合的。
private struct AttentionRowView: View {
    @EnvironmentObject private var db: AppDatabase
    let task: TaskRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(task.title.isEmpty ? "新对话" : task.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
            HStack(spacing: 8) {
                StatusBadge(status: task.status)
                Text(location)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    private var location: String {
        guard let workspace = db.workspace(id: task.workspaceID) else { return "工作区已删除" }
        let hostName = db.host(id: workspace.hostID)?.name ?? "未知服务器"
        return "\(hostName) · \(workspace.name)"
    }
}
