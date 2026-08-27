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
/// 上次连接时间是 `SSHHost` 的已有字段,工作区与任务从本地数据库聚合。
/// 机器指标要连上去才知道,所以放在服务器详情页——点进去才付这个代价。
/// 不要为了"顺手看一眼负载"在这里偷偷拉一次:一台连不上就要处理超时与失败态,
/// 多台就要处理并发,再为了冷启动不空白加缓存,一路滑回不必要的复杂度。
struct ServerTabView: View {
    @State private var path: [ServerRoute] = []
    @EnvironmentObject private var db: AppDatabase

    var body: some View {
        NavigationStack(path: $path) {
            ServerListView()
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

struct ServerListView: View {
    @EnvironmentObject private var db: AppDatabase
    @State private var showingAddHost = false

    var body: some View {
        List {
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
                    ServerRowView(host: host)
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
    }
}

/// 服务器卡片。所有内容都是本地数据,渲染这一行不需要连接服务器。
private struct ServerRowView: View {
    @EnvironmentObject private var db: AppDatabase
    let host: SSHHost

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(host.name)
                .font(.headline)
            Text("\(host.username)@\(host.hostname):\(String(host.port))")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            if let date = host.lastConnectedAt {
                Text("上次连接 \(date.formatted(.relative(presentation: .named)))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                Text("尚未连接过")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }
}
