import AppKit
import SwiftTerm

/// 本机 shell:用 SwiftTerm 的 `LocalProcess` 在 PTY 里起用户的登录 shell。
///
/// 不用 SwiftTerm 现成的 `LocalProcessTerminalView`:它把进程对象藏成 internal,
/// 外面拿不到 pid,关闭窗格时就没法结束 shell。直接用 `LocalProcess` + 普通 `TerminalView`,
/// 本机和 SSH 两种窗格的视图也就是同一个类型。
@MainActor
final class LocalShellSession: NSObject, PaneSession {
    let terminalView: TerminalView
    var onTitle: ((String) -> Void)?
    var onStatus: ((TerminalPane.Status) -> Void)?

    private var process: LocalProcess?
    /// shell 起来后作为第一段输入写进去的命令(本机工作区 / tmux 会话用,同 SSH 窗格的引导命令)。
    private let bootstrap: String?

    init(fontSize: Double, bootstrap: String? = nil) {
        terminalView = TerminalView(frame: .zero)
        self.bootstrap = bootstrap
        super.init()
        terminalView.applySSHFoxTheme(fontSize: fontSize)
        terminalView.terminalDelegate = self
    }

    func start() {
        let process = LocalProcess(delegate: self)
        self.process = process
        let shell = Self.userShell()
        // argv[0] 以 `-` 开头是 Unix 约定的「登录 shell」标记:会读 ~/.zprofile 等,
        // PATH 里才有 Homebrew 之类。Terminal.app 也是这样启动的。
        let execName = "-" + (shell as NSString).lastPathComponent
        process.startProcess(
            executable: shell,
            args: [],
            environment: Self.environment(),
            execName: execName
        )
        if process.running, let bootstrap {
            process.send(data: ArraySlice(Array(bootstrap.utf8)))
        }
        onStatus?(process.running ? .running : .ended("无法启动 \(shell)。"))
    }

    func stop() {
        guard let process, process.running else { return }
        // 交互式 shell 会忽略 SIGTERM(`LocalProcess.terminate()` 发的就是它),
        // 关窗格时要发 SIGHUP——和关掉终端窗口时内核发的一样,shell 会顺带通知它的作业。
        kill(process.shellPid, SIGHUP)
    }

    // MARK: - 环境

    /// 登录 shell 路径:取账户数据库里登记的那个,而不是环境变量 `$SHELL`
    /// (从 Xcode 或 launchd 启动时 `$SHELL` 不一定可靠)。
    nonisolated static func userShell() -> String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/bin/zsh"
    }

    /// 子进程环境:继承 App 的环境(保留 `SSH_AUTH_SOCK` 等,ssh/git 才能用钥匙串里的 agent),
    /// 去掉调试器与 XPC 注入的变量,再覆盖终端相关的几项。
    nonisolated static func environment() -> [String] {
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("DYLD_") || key.hasPrefix("__XCODE")
            || key.hasPrefix("XPC_") || key.hasPrefix("OS_ACTIVITY") || key == "NSUnbufferedIO" {
            env.removeValue(forKey: key)
        }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "SSHFox"
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        return env.map { "\($0.key)=\($0.value)" }
    }

    /// `waitpid` 的状态字转成人话。Swift 导入不了 `WIFEXITED` 这类宏,只能手算。
    nonisolated static func describeExit(status: Int32?) -> String {
        guard let status else { return "shell 已结束。" }
        let signal = status & 0x7f
        if signal == 0 {
            let code = (status >> 8) & 0xff
            return code == 0 ? "shell 已退出。" : "shell 已退出(退出码 \(code))。"
        }
        return "shell 被信号 \(signal) 结束。"
    }
}

extension LocalShellSession: LocalProcessDelegate {
    nonisolated func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        let message = Self.describeExit(status: exitCode)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.onStatus?(.ended(message)) }
        }
    }

    nonisolated func dataReceived(slice: ArraySlice<UInt8>) {
        // LocalProcess 默认在主队列回调。
        MainActor.assumeIsolated { terminalView.feed(byteArray: slice) }
    }

    nonisolated func getWindowSize() -> winsize {
        MainActor.assumeIsolated {
            let terminal = terminalView.getTerminal()
            let frame = terminalView.frame
            return winsize(
                ws_row: UInt16(terminal.rows), ws_col: UInt16(terminal.cols),
                ws_xpixel: UInt16(max(0, min(frame.width, 65535))),
                ws_ypixel: UInt16(max(0, min(frame.height, 65535)))
            )
        }
    }
}

extension LocalShellSession: TerminalViewDelegate {
    nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        MainActor.assumeIsolated {
            guard let process, process.running else { return }
            var size = getWindowSize()
            _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: process.childfd, windowSize: &size)
        }
    }

    nonisolated func setTerminalTitle(source: TerminalView, title: String) {
        MainActor.assumeIsolated { onTitle?(title) }
    }

    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
        MainActor.assumeIsolated { process?.send(data: data) }
    }

    nonisolated func scrolled(source: TerminalView, position: Double) {}

    nonisolated func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link) else { return }
        DispatchQueue.main.async { NSWorkspace.shared.open(url) }
    }

    /// 本机进程写剪贴板:进程本来就跑在用户自己的权限下,能直接调 `pbcopy`,
    /// 拦它没有意义。SSH 窗格不同,见 `SSHTerminalSession`。
    nonisolated func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        DispatchQueue.main.async {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
