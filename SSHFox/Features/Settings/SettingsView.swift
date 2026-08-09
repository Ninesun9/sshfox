import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @EnvironmentObject private var appLock: AppLock
    @State private var editingConfig: ModelConfiguration?
    @State private var showingAddModel = false
    @AppStorage("sshfox.priceInPerM") private var priceInPerM: Double = 0
    @AppStorage("sshfox.priceOutPerM") private var priceOutPerM: Double = 0
    @AppStorage(TerminalPreferences.allowRemoteClipboardKey)
    private var allowRemoteClipboard: Bool = false

    var body: some View {
        NavigationStack {
            List {
                if let warning = db.storageWarning {
                    Section {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Button("我知道了") { db.dismissStorageWarning() }
                    } header: {
                        Text("数据读取异常")
                    }
                }

                Section("连接") {
                    NavigationLink {
                        HostListView()
                    } label: {
                        Label("SSH 主机", systemImage: "server.rack")
                            .badge(db.hosts.count)
                    }
                }

                Section {
                    NavigationLink {
                        SkillListView()
                    } label: {
                        Label("Skills", systemImage: "books.vertical")
                            .badge(db.localSkills.count)
                    }
                } header: {
                    Text("能力扩展")
                } footer: {
                    Text("本机 Skill 可默认注入任务;工作区 `.agents/skills` 等需在任务里扫描并显式启用。")
                }

                Section {
                    ForEach(db.modelConfigs) { config in
                        Button {
                            editingConfig = config
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(config.name).foregroundStyle(.primary)
                                    Text(config.modelID)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if config.isDefault {
                                    Text("默认")
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.15), in: Capsule())
                                }
                            }
                        }
                    }
                    .onDelete { indexSet in
                        for index in indexSet { db.deleteModelConfig(db.modelConfigs[index]) }
                    }
                    Button {
                        showingAddModel = true
                    } label: {
                        Label("添加模型", systemImage: "plus")
                    }
                } header: {
                    Text("模型供应商")
                } footer: {
                    Text("你自带 API Key。发送给模型的代码内容会由所选模型供应商处理,请只在信任的项目上使用。")
                }

                Section {
                    Toggle(isOn: Binding(
                        get: { appLock.requireUnlock },
                        set: { appLock.requireUnlock = $0 }
                    )) {
                        Label("解锁需要 Face ID", systemImage: "faceid")
                    }
                    Toggle(isOn: $allowRemoteClipboard) {
                        Label("允许终端写入剪贴板", systemImage: "doc.on.clipboard")
                    }
                } header: {
                    Text("安全")
                } footer: {
                    Text("开启 Face ID 后,启动 App 和回到前台都需要 Face ID(或设备密码)。离开前台时,App 切换器中的内容会自动遮挡。\n\n剪贴板开关对应终端的 OSC 52:tmux、vim 里的「复制到系统剪贴板」需要它。这个动作由远程主机单方面发起、你不会收到提示,所以默认关闭——只在你信任该服务器时打开。")
                }

                Section {
                    LabeledContent("输入价格") {
                        TextField("0", value: $priceInPerM, format: .number)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                    LabeledContent("输出价格") {
                        TextField("0", value: $priceOutPerM, format: .number)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                } header: {
                    Text("用量估算(¥ / 百万 token)")
                } footer: {
                    Text("按你所用模型的定价填写,任务页会显示估算费用;保持为 0 则只显示 token 数。")
                }

                Section("关于") {
                    LabeledContent("版本", value: "0.1 (骨架)")
                    Text("SSHFox 是本地优先的远程 AI 开发工作台。SSH 凭据与 API Key 只保存在本机 Keychain,任务记录只保存在本机。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .keyboardDismissBar()
            .navigationTitle("设置")
            .sheet(isPresented: $showingAddModel) {
                NavigationStack { ModelConfigEditView(config: nil) }
            }
            .sheet(item: $editingConfig) { config in
                NavigationStack { ModelConfigEditView(config: config) }
            }
        }
    }
}

// MARK: - 模型配置编辑

struct ModelConfigEditView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var baseURL: String
    @State private var modelID: String
    @State private var apiKey: String = ""
    @State private var isDefault: Bool
    @State private var testState: String?
    @State private var saveError: String?

    private let existing: ModelConfiguration?

    init(config: ModelConfiguration?) {
        self.existing = config
        _name = State(initialValue: config?.name ?? "")
        _baseURL = State(initialValue: config?.baseURL ?? "")
        _modelID = State(initialValue: config?.modelID ?? "")
        _isDefault = State(initialValue: config?.isDefault ?? false)
    }

    var body: some View {
        Form {
            if existing == nil {
                Section {
                    Button {
                        let preset = ModelConfiguration.deepSeekPreset()
                        name = preset.name
                        baseURL = preset.baseURL
                        modelID = preset.modelID
                        isDefault = true
                    } label: {
                        Label("使用 DeepSeek 预设", systemImage: "wand.and.stars")
                    }
                } footer: {
                    Text("填入 DeepSeek 的 Base URL 与模型名,你只需要补一个 API Key。也支持任何 OpenAI-compatible 服务。")
                }
            }

            Section("配置") {
                TextField("名称", text: $name)
                TextField("Base URL(以 /v1 结尾)", text: $baseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("模型 ID(例如 deepseek-chat)", text: $modelID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField(existing == nil ? "API Key" : "API Key(留空保持不变)", text: $apiKey)
                Toggle("设为默认模型", isOn: $isDefault)
            }

            if let testState {
                Section { Text(testState).font(.caption) }
            }

            if let saveError {
                Section {
                    Label(saveError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .keyboardDismissBar()
        .navigationTitle(existing == nil ? "添加模型" : "编辑模型")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }
                    .disabled(name.isEmpty || baseURL.isEmpty || modelID.isEmpty
                              || (existing == nil && apiKey.isEmpty))
            }
        }
    }

    private func save() {
        saveError = nil
        var config = existing ?? ModelConfiguration(name: "", baseURL: "", modelID: "")
        config.name = name
        config.baseURL = baseURL
        config.modelID = modelID
        config.isDefault = isDefault
        db.upsertModelConfig(config)
        if !apiKey.isEmpty {
            guard appState.setModelAPIKey(apiKey, for: config) else {
                saveError = "API Key 没能写入 Keychain,模型配置已保存但密钥没有。请重试。"
                return
            }
        }
        dismiss()
    }
}
