import SwiftUI
import UIKit

/// 首次使用引导:欢迎与隐私说明 → 三步准备清单(主机 / 模型 / 工作区)。
struct OnboardingView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss

    @State private var page = 0
    @State private var showingAddHost = false
    @State private var showingAddModel = false
    @State private var showingAddWorkspace = false

    var body: some View {
        VStack {
            TabView(selection: $page) {
                welcomePage.tag(0)
                privacyPage.tag(1)
                checklistPage.tag(2)
            }
            .tabViewStyle(.page(indexDisplayMode: .always))
            .indexViewStyle(.page(backgroundDisplayMode: .always))

            HStack {
                Button("跳过") { finish() }
                    .foregroundStyle(.secondary)
                Spacer()
                if page < 2 {
                    Button("下一步") { withAnimation { page += 1 } }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
        // iPad 上整屏铺开会让这几页的文字横跨一米宽,居中限宽后与手机上观感一致。
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .interactiveDismissDisabled()
        .sheet(isPresented: $showingAddHost) {
            NavigationStack { HostEditView(host: nil) }
        }
        .sheet(isPresented: $showingAddModel) {
            NavigationStack { ModelConfigEditView(config: nil) }
        }
        .sheet(isPresented: $showingAddWorkspace) {
            if let host = db.hosts.first {
                NavigationStack { RemoteDirectoryPickerView(host: host) }
            }
        }
    }

    // MARK: - Pages

    private var welcomePage: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "terminal.fill")
                .font(.system(size: 60))
                .foregroundStyle(Color.accentColor)
            Text("欢迎使用 SSHFox")
                .font(.largeTitle.weight(.bold))
            Text("连接你自己的 Mac 或服务器,\n用自然语言让 AI 读代码、改文件、跑测试,\n并在\(Self.deviceName)上审查每一处变更。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer()
            Spacer()
        }
        .padding(.horizontal, 32)
    }

    private var privacyPage: some View {
        VStack(alignment: .leading, spacing: 22) {
            Spacer()
            Text("你的数据只在两个地方")
                .font(.title2.weight(.bold))
            row(icon: Self.deviceIcon, title: "你的 \(Self.deviceName)",
                text: "SSH 凭据与 API Key 只存在本机 Keychain。任务记录默认也只在本机——没有 SSHFox 服务器。")
            row(icon: "server.rack", title: "你自己的主机",
                text: "所有命令只在你添加的 SSH 主机上执行。开启同步后,任务记录也会存到那台机器上。")
            row(icon: "sparkles", title: "你选择的模型",
                text: "发送给 AI 的代码内容会由你自己配置的模型供应商(如 DeepSeek)处理,请只在信任的项目上使用。")
            Spacer()
            Spacer()
        }
        .padding(.horizontal, 32)
    }

    private var checklistPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            Spacer()
            Text("三步开始")
                .font(.title2.weight(.bold))

            checklistRow(
                done: !db.hosts.isEmpty,
                title: "添加 SSH 主机",
                subtitle: "你的 Mac mini、Linux 主机或云服务器"
            ) { showingAddHost = true }

            checklistRow(
                done: !db.modelConfigs.isEmpty,
                title: "配置模型 API",
                subtitle: "DeepSeek 预设,或任意 OpenAI-compatible 服务"
            ) { showingAddModel = true }

            checklistRow(
                done: !db.workspaces.isEmpty,
                title: "选择项目目录",
                subtitle: "在主机上挑一个 Git 项目作为工作区",
                disabled: db.hosts.isEmpty
            ) { showingAddWorkspace = true }

            Button {
                finish()
            } label: {
                Text(allDone ? "开始使用" : "以后再说")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 12)
            Spacer()
        }
        .padding(.horizontal, 32)
    }

    /// 同一套文案在 iPhone 和 iPad 上都要说得准,所以设备名现取。
    private static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
    private static var deviceName: String { isPad ? "iPad" : "iPhone" }
    private static var deviceIcon: String { isPad ? "ipad" : "iphone" }

    private var allDone: Bool {
        !db.hosts.isEmpty && !db.modelConfigs.isEmpty && !db.workspaces.isEmpty
    }

    /// 收尾要把用户送到第一个真实动作上。
    ///
    /// 原来这里只是 dismiss,用户刚配完主机、模型、工作区,抬头看到的却是一个空列表,
    /// 还得自己找入口。现在如果已经加了服务器,就直接落到它的详情页——
    /// 那里有终端、有工作区、有「新任务」。
    private func finish() {
        UserDefaults.standard.set(true, forKey: "sshfox.onboarded")
        if let host = db.hosts.first {
            // 引导可能在任意 Tab 之上弹出,落点必须显式切回服务器页,
            // 否则 push 发生在一个用户看不见的栈里。
            appState.selectedTab = .servers
            appState.pendingServerID = host.id
        }
        dismiss()
    }

    private func row(icon: String, title: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(Color.accentColor)
                .frame(width: 34)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(text).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func checklistRow(
        done: Bool, title: String, subtitle: String,
        disabled: Bool = false, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: done ? "checkmark.circle.fill" : "circle")
                    .font(.title2)
                    .foregroundStyle(done ? .green : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline).foregroundStyle(.primary)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !done {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(14)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        }
        .disabled(done || disabled)
        .opacity(disabled ? 0.5 : 1)
    }
}
