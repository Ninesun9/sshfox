import SwiftUI

/// 「加好友」式的新建任务向导:选服务器 → 选工作区(或新建一个) → 直接落地对话。
///
/// 任务页曾经严格「只能看和进,不能建」——新建只有服务器详情页工作区分组上的
/// 「＋新任务」一个入口,理由是工作区必须由按钮所在位置决定。但那也是「从服务器
/// 跳到任务」这条路线让人犯迷糊的根源:入口和落点分别在两个 Tab 里,标签栏却不
/// 会跟着切换,体验上像是走错了地方。这里反过来把"位置决定工作区"换成
/// "在向导里现选",于是任务页也能承担创建的职责——单入口原则没有被打破,
/// 只是入口本身换了地方(详情页工作区分组的「＋新任务」按钮相应撤掉,见
/// `ServerDetailView`)。
struct NewTaskFlowView: View {
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss

    /// 任务建好后回调给外层——外层负责关掉这张 sheet 之后把新任务 push 进它自己的导航栈。
    let onCreated: (UUID) -> Void
    /// 取消。由外层显式关闭 sheet;为 nil 时退回环境里的 `dismiss`。
    ///
    /// Mac 上取消按钮放在 sheet 的工具栏里,那里拿到的 `dismiss` 实测关不掉 sheet(点了没反应),
    /// 所以 Mac 端由持有 sheet 状态的窗口直接传关闭动作进来,不依赖环境推断。
    var onCancel: (() -> Void)? = nil

    fileprivate enum Step: Hashable {
        case workspaces(hostID: UUID)
        case newWorkspace(hostID: UUID)
    }

    @State private var path: [Step] = []

    var body: some View {
        NavigationStack(path: $path) {
            HostPickList(path: $path, onCancel: onCancel ?? { dismiss() })
                .navigationDestination(for: Step.self) { step in
                    switch step {
                    case .workspaces(let hostID):
                        if let host = db.host(id: hostID) {
                            WorkspacePickList(host: host, path: $path, createTask: createTask)
                        }
                    case .newWorkspace(let hostID):
                        if let host = db.host(id: hostID) {
                            RemoteDirectoryPickerView(host: host, onCreated: createTask)
                        }
                    }
                }
        }
    }

    private func createTask(in workspace: Workspace) {
        let task = TaskRecord(workspaceID: workspace.id, title: "", status: .paused)
        db.upsertTask(task)
        dismiss()
        onCreated(task.id)
    }
}

// MARK: - 第一步:选服务器

private struct HostPickList: View {
    @EnvironmentObject private var db: AppDatabase
    @Binding var path: [NewTaskFlowView.Step]
    let onCancel: () -> Void
    @State private var resourcesOpen = false

    var body: some View {
        List {
            if db.agentHosts.isEmpty {
                ContentUnavailableView {
                    Label("还没有服务器", systemImage: "server.rack")
                } description: {
                    Text("先添加一台服务器,才能在上面开任务。")
                }
            } else {
                Button { resourcesOpen = true } label: { Label("按资源选机", systemImage: "cpu") }
                    .sheet(isPresented: $resourcesOpen) {
                        ResourceCenter { id in path.append(.workspaces(hostID: id)) }
                    }
                ForEach(db.agentHosts) { host in
                    Button {
                        path.append(.workspaces(hostID: host.id))
                    } label: {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(Color.accentColor.opacity(0.15))
                                .frame(width: 34, height: 34)
                                .overlay(
                                    Text(String(host.name.prefix(1)))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(host.name)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Text(host.isLocal ? "这台 Mac,不经过 SSH" : "\(host.username)@\(host.hostname)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listRowButton()
                }
            }
        }
        .navigationTitle("新任务")
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消", action: onCancel)
            }
        }
    }
}

// MARK: - 第二步:选工作区

private struct WorkspacePickList: View {
    @EnvironmentObject private var db: AppDatabase
    @EnvironmentObject private var store: PurchaseManager
    @State private var paywall: ProFeature?
    let host: SSHHost
    @Binding var path: [NewTaskFlowView.Step]
    let createTask: (Workspace) -> Void

    private var workspaces: [Workspace] {
        db.workspaces.filter { $0.hostID == host.id }
    }

    var body: some View {
        List {
            if workspaces.isEmpty {
                Section {
                    Text("这台机器还没有工作区,先选一个项目目录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach(workspaces) { workspace in
                        Button {
                            createTask(workspace)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(workspace.name)
                                    .foregroundStyle(.primary)
                                Text(workspace.remotePath)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.head)
                            }
                        }
                        .listRowButton()
                    }
                }
            }

            Section {
                Button {
                    if Entitlements.canAddWorkspace(isPro: store.isPro, currentCount: db.workspaces.count) {
                        path.append(.newWorkspace(hostID: host.id))
                    } else {
                        paywall = .moreWorkspaces
                    }
                } label: {
                    Label("新建工作区", systemImage: "folder.badge.plus")
                }
                .listRowButton()
            }
        }
        .navigationTitle(host.name)
        .inlineNavigationTitle()
        .sheet(item: $paywall) { PaywallView(trigger: $0) }
    }
}
