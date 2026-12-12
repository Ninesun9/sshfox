import SwiftUI
import AppKit

/// SSHFox 的 macOS 多终端管理器:一个窗口里多个标签页与分屏,本机 shell 与 SSH 服务器终端混用。
///
/// 与 iPhone 端共享的只有平台无关的一层(SSH 连接与认证、TOFU、主机模型、JSON 存储、
/// 钥匙串、tmux 引导命令、终端配色),界面全部单独写,见 `mac/project.yml` 的 SSHFoxMac target。
@main
enum SSHFoxEntryPoint {
    @MainActor
    static func main() {
        if CommandLine.arguments.dropFirst().elementsEqual(["--sshfox-mcp"]) {
            StatusMCP.serve()
        } else {
            SSHFoxMacApp.main()
        }
    }
}

struct SSHFoxMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    /// 与 iPhone 共用的依赖容器:数据库、钥匙串、AI 用的 SSH exec 会话。
    @StateObject private var appState: AppState
    @StateObject private var hosts: HostStore
    @StateObject private var memos = MemoStore()
    @StateObject private var clipboard = ClipboardHistory()
    @StateObject private var snippets = SnippetStore()

    init() {
        let appState = AppState()
        _appState = StateObject(wrappedValue: appState)
        _hosts = StateObject(wrappedValue: HostStore(appState: appState))
    }

    var body: some Scene {
        WindowGroup {
            MainWindowView(hosts: hosts)
                .sharedEnvironment(self)
                // 整窗深色,与终端同一色系;菜单、弹窗、表单控件也跟着走深色。
                .preferredColorScheme(.dark)
                .containerBackground(Palette.chrome, for: .window)
                .frame(minWidth: 720, minHeight: 420)
                .onAppear { clipboard.start() }
        }
        .defaultSize(width: 1200, height: 760)
        // 隐藏标题栏:标签栏与红绿灯同一行(见 `MainWindowView`)。
        .windowStyle(.hiddenTitleBar)
        .commands { TerminalCommands() }

        Settings {
            MacSettingsView()
                .sharedEnvironment(self)
                .preferredColorScheme(.dark)
        }
    }

    fileprivate func inject<V: View>(_ view: V) -> some View {
        view
            .environmentObject(appState)
            .environmentObject(appState.database)
            .environmentObject(appState.store)
            .environmentObject(hosts)
            .environmentObject(memos)
            .environmentObject(clipboard)
            .environmentObject(snippets)
    }
}

private extension View {
    func sharedEnvironment(_ app: SSHFoxMacApp) -> some View {
        app.inject(self)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // LocalProcess 用 fork 起 shell,子进程继承 App 的当前目录;从 Finder 启动时那是 `/`。
        // 改成家目录,新开的本机终端才和 Terminal.app 一样落在 ~。
        FileManager.default.changeCurrentDirectoryPath(NSHomeDirectory())
        // 用自己的标签栏,关掉系统的窗口标签,避免两套标签同时出现。
        NSWindow.allowsAutomaticWindowTabbing = false
    }
}

// MARK: - 菜单与快捷键

struct TerminalCommands: Commands {
    @FocusedObject private var workspace: TerminalWorkspace?
    @FocusedValue(\.toolPanel) private var toolPanel

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("新建本机终端标签页") { workspace?.openLocalTab() }
                .keyboardShortcut("t")
                .disabled(workspace == nil)
        }

        // ⌘W 关当前窗格(最后一个窗格连标签页一起关);没有任何标签页时才关窗口。
        CommandGroup(replacing: .saveItem) {
            Button("关闭窗格") {
                if workspace?.closeFocusedPane() != true {
                    NSApp.keyWindow?.performClose(nil)
                }
            }
            .keyboardShortcut("w")
        }

        CommandMenu("终端") {
            Button("向右分屏") { workspace?.splitFocused(.horizontal) }
                .keyboardShortcut("d")
            Button("向下分屏") { workspace?.splitFocused(.vertical) }
                .keyboardShortcut("d", modifiers: [.command, .shift])
            Divider()
            Button("重新连接 / 重启") { workspace?.focusedPane?.restart() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("重命名标签页…") {
                if let id = workspace?.selectedTabID { workspace?.renamingTabID = id }
            }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(workspace?.selectedTabID == nil)
            Divider()
            Button("上一个标签页") { workspace?.selectAdjacentTab(-1) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Button("下一个标签页") { workspace?.selectAdjacentTab(1) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
            ForEach(1...9, id: \.self) { number in
                Button("标签页 \(number)") { workspace?.selectTab(number: number) }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))))
            }
            Divider()
            Button("显示 / 隐藏侧边栏") { toolPanel?.isSidebarShown.wrappedValue.toggle() }
                .keyboardShortcut("s", modifiers: [.command, .control])
            Button("显示 / 隐藏右侧面板") { toolPanel?.isShown.wrappedValue.toggle() }
                .keyboardShortcut("0", modifiers: [.command, .option])
            Button("备忘录") { toolPanel?.show(.memos) }
                .keyboardShortcut("m", modifiers: [.command, .option])
            Button("剪贴板历史") { toolPanel?.show(.clipboard) }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            Button("常用片段") { toolPanel?.show(.snippets) }
                .keyboardShortcut("s", modifiers: [.command, .option])
            Divider()
            Button("放大字号") { workspace?.fontSize += 1 }
                .keyboardShortcut("=")
            Button("缩小字号") { workspace?.fontSize -= 1 }
                .keyboardShortcut("-")
            Button("默认字号") { workspace?.fontSize = TerminalTheme.defaultFontSize }
                .keyboardShortcut("0")
        }
    }
}
