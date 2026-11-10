import SwiftUI

// 从 SettingsView.swift 拆出:macOS 端(SSHFoxMac)也用这一份模型配置编辑页,
// 而设置页本身带 Face ID 与付费墙,是 iOS 专属的。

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
