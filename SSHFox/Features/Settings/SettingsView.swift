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
    /// 默认开,与 `TaskNotifier.isEnabled` 的缺省值一致。
    @AppStorage(TaskNotifier.enabledKey) private var taskNotifications = true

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
                    Toggle(isOn: $taskNotifications) {
                        Label("任务需要我时通知", systemImage: "bell.badge")
                    }
                    .onChange(of: taskNotifications) { _, enabled in
                        if enabled { appState.notifier.requestAuthorizationIfNeeded() }
                    }
                } header: {
                    Text("通知")
                } footer: {
                    Text("AI 任务等你批准、完成、失败或暂停,而你没在看这个任务时提醒你。通知里不包含命令和代码内容。\n\n只在 App 还在运行时有效:切到后台约 30 秒后系统会挂起 App,正在跑的任务会被暂停并通知你一次,之后的事要回到 App 才知道。")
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

                Section {
                    NavigationLink {
                        BackupView()
                    } label: {
                        Label("备份与恢复", systemImage: "externaldrive.badge.icloud")
                    }
                } footer: {
                    Text("把服务器、凭据、模型配置和 Skills 导出成一个用口令加密的文件,换设备时导入即可。")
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
                    Text("凭据只存在本机 Keychain,除非你主动导出加密备份。任务记录默认只在本机,可按主机开启同步。")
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
