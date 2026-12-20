import SwiftUI

/// 侧边栏的一行。选中状态由「当前聚焦的窗格」反推,而不是另存一份——
/// 切标签页、点分屏时侧边栏的高亮自然跟着走,不会出现两边对不上。
enum SidebarItem: Hashable {
    case local
    case host(UUID)
    case task(UUID)
    case coordinator
    case runBoard
}

/// 侧边栏:实心深色底(不用系统半透明材质),顶部一行留给红绿灯,
/// 主机用彩色图标块 + 名字 / 地址两行,和 Termius 一类工具的主机列表同一个读法。
struct SidebarView: View {
    @EnvironmentObject private var hosts: HostStore
    @EnvironmentObject private var db: AppDatabase
    @ObservedObject var workspace: TerminalWorkspace
    /// 展开了「正在运行」下拉的服务器。默认全收起,不跨启动记住。
    @State private var handoffHost: SSHHost?
    @State private var showingCodex = false
    @SceneStorage("sshfox.sidebar.nodeMode") private var nodeMode = false
    @State private var otherConnections = false
    @State private var selectedJob: JobRecord?
    @State private var forwarding: SSHHost?
    @State private var expandedHosts: Set<UUID> = []

    let barHeight: CGFloat
    let onToggleSidebar: () -> Void
    let onAddHost: () -> Void
    let onEditHost: (SSHHost) -> Void
    let onDeleteHost: (SSHHost) -> Void
    let onImport: () -> Void
    let onShowMemos: (UUID) -> Void
    let onBrowseFiles: (SSHHost, FileBrowserModel.Start) -> Void
    let onNewTask: () -> Void
    let onDeleteTask: (TaskRecord) -> Void

    var body: some View {
        VStack(spacing: 0) {
            // 红绿灯那一行:空白处拖动窗口,右侧收起侧边栏。
            HStack {
                Color.clear.windowDragArea()
                Button(action: onToggleSidebar) { Image(systemName: "sidebar.left") }
                    .buttonStyle(HoverIconButtonStyle(size: 26))
                    .help("隐藏侧边栏 (⌃⌘S)")
            }
            .padding(.trailing, 8)
            .frame(height: barHeight)

            VStack(spacing: 4) {
                HStack(spacing: 10) {
                    FoxBrand().frame(width: 30, height: 30)
                    Text("SSHFox").font(.system(size: 20, weight: .semibold))
                    Spacer()
                }.padding(.horizontal, 10).padding(.bottom, 12)
                Picker("侧栏", selection: $nodeMode) {
                    Text("任务").tag(false)
                    Text("节点").tag(true)
                }.pickerStyle(.segmented).labelsHidden().padding(.horizontal, 4).padding(.bottom, 8)
                if !nodeMode {
                    Button { workspace.openTask(DeskPage.chat.id) } label: {
                        Label("新对话", systemImage: "square.and.pencil")
                            .frame(maxWidth: .infinity).padding(.vertical, 4)
                    }.buttonStyle(.borderedProminent).padding(.horizontal, 4)
                }
                ForEach(nodeMode ? [DeskPage.list, .monitor] : [DeskPage.flow]) { page in
                    let active = currentItem == .task(page.id)
                    SidebarRow(isSelected: active, action: { workspace.openTask(page.id) }) {
                        Image(systemName: page.symbol).frame(width: 24)
                            .foregroundStyle(active ? Color.cyan : Palette.textSecondary)
                        Text(page.rawValue).font(.system(size: 14, weight: .medium))
                        Spacer()
                        if page == .list { CountBadge(count: db.fleetHosts.count) }
                    }
                }
            }.padding(.horizontal, 10).padding(.vertical, 12)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if nodeMode { nodeList } else { taskList }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
            .scrollIndicators(.never)

            Hairline()
            SidebarFooter()
        }
        .background(Palette.chrome)
        .sheet(isPresented: $showingCodex) { CodexDispatchView() }
        .sheet(item: $selectedJob) { job in
            CodexDispatchView(initialJobID: job.id)
        }
        .sheet(item: $forwarding) { host in
            ForwardView(manager: hosts.appState.forwards, hostID: host.id)
                .frame(width: 480, height: 550)
        }
        .sheet(item: $handoffHost) { host in
            TaskHandoffView(hostID: host.id)
                .environmentObject(hosts.appState)
                .environmentObject(db)
                .frame(width: 520, height: 520)
        }
    }

    @ViewBuilder
    private var nodeList: some View {
        let pool = db.fleetHosts
        let ids = Set(pool.map(\.id))
        let others = hosts.hosts.filter { !ids.contains($0.id) }
        SidebarSectionHeader(title: "节点与本机", count: pool.count + 1) {
            Menu {
                Button("添加服务器…", action: onAddHost)
                Button("从 ~/.ssh/config 导入…", action: onImport)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.textSecondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 20, height: 20)
            .fixedSize()
            .help("添加服务器")
        }

        // 本机排第一:单击开本机终端;也能建工作区跑 AI 任务(`SSHHost.local`)。
        SidebarRow(isSelected: currentItem == .local, action: { select(.local) }) {
            IconTile(symbol: "laptopcomputer", color: Color(white: 0.38))
            VStack(alignment: .leading, spacing: 1) {
                Text("本机")
                    .font(.system(size: 13, weight: .medium))
                Text("这台 Mac")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.textTertiary)
            }
            Spacer(minLength: 4)
            CountBadge(count: count(of: { $0.kind == .local }))
            DisclosureChevron(isExpanded: expandedHosts.contains(SSHHost.localID)) {
                toggleExpanded(SSHHost.localID)
            }
        }
        .help("单击打开本机终端;右键查看更多")
        .contextMenu {
            Button("在新标签页打开") { workspace.openLocalTab() }
            Button("在右侧分屏打开") { workspace.splitFocused(.horizontal, kind: .local) }
            Divider()
            Button("在本机新建 AI 任务…", action: onNewTask)
        }
        if expandedHosts.contains(SSHHost.localID) {
            HostRunList(appState: hosts.appState, host: .local, workspace: workspace)
        }

        if hosts.hosts.isEmpty {
            EmptySectionCard(
                symbol: "server.rack",
                message: "还没有服务器",
                primary: ("添加服务器", onAddHost),
                secondary: ("从 ~/.ssh/config 导入", onImport)
            )
        }
        hostRows(pool)
        if !others.isEmpty {
            DisclosureGroup("其他连接 · \(others.count)", isExpanded: $otherConnections) {
                hostRows(others)
            }.padding(.horizontal, 6).padding(.top, 10)
        }
    }

    @ViewBuilder
    private func hostRows(_ items: [SSHHost]) -> some View {
        ForEach(items) { host in
            HostRow(
                host: host,
                panes: panes(of: host.id),
                isSelected: currentItem == .host(host.id),
                isExpanded: expandedHosts.contains(host.id),
                onToggleExpanded: { toggleExpanded(host.id) },
                action: { select(.host(host.id)) }
            )
            .contextMenu { hostMenu(host) }
            if expandedHosts.contains(host.id) {
                HostRunList(appState: hosts.appState, host: host, workspace: workspace)
            }
        }

    }

    @ViewBuilder
    private var taskList: some View {
        Button { showingCodex = true } label: {
            Label("远端 Codex 作业", systemImage: "terminal")
        }.buttonStyle(.plain).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 5)
        let jobs = db.jobs.filter { RemoteCodex.validID($0.id) }.sorted { $0.startedAt > $1.startedAt }
        if !jobs.isEmpty {
            SidebarSectionHeader(title: "调度任务", count: jobs.count) { EmptyView() }
            ForEach(jobs) { job in
                let ws = db.workspace(id: job.workspaceID)
                SidebarRow(isSelected: selectedJob?.id == job.id, action: { selectedJob = job }) {
                    Image(systemName: "terminal").foregroundStyle(job.succeeded == false ? Color.orange : .mint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(job.dispatchTitle ?? ws?.name ?? "远端 Codex").lineLimit(1)
                        let name = ws.flatMap { db.host(id: $0.hostID)?.name } ?? "原主机已删除"
                        let status = job.succeeded.map { $0 ? "成功" : "失败" } ?? job.state.displayName
                        Text(name + " · " + status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                }
            }
        }
        SidebarSectionHeader(title: "工作区任务", count: db.tasks.count) {
            Button(action: onNewTask) { Image(systemName: "plus") }
                .buttonStyle(HoverIconButtonStyle(size: 20)).help("在指定工作区新建任务")
        }
        ForEach(sortedTasks) { task in
            TaskRow(
                task: task,
                isSelected: currentItem == .task(task.id),
                action: { select(.task(task.id)) }
            )
            .contextMenu {
                Button("打开") { workspace.openTask(task.id) }
                Button("在右侧分屏打开") { workspace.openTask(task.id, splitting: .horizontal) }
                Divider()
                Button("删除…", role: .destructive) { onDeleteTask(task) }
            }
        }
        if !db.tasks.isEmpty {
            SidebarRow(isSelected: currentItem == .coordinator, action: { select(.coordinator) }) {
                IconTile(symbol: "binoculars.fill", color: Color.accentColor.opacity(0.85))
                VStack(alignment: .leading, spacing: 1) {
                    Text(db.coordinator.displayName)
                        .font(.system(size: 13, weight: .medium))
                    Text(attentionCount > 0 ? "\(attentionCount) 个任务需要你" : "问问全局进展")
                        .font(.system(size: 11))
                        .foregroundStyle(attentionCount > 0 ? Color.caution : Palette.textTertiary)
                        .lineLimit(1)
                }
            }
            .help("一个看全部任务的对话:谁在等你、什么卡住了。它不能替你批准,也不运行命令")
            .contextMenu {
                Button("打开") { workspace.openCoordinator() }
                Button("在右侧分屏打开") { workspace.openTask(CoordinatorState.id, splitting: .horizontal) }
            }
        }
        // 本机始终在,所以「运行中」也始终在。
        SidebarRow(isSelected: currentItem == .runBoard, action: { select(.runBoard) }) {
            IconTile(symbol: "waveform.path.ecg", color: Palette.hostColors[0].opacity(0.85))
            Text("运行中")
                .font(.system(size: 13, weight: .medium))
            Spacer(minLength: 4)
        }
        .help("各台服务器上的后台 Job、tmux 会话与外部 agent(最后一次采集的结果)")
        .contextMenu {
            Button("打开") { workspace.openRunBoard() }
            Button("在右侧分屏打开") { workspace.openTask(RunBoard.paneID, splitting: .horizontal) }
        }

        if db.modelConfigs.isEmpty {
            ModelSetupCard()
        } else if db.tasks.isEmpty {
            EmptySectionCard(
                symbol: "sparkles",
                message: "让 AI 在服务器上读代码、改文件、跑命令,每一步写入都要你批准。",
                primary: ("新建任务", onNewTask),
                secondary: nil
            )
        }
    }

    // MARK: - 选中

    /// 单击某行 = 切到它已有的窗格,没有就新开。高亮由 `currentItem` 反推。
    private func select(_ item: SidebarItem) {
        switch item {
        case .local: workspace.focusOrOpenLocal()
        case .host(let id): workspace.focusOrOpenSSH(hostID: id)
        case .task(let id): workspace.openTask(id)
        case .coordinator: workspace.openCoordinator()
        case .runBoard: workspace.openRunBoard()
        }
    }

    private func toggleExpanded(_ hostID: UUID) {
        withAnimation(.easeOut(duration: 0.15)) {
            if expandedHosts.contains(hostID) {
                expandedHosts.remove(hostID)
            } else {
                expandedHosts.insert(hostID)
            }
        }
    }

    private var currentItem: SidebarItem? {
        guard let tab = workspace.selectedTab else { return nil }
        if let taskID = workspace.taskID(ofPane: tab.focusedPaneID) {
            if taskID == CoordinatorState.id { return .coordinator }
            if taskID == RunBoard.paneID { return .runBoard }
            return .task(taskID)
        }
        guard let pane = workspace.panes[tab.focusedPaneID] else { return nil }
        switch pane.kind {
        case .local: return .local
        case .ssh(let hostID, _), .workspace(let hostID, _), .tmux(let hostID, _):
            return hostID == SSHHost.localID ? .local : .host(hostID)
        }
    }

    // MARK: - 数据

    /// 需要处理的(等待批准 / 失败 / 收件箱有信)排在最前,其余按最近活动。与 iPhone 任务页一致。
    private var sortedTasks: [TaskRecord] {
        let urgent = Set(tasksNeedingAttention(in: db).map(\.id))
        return db.tasks.sorted { a, b in
            let aUrgent = urgent.contains(a.id)
            let bUrgent = urgent.contains(b.id)
            if aUrgent != bUrgent { return aUrgent }
            return a.updatedAt > b.updatedAt
        }
    }

    private var attentionCount: Int { tasksNeedingAttention(in: db).count }

    private func panes(of hostID: UUID) -> [TerminalPane] {
        workspace.panes.values.filter { $0.kind.hostID == hostID }
    }

    private func count(of predicate: (TerminalPane) -> Bool) -> Int {
        workspace.panes.values.filter(predicate).count
    }

    // MARK: - 菜单

    @ViewBuilder
    private func hostMenu(_ host: SSHHost) -> some View {
        Button("在新标签页打开") { workspace.openSSHTab(hostID: host.id) }
        Button("在右侧分屏打开") {
            workspace.splitFocused(.horizontal, kind: .ssh(hostID: host.id, slot: 0))
        }
        Button("在下方分屏打开") {
            workspace.splitFocused(.vertical, kind: .ssh(hostID: host.id, slot: 0))
        }
        Divider()
        Button("浏览文件…") { onBrowseFiles(host, .home) }
        Button("缓存文件夹…") { onBrowseFiles(host, .cache) }
        Button("跨设备接续…") { handoffHost = host }
        Button("端口转发…") { forwarding = host }
        Button("备忘录") { onShowMemos(host.id) }
        if db.fleetHosts.contains(where: { $0.id == host.id }) {
            Button("移出 VPS 资源池（保留连接）") { db.setFleetHost(host, enabled: false) }
        } else {
            Button("设为此 VPS 的资源池入口") { db.setFleetHost(host, enabled: true) }
        }
        Button("编辑…") { onEditHost(host) }
        Divider()
        Button("删除…", role: .destructive) { onDeleteHost(host) }
    }
}

// MARK: - 部件

/// 一行:圆角选中底 + 悬停底。内容由调用方给,保证主机、任务、本机三种行的边距完全一致。
private struct SidebarRow<Content: View>: View {
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10, content: content)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Palette.selection : (hovering ? Palette.hover : .clear))
            )
            .overlay(alignment: .leading) {
                // 选中行左侧一道强调色,比整行染色克制。
                if isSelected {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: 3, height: 16)
                        .offset(x: -6)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .onHover { hovering = $0 }
    }
}

private struct SidebarSectionHeader<Accessory: View>: View {
    let title: String
    let count: Int
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.textSecondary)
            if count > 0 {
                Text("\(count)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Palette.textTertiary)
            }
            Spacer()
            accessory()
        }
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .padding(.top, 18)
        .padding(.bottom, 4)
    }
}

private struct CountBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text("\(count)")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(Palette.textSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Color.white.opacity(0.07), in: Capsule())
                .help("已打开 \(count) 个窗格")
        }
    }
}

/// 分组为空时的引导卡片:虚线框 + 按钮,而不是一行灰字。
private struct EmptySectionCard: View {
    let symbol: String
    let message: String
    let primary: (String, () -> Void)
    let secondary: (String, () -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.textTertiary)
                    .padding(.top, 1)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                Button(primary.0, action: primary.1)
                    .buttonStyle(SidebarCardButtonStyle(prominent: true))
                if let secondary {
                    Button(secondary.0, action: secondary.1)
                        .buttonStyle(SidebarCardButtonStyle(prominent: false))
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(0.1), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        )
        .padding(.top, 2)
    }
}

/// 没有配置模型时的提示:黄色只用在图标上,文字保持正常颜色,深色底上才读得清。
private struct ModelSetupCard: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.caution)
                    .padding(.top, 1)
                Text("AI 任务需要先配置一个模型(OpenAI 兼容接口,自带 DeepSeek 预设)。")
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            SettingsLink { Text("配置模型…") }
                .buttonStyle(SidebarCardButtonStyle(prominent: true))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.caution.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.caution.opacity(0.18)))
        .padding(.top, 2)
    }
}

private struct SidebarCardButtonStyle: ButtonStyle {
    let prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(prominent ? Color.white : Palette.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(prominent ? Color.accentColor : Color.white.opacity(0.08))
            )
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Rectangle())
    }
}

/// 底部:设置入口。
private struct SidebarFooter: View {
    var body: some View {
        HStack(spacing: 4) {
            SettingsLink {
                Label("设置", systemImage: "gearshape")
                    .font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Palette.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .hoverHighlight()
            .help("模型、Skills 与通用设置 (⌘,)")
            Spacer()
        }
        .padding(.horizontal, 8)
        .frame(height: 36)
    }
}

// MARK: - 行

private struct HostRow: View {
    let host: SSHHost
    let panes: [TerminalPane]
    let isSelected: Bool
    let isExpanded: Bool
    let onToggleExpanded: () -> Void
    let action: () -> Void

    var body: some View {
        SidebarRow(isSelected: isSelected, action: action) {
            IconTile(symbol: "server.rack", color: Palette.hostColor(host.id))
                .overlay(alignment: .bottomTrailing) {
                    if let color = statusColor {
                        Circle()
                            .fill(color)
                            .frame(width: 8, height: 8)
                            .overlay(Circle().strokeBorder(Palette.chrome, lineWidth: 1.5))
                            .offset(x: 2, y: 2)
                            .help(statusHelp)
                    }
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(host.name)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text(address)
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 4)
            CountBadge(count: panes.count > 1 ? panes.count : 0)
            DisclosureChevron(isExpanded: isExpanded, action: onToggleExpanded)
        }
        .help("单击打开或切到它的终端;右键查看更多")
    }

    private var address: String {
        "\(host.username)@\(host.hostname)" + (host.port == 22 ? "" : ":\(host.port)")
    }

    /// 汇总这台主机所有窗格的状态:有一个连着就算绿,全在连就橙,全断了才红。
    private var statusColor: Color? {
        guard !panes.isEmpty else { return nil }
        if panes.contains(where: { $0.status == .running }) { return .green }
        if panes.contains(where: { $0.status == .starting }) { return .orange }
        return .red
    }

    private var statusHelp: String {
        switch statusColor {
        case .some(.green): return "已连接"
        case .some(.orange): return "正在连接"
        default: return "连接已断开"
        }
    }
}

private struct TaskRow: View {
    @EnvironmentObject private var db: AppDatabase
    let task: TaskRecord
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        SidebarRow(isSelected: isSelected, action: action) {
            IconTile(symbol: icon, color: tileColor)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(task.title.isEmpty ? "新对话" : task.title)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(task.updatedAt.formatted(.relative(presentation: .named).locale(.app)))
                        .font(.system(size: 10))
                        .foregroundStyle(Palette.textTertiary)
                        .lineLimit(1)
                }
                HStack(spacing: 4) {
                    if isUrgentOrActive {
                        Text(task.status.displayName)
                            .foregroundStyle(task.status.color)
                        Text("·").foregroundStyle(Palette.textTertiary)
                    }
                    let mail = db.pendingMails(for: task.id).count
                    if mail > 0 {
                        Label("\(mail)", systemImage: "envelope.fill")
                            .foregroundStyle(Color.accentColor)
                            .help("收件箱里有 \(mail) 封信等你处理")
                        Text("·").foregroundStyle(Palette.textTertiary)
                    }
                    Text(location)
                        .foregroundStyle(Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .font(.system(size: 11))
            }
        }
    }

    private var isUrgentOrActive: Bool {
        task.status == .waitingApproval || task.status == .running || task.status == .failed
    }

    /// 平时是中性的紫;需要关注时换成状态色,一眼能从列表里跳出来。
    private var tileColor: Color {
        isUrgentOrActive ? task.status.color : Palette.hostColors[2].opacity(0.85)
    }

    private var location: String {
        guard let workspace = db.workspace(id: task.workspaceID) else { return "工作区已删除" }
        let host = db.host(id: workspace.hostID)?.name ?? "未知服务器"
        return "\(host) · \(workspace.name)"
    }

    private var icon: String {
        switch task.status {
        case .running: return "sparkles"
        case .waitingApproval: return "hand.raised.fill"
        case .failed: return "exclamationmark"
        case .completed: return "checkmark"
        case .paused: return "sparkles"
        }
    }
}
