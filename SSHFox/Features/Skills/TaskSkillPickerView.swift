import SwiftUI

/// 任务级 Skill 选择:本机库 + 工作区扫描结果,混合启用。
struct TaskSkillPickerView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss

    let workspace: Workspace
    let host: SSHHost
    /// 当前任务上的选择;`nil` 表示「跟随本机默认」。
    let initialKeys: [String]?
    let onSave: ([String]?) -> Void

    @State private var useCustomSelection: Bool
    @State private var selected: Set<String>
    @State private var workspaceSkills: [WorkspaceSkillInfo] = []
    @State private var scanning = false
    @State private var scanError: String?

    init(
        workspace: Workspace,
        host: SSHHost,
        initialKeys: [String]?,
        onSave: @escaping ([String]?) -> Void
    ) {
        self.workspace = workspace
        self.host = host
        self.initialKeys = initialKeys
        self.onSave = onSave
        if let keys = initialKeys {
            _useCustomSelection = State(initialValue: true)
            _selected = State(initialValue: Set(keys))
        } else {
            _useCustomSelection = State(initialValue: false)
            // init 里拿不到 @EnvironmentObject 的 db;真实默认键在 onAppear 播种。
            _selected = State(initialValue: [])
        }
    }

    var body: some View {
        List {
            Section {
                Toggle("自定义本任务 Skills", isOn: $useCustomSelection)
                if !useCustomSelection {
                    Text("将使用本机标记为「默认」的 Skills;工作区 Skill 不会自动启用，需打开本开关后显式勾选。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if useCustomSelection {
                Section("本机") {
                    if db.localSkills.isEmpty {
                        Text("还没有本机 Skill,可在设置中添加。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(db.localSkills.sorted(by: { $0.name < $1.name })) { skill in
                        let key = SkillRef.local(skill.id).stableKey
                        Toggle(isOn: binding(for: key)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(skill.name)
                                if !skill.summary.isEmpty {
                                    Text(skill.summary)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                    }
                }

                Section {
                    if scanning {
                        HStack {
                            ProgressView()
                            Text("正在扫描工作区…")
                                .font(.caption)
                        }
                    } else {
                        Button("扫描工作区 Skills") {
                            Task { await scanWorkspace() }
                        }
                    }
                    if let scanError {
                        Text(scanError)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    ForEach(workspaceSkills) { info in
                        let key = SkillRef.workspace(relativePath: info.relativePath).stableKey
                        Toggle(isOn: binding(for: key)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(info.name)
                                Text(info.relativePath)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                                if !info.summary.isEmpty {
                                    Text(info.summary)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                        }
                    }
                } header: {
                    Text("工作区")
                } footer: {
                    Text("扫描 \(SkillCatalog.discoveryRoots.joined(separator: "、")) 下的 SKILL.md。启用后发送消息时会注入正文(有长度预算)。")
                }
            }
        }
        .navigationTitle("任务 Skills")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") {
                    if useCustomSelection {
                        onSave(Array(selected).sorted())
                    } else {
                        onSave(nil)
                    }
                    dismiss()
                }
            }
        }
        .onAppear {
            if !useCustomSelection {
                selected = Set(SkillCatalog.defaultEnabledKeys(localSkills: db.localSkills))
            } else if selected.isEmpty, let keys = initialKeys {
                selected = Set(keys)
            }
            // 若已有工作区键,自动扫一次方便展示名称。
            if useCustomSelection, selected.contains(where: { $0.hasPrefix("ws:") }) {
                Task { await scanWorkspace() }
            }
        }
        .onChange(of: useCustomSelection) { _, custom in
            if !custom {
                selected = Set(SkillCatalog.defaultEnabledKeys(localSkills: db.localSkills))
            }
        }
    }

    private func binding(for key: String) -> Binding<Bool> {
        Binding(
            get: { selected.contains(key) },
            set: { on in
                if on { selected.insert(key) } else { selected.remove(key) }
            }
        )
    }

    private func scanWorkspace() async {
        scanning = true
        scanError = nil
        defer { scanning = false }
        guard let secret = appState.hostSecret(for: host), !secret.isEmpty else {
            scanError = "缺少主机凭据,无法扫描。"
            return
        }
        let ssh = await appState.sshSessions.service(for: host, secret: secret)
        do {
            workspaceSkills = try await SkillCatalog.discoverWorkspaceSkills(
                ssh: ssh,
                workspaceRoot: workspace.remotePath
            )
            if workspaceSkills.isEmpty {
                scanError = "未发现 SKILL.md。可在仓库中添加 .agents/skills/<名>/SKILL.md。"
            }
        } catch {
            scanError = error.localizedDescription
        }
    }
}
