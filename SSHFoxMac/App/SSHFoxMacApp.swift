import SwiftUI
import AppKit

/// SSHFox 的 macOS 多终端管理器:一个窗口里多个标签页与分屏,本机 shell 与 SSH 服务器终端混用。
///
/// 与 iPhone 端共享的只有平台无关的一层(SSH 连接与认证、TOFU、主机模型、JSON 存储、
/// 钥匙串、tmux 引导命令、终端配色),界面全部单独写,见 `project.yml` 的 SSHFoxMac target。
@main
struct SSHFoxMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var hosts = HostStore()

    var body: some Scene {
        WindowGroup {
            MainWindowView(hosts: hosts)
                .environmentObject(hosts)
                .frame(minWidth: 640, minHeight: 360)
        }
        .defaultSize(width: 1100, height: 700)
        .commands { TerminalCommands() }

        Settings {
            SettingsView()
        }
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
            Button("放大字号") { workspace?.fontSize += 1 }
                .keyboardShortcut("=")
            Button("缩小字号") { workspace?.fontSize -= 1 }
                .keyboardShortcut("-")
            Button("默认字号") { workspace?.fontSize = TerminalTheme.defaultFontSize }
                .keyboardShortcut("0")
        }
    }
}

// MARK: - 设置

private struct SettingsView: View {
    @AppStorage(TerminalPreferences.allowRemoteClipboardKey) private var allowRemoteClipboard = false

    var body: some View {
        Form {
            Toggle("允许服务器写入本机剪贴板(OSC 52)", isOn: $allowRemoteClipboard)
            Text("开启后 tmux / vim 里的「复制到系统剪贴板」才能用。代价是信任连接的服务器:它可以在你不知情时替换剪贴板内容。本机终端不受此开关限制。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 460)
    }
}
