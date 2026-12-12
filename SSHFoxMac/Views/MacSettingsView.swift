import SwiftUI

/// 设置窗口(⌘,):模型、Skills、通用。
///
/// 模型编辑页与 Skills 列表直接复用 iPhone 端的同一份页面(`ModelConfigEditView`、`SkillListView`);
/// iPhone 的设置页本身没有搬过来——它带 Face ID 与付费墙,Mac 版都没有。
struct MacSettingsView: View {
    var body: some View {
        TabView {
            ModelSettingsTab()
                .tabItem { Label("模型", systemImage: "cpu") }
            NavigationStack { SkillListView() }
                .tabItem { Label("Skills", systemImage: "books.vertical") }
            NavigationStack { BackupView() }
                .tabItem { Label("备份", systemImage: "externaldrive") }
            StatusMCPSettings()
                .tabItem { Label("MCP", systemImage: "network") }
            GeneralSettingsTab()
                .tabItem { Label("通用", systemImage: "gearshape") }
        }
        .frame(width: 680, height: 540)
    }
}

// MARK: - 模型

/// 系统设置里「账户」那种布局:带边框的列表 + 底部 ＋/－,双击编辑。
private struct ModelSettingsTab: View {
    @EnvironmentObject private var db: AppDatabase
    @State private var selection: UUID?
    @State private var editing: ModelConfiguration?
    @State private var showsAdd = false
    @State private var showsCLI = false
    @State private var pendingDeletion: ModelConfiguration?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("可添加 OpenAI 兼容接口，或使用这台 Mac 上已登录的 Codex 和 Claude Code。")
                .font(.callout)
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                List(selection: $selection) {
                    ForEach(db.modelConfigs) { config in
                        ModelRow(config: config)
                            .tag(config.id)
                            .contextMenu {
                                Button("编辑…") { editing = config }
                                Button("删除…", role: .destructive) { pendingDeletion = config }
                            }
                    }
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .contextMenu(forSelectionType: UUID.self) { _ in
                } primaryAction: { ids in
                    // 双击编辑。
                    if let id = ids.first, let config = db.modelConfigs.first(where: { $0.id == id }) {
                        editing = config
                    }
                }
                .overlay {
                    if db.modelConfigs.isEmpty {
                        Text("还没有配置模型,点左下角「＋」添加")
                            .foregroundStyle(.secondary)
                    }
                }

                // 列表下方的 ＋ / － / 编辑,紧贴列表,与系统设置一致。
                HStack(spacing: 0) {
                    Button { showsAdd = true } label: {
                        Image(systemName: "plus").frame(width: 24, height: 20)
                    }
                    .help("添加模型")
                    Divider().frame(height: 16)
                    Button {
                        pendingDeletion = selectedConfig
                    } label: {
                        Image(systemName: "minus").frame(width: 24, height: 20)
                    }
                    .disabled(selectedConfig == nil)
                    .help("删除所选模型")
                    Spacer()
                    Button("添加本机 CLI…") { showsCLI = true }.padding(.trailing, 12)
                    Button("编辑…") { editing = selectedConfig }
                        .disabled(selectedConfig == nil)
                        .padding(.trailing, 6)
                }
                .buttonStyle(.borderless)
                .padding(.vertical, 3)
                .background(Color(nsColor: .controlBackgroundColor))
                .overlay(alignment: .top) { Divider() }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))

            Text("代码内容会发送给你选择的模型供应商,请只在信任的项目上使用。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .sheet(isPresented: $showsAdd) {
            NavigationStack { ModelConfigEditView(config: nil) }
                .frame(width: 520, height: 560)
        }
        .sheet(isPresented: $showsCLI) { LocalCLIEditor() }
        .sheet(item: $editing) { config in
            if config.localCLI != nil {
                LocalCLIEditor(existing: config)
            } else {
                NavigationStack { ModelConfigEditView(config: config) }
                    .frame(width: 520, height: 560)
            }
        }
        .confirmationDialog(
            "删除模型「\(pendingDeletion?.name ?? "")」?",
            isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
            presenting: pendingDeletion
        ) { config in
            Button("删除", role: .destructive) {
                db.deleteModelConfig(config)
                if selection == config.id { selection = nil }
            }
        } message: { _ in
            Text(pendingDeletion?.localCLI != nil ? "保留 CLI 的登录状态和程序路径。" : "会同时删除钥匙串里的 API Key。")
        }
    }

    private var selectedConfig: ModelConfiguration? {
        selection.flatMap { id in db.modelConfigs.first { $0.id == id } }
    }
}

private struct ModelRow: View {
    let config: ModelConfiguration

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "cpu")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(config.name)
                Text(config.localCLI != nil ? "本机命令行 · 使用 CLI 登录" : "\(config.modelID) · \(config.baseURL)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if config.isDefault {
                Text("默认")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
            }
        }
        .padding(.vertical, 3)
    }
}

// MARK: - 通用

private struct GeneralSettingsTab: View {
    @AppStorage(TerminalPreferences.allowRemoteClipboardKey) private var allowRemoteClipboard = false
    @AppStorage("sshfox.priceInPerM") private var priceInPerM: Double = 0
    @AppStorage("sshfox.priceOutPerM") private var priceOutPerM: Double = 0
    /// 默认开,与 `TaskNotifier.isEnabled` 的缺省值一致。
    @AppStorage(TaskNotifier.enabledKey) private var taskNotifications = true
    @EnvironmentObject private var appState: AppState

    var body: some View {
        Form {
            Section("通知") {
                Toggle("AI 任务需要我时通知", isOn: $taskNotifications)
                    .onChange(of: taskNotifications) { _, enabled in
                        if enabled { appState.notifier.requestAuthorizationIfNeeded() }
                    }
                Text("任务等你批准、完成、失败或暂停,而 SSHFox 不在前台(或任务没开着)时提醒你。点通知打开对应任务。通知里不包含命令和代码内容。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("终端") {
                Toggle("允许服务器写入本机剪贴板(OSC 52)", isOn: $allowRemoteClipboard)
                Text("开启后 tmux / vim 里的「复制到系统剪贴板」才能用。代价是信任连接的服务器:它可以在你不知情时替换剪贴板内容。本机终端不受此开关限制。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("用量估算(¥ / 百万 token,填 0 只显示 token 数)") {
                TextField("输入价格", value: $priceInPerM, format: .number)
                TextField("输出价格", value: $priceOutPerM, format: .number)
            }
            Section("剪贴板历史") {
                Text("只记录文本;跳过密码管理器标记为敏感的内容。未置顶的历史只保存在内存里,退出 App 即清空;置顶的条目保存在本机。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
