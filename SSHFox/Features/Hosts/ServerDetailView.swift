import SwiftUI

/// 一台服务器的全部内容:实时状态、终端、工作台、连接设置。
///
/// 这一页回答三个问题——它现在怎么样、我要不要手动进去敲两下、我在它上面有哪些活。
/// 三个问题都是围绕「这台机器」问的,所以放在一起才成立。
///
/// 工作区**不是**一个导航层级,而是任务列表的分组标题。
/// 做成 服务器 → 工作区 → 任务 → 对话 就是四跳,当分组用能省掉一层。
struct ServerDetailView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase

    let host: SSHHost
    @Binding var path: [ServerRoute]

    @State private var showingTerminal = false
    @State private var showingEdit = false
    @State private var pickingWorkspace = false
    @State private var remoteTasks: [RemoteTaskStore.Meta]?
    @State private var loadingRemoteTasks = false
    @State private var remoteTaskError: String?
    @State private var pullingTaskID: UUID?
    @State private var refreshingJobs = false
    @State private var killingJobID: String?
    @State private var jobError: String?

    /// 监控状态由详情页持有:概览与流量被拆成两段渲染(中间夹着终端和工作台),
    /// 两段必须共用同一份轮询数据,否则会变成每 2 秒两条 SSH 命令。
    @StateObject private var metrics: ServerMetricsModel

    init(host: SSHHost, path: Binding<[ServerRoute]>) {
        self.host = host
        self._path = path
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
            } footer: {
                Text("原始 PTY 终端,用于排障和 AI 工具覆盖不到的操作。")
            }

            workbenchSections

            Section {
                Button {
                    pickingWorkspace = true
                } label: {
                    Label("添加工作区", systemImage: "plus")
                }
            } footer: {
                Text("在这台服务器上挑一个项目目录。AI 的所有文件操作都被限制在所选目录之内。")
            }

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
        .sheet(isPresented: $showingTerminal) {
            NavigationStack { ConsoleView(host: live) }
        }
        .sheet(isPresented: $showingEdit) {
            NavigationStack { HostEditView(host: live) }
        }
        .sheet(isPresented: $pickingWorkspace) {
            NavigationStack { RemoteDirectoryPickerView(host: live) }
        }
    }

    // MARK: - 工作台

    @ViewBuilder
    private var workbenchSections: some View {
        if workspaces.isEmpty {
            Section {
                Text("还没有工作区。添加一个项目目录后,就可以在这里派任务给 AI。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("工作台")
            }
        } else {
            ForEach(workspaces) { workspace in
                let items = tasks(in: workspace)
                Section {
                    if items.isEmpty {
                        Text("还没有任务")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(items) { task in
                        NavigationLink(value: ServerRoute.task(taskID: task.id)) {
                            TaskRowView(task: task)
                        }
                    }
                    .onDelete { indexSet in
                        for index in indexSet { db.deleteTask(items[index]) }
                    }
                    Button {
                        startTask(in: workspace)
                    } label: {
                        Label("新任务", systemImage: "plus")
                            .font(.subheadline)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(workspace.name)
                        Text(workspace.remotePath)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                            .textCase(nil)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
            }
        }
    }

    private func tasks(in workspace: Workspace) -> [TaskRecord] {
        db.tasks
            .filter { $0.workspaceID == workspace.id }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    /// 直接建任务并推进对话,不再经过表单。
    ///
    /// 工作区由「新任务」按钮所在的分组决定,所以没有可问的;标题留空,
    /// `TaskChatViewModel.send` 会用第一条消息的前 60 字补上。
    private func startTask(in workspace: Workspace) {
        let task = TaskRecord(workspaceID: workspace.id, title: "", status: .paused)
        db.upsertTask(task)
        path.append(.task(taskID: task.id))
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
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("后台任务")
            } footer: {
                Text("这些命令用 nohup 起在服务器上,手机断开也会继续跑。状态是上次查询的结果,点「刷新状态」一次查全部。")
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

    // MARK: - 服务器上的任务(跨设备接续)

    /// 刻意做成**按需加载**而不是进页面就拉。
    ///
    /// 大多数时候用户进详情页是要看状态或开终端,不是来找旧任务的。
    /// 自动拉一次等于给每次进页面加一趟往返,换来一个多数时候没人看的列表。
    @ViewBuilder
    private var remoteTasksSection: some View {
        if live.syncsTasksToServer {
            Section {
                if let remoteTasks {
                    if remoteTasks.isEmpty {
                        Text("这台服务器上还没有同步过的任务。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(remoteTasks) { meta in
                        RemoteTaskRow(
                            meta: meta,
                            existsLocally: db.tasks.contains { $0.id == meta.taskID },
                            isPulling: pullingTaskID == meta.taskID
                        ) {
                            Task { await pull(meta) }
                        }
                    }
                }

                Button {
                    Task { await loadRemoteTasks() }
                } label: {
                    if loadingRemoteTasks {
                        HStack { ProgressView(); Text("正在读取…") }
                    } else {
                        Label(
                            remoteTasks == nil ? "查看服务器上的任务" : "刷新",
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                    }
                }
                .disabled(loadingRemoteTasks)

                if let remoteTaskError {
                    Text(remoteTaskError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("服务器上的任务")
            } footer: {
                Text("其他设备同步上来的任务会出现在这里,拉下来就能接着聊。工作区按远端路径认领,本机没有的会自动补上。")
            }
        }
    }

    private func loadRemoteTasks() async {
        loadingRemoteTasks = true
        remoteTaskError = nil
        defer { loadingRemoteTasks = false }
        guard let secret = appState.hostSecret(for: live) else {
            remoteTaskError = "找不到该主机的凭据。"
            return
        }
        let ssh = await appState.sshSessions.service(for: live, secret: secret)
        do {
            remoteTasks = try await RemoteTaskStore.list(ssh: ssh)
        } catch {
            remoteTaskError = error.localizedDescription
        }
    }

    /// 拉一条远端任务到本机。
    ///
    /// 本地已有同一个任务时**合并**而不是覆盖:转录是只追加的,
    /// 取公共前缀加两边的尾巴就不会丢消息(见 `RemoteTaskStore.mergeTranscripts`)。
    private func pull(_ meta: RemoteTaskStore.Meta) async {
        pullingTaskID = meta.taskID
        remoteTaskError = nil
        defer { pullingTaskID = nil }

        guard let secret = appState.hostSecret(for: live) else {
            remoteTaskError = "找不到该主机的凭据。"
            return
        }
        let ssh = await appState.sshSessions.service(for: live, secret: secret)
        do {
            let record = try await RemoteTaskStore.pull(taskID: meta.taskID, ssh: ssh)
            // 跨设备靠**路径**认工作区:同一个目录在另一台设备上是另一个 UUID。
            let workspace = db.workspaces.first {
                $0.hostID == live.id && $0.remotePath == record.workspacePath
            } ?? {
                let created = Workspace(
                    hostID: live.id,
                    name: record.workspaceName,
                    remotePath: record.workspacePath,
                    gitRoot: record.gitRoot
                )
                db.upsertWorkspace(created)
                return created
            }()

            let merged = RemoteTaskStore.mergeTranscripts(
                local: db.loadTranscript(taskID: record.taskID),
                remote: record.messages
            )
            db.saveTranscript(merged, taskID: record.taskID)

            var task = db.tasks.first { $0.id == record.taskID }
                ?? TaskRecord(id: record.taskID, workspaceID: workspace.id, title: record.title)
            task.workspaceID = workspace.id
            if task.title.isEmpty { task.title = record.title }
            task.tokensIn = record.tokensIn
            task.tokensOut = record.tokensOut
            task.enabledSkillKeys = record.enabledSkillKeys
            // 拉下来的任务一律是暂停态:那台设备上的 AgentRuntime 不在这里,
            // 直接标成「执行中」会是个谎。用户发下一条消息就会重新起来。
            task.status = .paused
            db.upsertTask(task)

            path.append(.task(taskID: task.id))
        } catch {
            remoteTaskError = error.localizedDescription
        }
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
                .foregroundStyle(.orange)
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
                    .foregroundStyle(.orange)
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

// MARK: - 远端任务行

private struct RemoteTaskRow: View {
    let meta: RemoteTaskStore.Meta
    let existsLocally: Bool
    let isPulling: Bool
    let onPull: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(meta.displayTitle)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                Text("\(meta.workspaceName) · \(meta.messageCount) 条消息")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("来自 \(meta.deviceLabel) · \(meta.updatedAt.formatted(.relative(presentation: .named)))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 0)
            if isPulling {
                ProgressView().controlSize(.small)
            } else {
                Button(existsLocally ? "合并" : "拉取") { onPull() }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 后台任务行

private struct JobRowView: View {
    let job: JobRecord
    let isKilling: Bool
    let onKill: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(job.command)
                .font(.caption.monospaced())
                .lineLimit(2)

            HStack(spacing: 8) {
                Label(stateText, systemImage: icon)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(tint)
                Text(job.startedAt.formatted(.relative(presentation: .named)) + "启动")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                if job.state.isActive {
                    if isKilling {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("终止", role: .destructive) { onKill() }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.bordered)
                    }
                }
            }

            if let checkedAt = job.checkedAt {
                Text("状态更新于 " + checkedAt.formatted(.relative(presentation: .named)))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                Text("尚未查询过状态")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 3)
    }

    private var stateText: String {
        if job.state == .finished, let code = job.exitCode {
            return code == 0 ? "已结束 · 成功" : "已结束 · 退出码 \(code)"
        }
        return job.state.displayName
    }

    private var icon: String {
        switch job.state {
        case .running: return "circle.dotted"
        case .finished: return job.didFail ? "xmark.circle.fill" : "checkmark.circle.fill"
        case .zombie, .unknown: return "questionmark.circle"
        case .gone: return "trash.circle"
        }
    }

    private var tint: Color {
        switch job.state {
        case .running: return .blue
        case .finished: return job.didFail ? .red : .green
        case .zombie, .unknown: return .orange
        case .gone: return .secondary
        }
    }
}
