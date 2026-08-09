import SwiftUI

struct TaskListView: View {
    @EnvironmentObject private var db: AppDatabase
    @State private var showingNewTask = false
    @State private var path: [TaskRecord] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if db.tasks.isEmpty {
                    ContentUnavailableView(
                        "还没有任务",
                        systemImage: "sparkles",
                        description: Text("选择一个 SSH 工作区，让手机端 AI 帮你完成任务。")
                    )
                }
                ForEach(sortedTasks) { task in
                    NavigationLink(value: task) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(task.title.isEmpty ? "新对话" : task.title)
                                .font(.headline)
                                .lineLimit(2)
                            HStack(spacing: 8) {
                                StatusBadge(status: task.status)
                                if let ws = db.workspace(id: task.workspaceID) {
                                    Text(ws.name)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(task.updatedAt.formatted(.relative(presentation: .named)))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
                .onDelete { indexSet in
                    for index in indexSet { db.deleteTask(sortedTasks[index]) }
                }
            }
            .navigationTitle("AI 任务")
            .toolbar {
                Button { showingNewTask = true } label: { Image(systemName: "plus") }
                    .disabled(db.workspaces.isEmpty)
            }
            .navigationDestination(for: TaskRecord.self) { task in
                TaskChatView(task: task)
            }
            .sheet(isPresented: $showingNewTask) {
                NewTaskSheet { newTask in
                    path.append(newTask)
                }
            }
        }
    }

    private var sortedTasks: [TaskRecord] {
        db.tasks.sorted { $0.updatedAt > $1.updatedAt }
    }
}

// MARK: - 新建任务

private struct NewTaskSheet: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss

    @State private var selectedWorkspaceID: UUID?
    @State private var goal: String = ""
    /// nil = 跟随本机默认;非 nil = 自定义键列表。
    @State private var skillKeys: [String]?
    @State private var showingSkillPicker = false
    let onCreated: (TaskRecord) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("工作区") {
                    Picker("选择工作区", selection: $selectedWorkspaceID) {
                        Text("请选择").tag(UUID?.none)
                        ForEach(db.workspaces) { ws in
                            let hostName = db.host(id: ws.hostID)?.name ?? "?"
                            Text("\(hostName) · \(ws.name)").tag(UUID?.some(ws.id))
                        }
                    }
                }
                Section {
                    TextField("可以稍后进入对话再输入", text: $goal, axis: .vertical)
                        .lineLimit(3...6)
                } header: {
                    Text("初始问题（可选）")
                }

                Section {
                    Button {
                        showingSkillPicker = true
                    } label: {
                        HStack {
                            Label("Skills", systemImage: "books.vertical")
                            Spacer()
                            Text(skillSummary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(selectedWorkspaceID == nil)
                } footer: {
                    Text("默认使用本机「默认启用」的 Skill。可改为自定义,并扫描工作区 SKILL.md。")
                }

                Section {
                    Label("本机 AI · SSH 工具", systemImage: "sparkles")
                } footer: {
                    Text("AI 在手机端运行，通过 SSH 读取和操作所选工作区；远端无需安装或扫描任何 AI CLI。")
                }
            }
            .keyboardDismissBar()
            .navigationTitle("新任务")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("创建") { create() }
                        .disabled(selectedWorkspaceID == nil)
                }
            }
            .sheet(isPresented: $showingSkillPicker) {
                if let wsID = selectedWorkspaceID,
                   let ws = db.workspace(id: wsID),
                   let host = db.host(id: ws.hostID) {
                    NavigationStack {
                        TaskSkillPickerView(
                            workspace: ws,
                            host: host,
                            initialKeys: skillKeys
                        ) { keys in
                            skillKeys = keys
                        }
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var skillSummary: String {
        if let skillKeys {
            return skillKeys.isEmpty ? "已关闭" : "\(skillKeys.count) 个"
        }
        let n = SkillCatalog.defaultEnabledKeys(localSkills: db.localSkills).count
        return n == 0 ? "默认(无)" : "默认 \(n) 个"
    }

    private func create() {
        guard let wsID = selectedWorkspaceID else { return }
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        var task = TaskRecord(
            workspaceID: wsID,
            title: String(trimmed.prefix(60)),
            status: .paused
        )
        task.enabledSkillKeys = skillKeys
        db.upsertTask(task)
        dismiss()
        onCreated(task)
    }
}
