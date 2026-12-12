import SwiftUI

/// 导航路由。
///
/// 刻意只存 **id** 而不是整个值:`SSHHost` / `TaskRecord` 是值类型,
/// 把它们放进导航路径后,用户在详情页里改了名字或标题,路径里那份就成了旧快照。
/// 存 id、在目标页现查,顺带还能优雅处理"页面还开着但对象已被删除"。
/// 这个栈**只通到服务器详情页**,没有 `.task`。
///
/// 曾经有过一个 `.task(taskID:)`,让服务器详情页的任务列表能直接跳进对话。
/// 那条路径正是"人在服务器标签页里点一下、却落进对话、标签栏纹丝不动"的来源,
/// 已经连同那份任务列表一起撤掉(见 `ServerDetailView` 顶部注释)。
/// 要落到某个任务,走 `AppState.pendingTaskID` + `selectedTab`,标签栏会跟着切。
/// 不要把 `.task` 加回来。
enum ServerRoute: Hashable {
    case server(hostID: UUID)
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
                            ServerDetailView(host: host)
                        } else {
                            ContentUnavailableView(
                                "服务器已删除",
                                systemImage: "server.rack",
                                description: Text("这台服务器已经不在列表里了。")
                            )
                        }
                    }
                }
        }
    }
}

struct ServerListView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @EnvironmentObject private var store: PurchaseManager
    @State private var showingAddHost = false
    @State private var paywall: ProFeature?
    @State private var connectedHosts: Set<UUID> = []
    /// 滑动删除只负责**发起**:删主机会连带抹掉它下面的全部工作区、任务与对话转录,
    /// 不可恢复,滑动删除在 iOS 上「轻量、可撤销」的语义配不上这个后果(同硬约束 4g)。
    @State private var pendingDeletions: [SSHHost] = []

    var body: some View {
        List {
            if db.hosts.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("还没有服务器", systemImage: "server.rack")
                    } description: {
                        Text("添加你的 Mac mini、Linux 主机或云服务器。远端只需要开启标准 SSH。")
                    } actions: {
                        Button("添加服务器") { addHost() }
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
                pendingDeletions = indexSet.compactMap { db.hosts.indices.contains($0) ? db.hosts[$0] : nil }
            }
        }
        .navigationTitle("服务器")
        .toolbar {
            Button { addHost() } label: { Image(systemName: "plus") }
        }
        .confirmationDialog(
            pendingDeletions.count > 1
                ? "删除这 \(pendingDeletions.count) 台服务器?"
                : "删除「\(pendingDeletions.first?.name ?? "")」?",
            isPresented: .init(
                get: { !pendingDeletions.isEmpty },
                set: { if !$0 { pendingDeletions = [] } }
            ),
            presenting: pendingDeletions
        ) { hosts in
            Button("删除", role: .destructive) {
                // 走 AppState 而不是直接删库:删除必须同时丢弃这台主机的 SSH 会话,
                // 否则旧连接与旧凭据会一直活到下次凭据比对为止。
                for host in hosts { appState.deleteHost(host) }
                pendingDeletions = []
            }
            Button("取消", role: .cancel) {}
        } message: { hosts in
            let counts = hosts.reduce(into: (workspaces: 0, tasks: 0)) { total, host in
                let dependents = db.dependents(ofHostID: host.id)
                total.workspaces += dependents.workspaces
                total.tasks += dependents.tasks
            }
            Text(AppState.hostDeletionMessage(workspaces: counts.workspaces, tasks: counts.tasks))
        }
        .sheet(isPresented: $showingAddHost) {
            NavigationStack { HostEditView(host: nil) }
        }
        .sheet(item: $paywall) { PaywallView(trigger: $0) }
        // 纯内存查询,不发网络请求。回到本页时刷新一次即可覆盖
        // 「刚从详情页连过、退回来状态该变绿」这个主要场景。
        .task { connectedHosts = await appState.sshSessions.connectedHostIDs() }
    }

    private func addHost() {
        if Entitlements.canAddHost(isPro: store.isPro, currentCount: db.hosts.count) {
            showingAddHost = true
        } else {
            paywall = .multipleHosts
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
        return date.formatted(.relative(presentation: .named).locale(.app))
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
                    .foregroundStyle(Color.caution)
            }
            if failed > 0 {
                Text("\(failed) 个失败")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.red)
            }
        }
    }
}
