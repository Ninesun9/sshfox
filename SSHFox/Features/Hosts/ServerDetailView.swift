import SwiftUI

/// 一台服务器的全部内容:实时状态、终端、工作区、后台 Job、连接设置。
///
/// 这一页回答的是「**这台机器**怎么样、我要不要手动进去敲两下、我在它上面开了哪些目录」。
/// 全都是围绕机器本身的问题,所以放在一起才成立。
///
/// ## 这一页不列任务,也不跳进对话
///
/// 曾经这里按工作区分组列出全部任务,点一下直接进对话。两个问题:
///
/// 1. **重复**——任务页已经是跨服务器的平铺列表,每行都标了「服务器 · 工作区」,
///    这里再列一遍没有新增信息。
/// 2. **跳转错位**——人在「服务器」标签页里点一下,却落进了对话,而标签栏纹丝不动。
///    这正是当初撤掉「＋新任务」要治的病(见 AGENTS.md 4e),当时只治了创建、没治查看。
///
/// 所以任务列表整块撤掉,`ServerRoute` 里那个 `.task` 也一并删了——
/// 让这条路径在**编译期**就不存在,比写一条注释叮嘱后人不要加回来管用。
/// 需要落到某个任务时(拉取远端任务)走 `AppState.pendingTaskID` + `selectedTab`,
/// 标签栏会跟着切过去。
///
/// 工作区仍然留在这里,因为它问的是「这台机器上开了哪些目录」,是机器的属性;
/// 而且这是**唯一**能看到并删掉工作区的地方。
struct ServerDetailView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @EnvironmentObject private var store: PurchaseManager
    @State private var paywall: ProFeature?

    let host: SSHHost

    @State private var showingForwards = false
    @State private var showingTerminal = false
    /// 文件管理从哪里开始;nil = 没打开。
    @State private var fileBrowserStart: FileBrowserModel.Start?
    @State private var showingEdit = false
    @State private var pickingWorkspace = false
    /// 等待确认删除的工作区。删除会级联清掉任务与转录,必须先让用户确认。
    @State private var pendingWorkspaceDeletion: Workspace?
    @State private var showingHandoff = false
    @State private var refreshingJobs = false
    @State private var killingJobID: String?
    @State private var jobError: String?

    /// 监控状态由详情页持有:概览与流量被拆成两段渲染(中间夹着终端和工作台),
    /// 两段必须共用同一份轮询数据,否则会变成每 2 秒两条 SSH 命令。
    @StateObject private var metrics: ServerMetricsModel

    init(host: SSHHost) {
        self.host = host
        self._metrics = StateObject(wrappedValue: ServerMetricsModel(host: host))
    }

    /// 始终以数据库里的最新记录为准:编辑连接、TOFU 采集指纹之后,
    /// 传进来的这份 `host` 就是旧快照了。
    private var live: SSHHost { db.host(id: host.id) ?? host }

    private var workspaces: [Workspace] {
        db.workspaces.filter { $0.hostID == host.id }
    }

    var body: some View {
        List {
            // 顺序是刻意的:一眼要看的指标(到系统负载为止)在最上,
            // 紧接着是可操作的东西——终端与工作台,
            // 流量数值和两张趋势图加起来接近一屏高、又不是每次都读,放到它们之后。
            Section {
                ServerMetricsOverviewSection(model: metrics)
                    .listRowInsets(EdgeInsets(top: 12, leading: 0, bottom: 12, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            Section {
                Button {
                    showingTerminal = true
                } label: {
                    Label("打开终端", systemImage: "terminal.fill")
                        .font(.body.weight(.medium))
                }
                Button { showingForwards = true } label: {
                    Label("端口转发", systemImage: "arrow.left.arrow.right")
                }
                Button {
                    fileBrowserStart = .home
                } label: {
                    Label("文件", systemImage: "folder")
                        .font(.body.weight(.medium))
                }
                Button {
                    fileBrowserStart = .cache
                } label: {
                    Label("缓存文件夹", systemImage: "tray.full")
                }
            } footer: {
                Text("缓存文件夹是服务器之间收发文件的落脚点(\(live.cacheFolder))。")
            }

            workspaceSection

            // 连不上时整节不渲染:只让内部返回空视图的话,
            // Section 本身还在,List 里会多出一条空白行。
            if metrics.hasSnapshot {
                Section {
                    ServerMetricsTrafficSection(model: metrics)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 12, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }

            jobsSection

            remoteTasksSection

            connectionSection
        }
        .navigationTitle(live.name)
        .navigationBarTitleDisplayMode(.inline)
        // 轮询绑在页面上,离开即取消。
        .task { await metrics.run(appState: appState) }
        .sheet(isPresented: $showingForwards) {
            ForwardView(manager: appState.forwards, hostID: live.id)
        }
        .sheet(isPresented: $showingTerminal) {
            NavigationStack { ConsoleView(host: live) }
        }
        .sheet(
            isPresented: .init(
                get: { fileBrowserStart != nil },
                set: { if !$0 { fileBrowserStart = nil } }
            )
        ) {
            NavigationStack {
                FileBrowserView(host: live, appState: appState, start: fileBrowserStart ?? .home)
            }
        }
        .sheet(isPresented: $showingEdit) {
            NavigationStack { HostEditView(host: live) }
        }
        .sheet(isPresented: $pickingWorkspace) {
            NavigationStack { RemoteDirectoryPickerView(host: live) }
        }
        .sheet(item: $paywall) { PaywallView(trigger: $0) }
        // 删工作区是**不可恢复**的级联删除,所以确认框里必须把连带后果说成具体数字,
        // 而不是一句笼统的「确定删除吗」——用户对"3 个任务"有感觉,对"相关数据"没有。
        .alert(
            "删除工作区?",
            isPresented: .init(
                get: { pendingWorkspaceDeletion != nil },
                set: { if !$0 { pendingWorkspaceDeletion = nil } }
            ),
            presenting: pendingWorkspaceDeletion
        ) { workspace in
            Button("删除", role: .destructive) {
                db.deleteWorkspace(workspace)
                pendingWorkspaceDeletion = nil
            }
            Button("取消", role: .cancel) { pendingWorkspaceDeletion = nil }
        } message: { workspace in
            let count = taskCount(in: workspace)
            Text(
                count == 0
                    ? "「\(workspace.name)」会从本机移除。服务器上的文件不受影响。"
                    : "「\(workspace.name)」下的 \(count) 个任务和它们的对话记录会一并删除,无法恢复。"
                        + "服务器上的文件不受影响。"
            )
        }
    }

    // MARK: - 工作台

    /// 这台机器上开了哪些目录。**只管工作区本身,不列任务**——理由见类型顶部注释。
    ///
    /// 每行标出该工作区下的任务数,不是为了让人点进去,而是因为删除会连带删掉它们,
    /// 用户得先看见这个数字。
    @ViewBuilder
    private var workspaceSection: some View {
        Section {
            if workspaces.isEmpty {
                Text("还没有工作区。AI 只能读写你选定的目录,先添加一个。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(workspaces) { workspace in
                VStack(alignment: .leading, spacing: 3) {
                    Text(workspace.name)
                    Text(workspace.remotePath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    if taskCount(in: workspace) > 0 {
                        Text("\(taskCount(in: workspace)) 个任务")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            // 不用 `.onDelete` 直接删:删工作区会连带抹掉它下面的全部任务与对话转录,
            // 而且不可恢复。滑动删除在 iOS 上是"轻量、可撤销"的语义,配不上这个后果,
            // 所以滑动只是**发起**删除,真正执行要过下面那道确认。
            .onDelete { indexSet in
                pendingWorkspaceDeletion = indexSet.map { workspaces[$0] }.first
            }

            Button {
                if Entitlements.canAddWorkspace(isPro: store.isPro, currentCount: db.workspaces.count) {
                    pickingWorkspace = true
                } else {
                    paywall = .moreWorkspaces
                }
            } label: {
                Label("添加工作区", systemImage: "plus")
            }
        } header: {
            Text("工作区")
        } footer: {
            Text("AI 只能读写你选定的目录。任务在「任务」页里查看。")
        }
    }

    private func taskCount(in workspace: Workspace) -> Int {
        db.tasks.count { $0.workspaceID == workspace.id }
    }

    // MARK: - 后台任务

    /// 「我这台机器上现在有什么在跑」。
    ///
    /// 显示的是**最后一次已知**的状态,不是实时的——真实状态在服务器上,
    /// 要连上去才知道。所以这一节默认只渲染本地登记,刷新由用户点。
    /// 这与第一页不发 SSH 是同一条原则:代价只在你主动要看的时候才付。
    @ViewBuilder
    private var jobsSection: some View {
        let items = db.jobs(hostID: live.id)
        if !items.isEmpty {
            Section {
                ForEach(items) { job in
                    JobRowView(job: job, isKilling: killingJobID == job.id) {
                        Task { await kill(job) }
                    }
                    .swipeActions(edge: .trailing) {
                        // 只删本地登记,不动远端进程——那是两件事,别混在一个手势里。
                        Button("移除记录", role: .destructive) { db.deleteJob(job) }
                    }
                }

                Button {
                    Task { await refreshJobs() }
                } label: {
                    if refreshingJobs {
                        HStack { ProgressView(); Text("正在查询…") }
                    } else {
                        Label("刷新状态", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(refreshingJobs)

                if let jobError {
                    Text(jobError)
                        .font(.caption)
                        .foregroundStyle(Color.caution)
                }
            } header: {
                Text("后台任务")
            } footer: {
                Text("手机断开后仍在服务器上运行。状态为上次查询的结果。")
            }
        }
    }

    private func refreshJobs() async {
        refreshingJobs = true
        jobError = nil
        defer { refreshingJobs = false }
        guard let secret = appState.hostSecret(for: live) else {
            jobError = "找不到该主机的凭据。"
            return
        }
        let ssh = await appState.sshSessions.service(for: live, secret: secret)
        do {
            let states = try await JobTools.fetchStatuses(ssh: ssh)
            // 查询没提到的 Job 说明远端目录没了,交给 db 标成「记录已清理」。
            db.updateJobStates(states, onHostJobIDs: Set(db.jobs(hostID: live.id).map(\.id)))
        } catch {
            jobError = error.localizedDescription
        }
    }

    private func kill(_ job: JobRecord) async {
        killingJobID = job.id
        jobError = nil
        defer { killingJobID = nil }
        guard let secret = appState.hostSecret(for: live) else {
            jobError = "找不到该主机的凭据。"
            return
        }
        let ssh = await appState.sshSessions.service(for: live, secret: secret)
        do {
            _ = try await ssh.run(JobTools.killScript(jobID: job.id), cwd: nil, timeout: 15)
            // 终止信号发出去不代表进程立刻没了,拉一次真实状态再更新,别自己猜。
            await refreshJobs()
        } catch {
            jobError = error.localizedDescription
        }
    }

    private var remoteTasksSection: some View {
        Section {
            Button { showingHandoff = true } label: {
                Label("跨设备接续", systemImage: "laptopcomputer.and.iphone")
            }
        }
        .sheet(isPresented: $showingHandoff) { TaskHandoffView(hostID: host.id) }
    }

    // MARK: - 连接

    private var connectionSection: some View {
        Section {
            LabeledContent("地址") {
                Text("\(live.username)@\(live.hostname):\(String(live.port))")
                    .font(.caption.monospaced())
            }

            if live.displayFingerprints.isEmpty {
                Label(
                    "尚未记录主机指纹。首次成功连接后自动采集;若一直为空,主机身份校验未启用。",
                    systemImage: "exclamationmark.shield"
                )
                .font(.caption)
                .foregroundStyle(Color.caution)
            } else {
                ForEach(live.displayFingerprints, id: \.self) { fingerprint in
                    Text(fingerprint)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }

            if let warning = db.hostKeyWarnings[live.id] {
                Text(warning)
                    .font(.caption)
                    .foregroundStyle(Color.caution)
                Button("知道了") { db.dismissHostKeyWarning(hostID: live.id) }
            }

            Button {
                showingEdit = true
            } label: {
                Label("编辑连接", systemImage: "slider.horizontal.3")
            }
        } header: {
            Text("连接")
        }
    }
}
