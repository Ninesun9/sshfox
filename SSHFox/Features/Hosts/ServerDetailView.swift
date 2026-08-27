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

    /// 始终以数据库里的最新记录为准:编辑连接、TOFU 采集指纹之后,
    /// 传进来的这份 `host` 就是旧快照了。
    private var live: SSHHost { db.host(id: host.id) ?? host }

    private var workspaces: [Workspace] {
        db.workspaces.filter { $0.hostID == host.id }
    }

    var body: some View {
        List {
            Section {
                ServerMetricsSection(host: live)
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

            connectionSection
        }
        .navigationTitle(live.name)
        .navigationBarTitleDisplayMode(.inline)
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

// MARK: - 任务行

struct TaskRowView: View {
    @EnvironmentObject private var db: AppDatabase
    let task: TaskRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(task.title.isEmpty ? "新对话" : task.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
            HStack(spacing: 8) {
                StatusBadge(status: task.status)
                Spacer()
                Text(task.updatedAt.formatted(.relative(presentation: .named)))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }
}
