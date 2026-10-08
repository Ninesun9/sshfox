import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @EnvironmentObject private var appLock: AppLock
    @EnvironmentObject private var store: PurchaseManager
    @State private var showingPaywall = false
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
                            .foregroundStyle(Color.caution)
                        Button("我知道了") { db.dismissStorageWarning() }
                    } header: {
                        Text("数据读取异常")
                    }
                }

                Section {
                    Button {
                        showingPaywall = true
                    } label: {
                        HStack {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("SSHFox Pro").foregroundStyle(.primary)
                                    Text(proStatusText)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: store.isPro ? "checkmark.seal.fill" : "sparkles")
                                    .foregroundStyle(Color.accentColor)
                            }
                            Spacer()
                            if !store.isPro {
                                Text("升级")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }

                // 服务器与 Skills 各有自己的一级页面,这里不再重复入口。
                // 一个对象只有一个家:重复入口意味着两条独立导航栈,
                // 用户在其中一条里编辑完返回,另一条的状态无从预期。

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
                    Text("代码内容会发送给你选择的模型供应商,请只在信任的项目上使用。")
                }

                Section {
                    Toggle(isOn: $appLock.requireUnlock) {
                        Label("解锁需要 Face ID", systemImage: "faceid")
                    }
                    Toggle(isOn: $allowRemoteClipboard) {
                        Label("允许终端写入剪贴板", systemImage: "doc.on.clipboard")
                    }
                } header: {
                    Text("安全")
                } footer: {
                    Text("离开前台时,App 切换器里的内容始终会被遮挡。\n\n剪贴板开关对应终端的 OSC 52(tmux、vim 的「复制到系统剪贴板」)。它由远程主机单方面发起、不会提示你,所以默认关闭。")
                }

#if DEBUG
                // Debug 版专属。刻意做得刺眼:这个开关开着的时候付费墙全部失效,
                // 上架前必须先关掉再按 docs/RELEASE_TESTING.md 第 15 节验证。
                Section {
                    Toggle(isOn: $store.debugUnlocksPro) {
                        Label("解锁全部 Pro 功能", systemImage: "hammer.fill")
                            .foregroundStyle(Color.caution)
                    }
                } header: {
                    Text("开发者(仅 Debug 版)")
                } footer: {
                    Text("自己编译装到真机上时没有 StoreKit 权益(本地 .storekit 配置只在从 Xcode 启动时生效),开着这个才能正常自测。\n\n**要验证付费墙就先把它关掉。** Release 构建里没有这个开关。")
                }
#endif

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
                    Text("填 0 则只显示 token 数,不估算费用。")
                }

                Section("关于") {
                    LabeledContent("版本", value: "0.1 (骨架)")
                    Text("凭据只存在本机 Keychain。任务记录默认只在本机,可按主机开启同步。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .keyboardDismissBar()
            .navigationTitle("设置")
            .sheet(isPresented: $showingPaywall) { PaywallView() }
            .sheet(isPresented: $showingAddModel) {
                NavigationStack { ModelConfigEditView(config: nil) }
            }
            .sheet(item: $editingConfig) { config in
                NavigationStack { ModelConfigEditView(config: config) }
            }
        }
    }

    private var proStatusText: String {
        if store.ownsLifetime { return "已解锁永久版" }
        if store.isPro { return "订阅生效中" }
        return "无限服务器与工作区、后台 Job、链接导入 Skills"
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
    @State private var testOutcome: ModelConnectivityCheck.Outcome?
    @State private var testing = false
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
                    Text("也支持任何 OpenAI-compatible 服务。")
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

            Section {
                Button {
                    Task { await testConnectivity() }
                } label: {
                    HStack {
                        if testing {
                            ProgressView().controlSize(.small)
                            Text("正在测试…")
                        } else {
                            Label("测试连通性", systemImage: "bolt.horizontal.circle")
                        }
                    }
                }
                .disabled(testing || baseURL.isEmpty || modelID.isEmpty || effectiveAPIKey.isEmpty)

                if let testOutcome {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(
                            testOutcome.headline,
                            systemImage: testOutcome.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        .font(.callout.weight(.medium))
                        .foregroundStyle(testOutcome.ok ? Color.green : Color.caution)

                        if let detail = testOutcome.detail, !detail.isEmpty {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } footer: {
                Text("发一个最小请求验证地址、Key 和模型 ID。**不用先保存**,测的是当前填的内容。")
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

    /// 编辑已有配置时 API Key 允许留空(表示不改),这时要拿已存的那把去测,
    /// 否则「编辑页点测试」永远因为 Key 为空而不可用。
    private var effectiveAPIKey: String {
        if !apiKey.isEmpty { return apiKey }
        guard let existing else { return "" }
        return appState.modelAPIKey(for: existing) ?? ""
    }

    private func testConnectivity() async {
        testing = true
        testOutcome = nil
        defer { testing = false }

        // 用**表单里当前的值**构造一份临时配置,而不是已保存的那份——
        // 否则用户改完地址得先保存才能测,而保存一个错配置正是我们想避免的事。
        var probe = ModelConfiguration(name: name, baseURL: baseURL, modelID: modelID)
        probe.id = existing?.id ?? probe.id
        testOutcome = await ModelConnectivityCheck.run(config: probe, apiKey: effectiveAPIKey)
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
