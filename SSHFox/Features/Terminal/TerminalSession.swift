import Foundation
import os

/// 终端的持久会话:把远端 shell 装进服务器上的 `tmux` 会话里。
///
/// ## 解决的问题
///
/// 在这之前,终端命令的生命周期挂在 SSH 连接上:切到别的 App、锁屏、地铁里断网,
/// 连接一断,正在跑的命令收到 SIGHUP 就死了。跑了二十分钟的构建,切出去看一眼消息回来
/// 就没了——这是手机上用 SSH 最劝退的一件事。
///
/// iOS 不给任意后台执行权限,所以"让手机保持运行"这条路是死的。但换个方向就通了:
/// **让命令根本不依赖手机**。进了 tmux 之后,命令的父进程是服务器上的 tmux,
/// 手机断开、App 被杀、甚至手机关机都不影响它,重连就是重新 attach,输出接着往下走。
///
/// 这和 `JobTools` 用 `nohup` 把长命令转入后台是同一个思路,只是终端这条路径之前没享受到。
///
/// ## 为什么用 `exec`
///
/// `exec tmux ...` 让 tmux **替换**掉登录 shell,而不是作为它的子进程。
/// 这样从 tmux detach 或退出时,连接干净地结束(维持现有的「远端 shell 已结束」语义);
/// 不用 exec 的话,退出 tmux 会掉回一个光秃秃的 shell,用户会以为出了什么问题。
///
/// ## 没装 tmux 怎么办
///
/// 命令本身自带降级:`command -v tmux` 不成立就整段跳过,落到普通 shell,
/// 和改动之前的行为一致。**刻意不做连接前探测**——那要多一趟往返,
/// 而这里一个 `if` 就解决了,还不会因为探测失败就误判成"不支持"。
enum TerminalSession {
    /// 两端共用 PTY 生命周期。先排队引导命令，后台按顺序接收字节，主线程只负责显示。
    static func start(
        service: SSHService,
        inputs: (stream: AsyncStream<TerminalInput>, continuation: AsyncStream<TerminalInput>.Continuation),
        bootstrap: String, endMessage: String,
        onOutput: @escaping @MainActor @Sendable ([UInt8]) -> Void,
        onDisconnect: @escaping @MainActor @Sendable (String) -> Void
    ) -> Task<Void, Never> {
        if !bootstrap.isEmpty { inputs.continuation.yield(.data(Data(bootstrap.utf8))) }
        return Task {
            let message: String
            do {
                try Task.checkCancellation()
                // SSH 回调可能来自独立任务，不能只检查回调自身的取消状态。
                let closed = OSAllocatedUnfairLock(initialState: false)
                defer { closed.withLock { $0 = true } }
                try await withTaskCancellationHandler {
                    try await service.runTerminal(inputs: inputs.stream) { data in
                        let bytes = [UInt8](data)
                        await MainActor.run {
                            if !Task.isCancelled, !closed.withLock({ $0 }) { onOutput(bytes) }
                        }
                    }
                } onCancel: {
                    closed.withLock { $0 = true }
                }
                message = endMessage
            } catch is CancellationError {
                return
            } catch {
                message = error.localizedDescription
            }
            await MainActor.run {
                if !Task.isCancelled { onDisconnect(message) }
            }
        }
    }

    /// 会话名。
    ///
    /// 按工作区分:同一个项目目录每次进来都接回同一个会话,不同项目互不干扰。
    /// 不带工作区时(从服务器详情页直接开终端)落到一个每台机器共用的会话。
    ///
    /// 只取 UUID 前 8 位:tmux 的会话名会出现在 `tmux ls` 和状态栏里,
    /// 塞一个完整 UUID 进去没人读得下去,而 8 位十六进制在单机范围内足够区分。
    /// 十六进制天然不含 `.` 和 `:`——这两个字符 tmux 不允许出现在会话名里。
    static func name(workspaceID: UUID?) -> String {
        guard let workspaceID else { return "sshfox-main" }
        return "sshfox-ws-" + workspaceID.uuidString.replacingOccurrences(of: "-", with: "")
            .prefix(8).lowercased()
    }

    /// 分屏使用稳定的第二个槽位，避免两个客户端同时接进同一个 tmux。
    static func secondaryName(workspaceID: UUID?, original: String?) -> String {
        let second = name(workspaceID: workspaceID) + "-split"
        return original == second ? second + "-2" : second
    }

    /// PTY 打开后作为第一段输入写进去的引导命令。
    ///
    /// - Parameters:
    ///   - sessionName: 见 `name(workspaceID:)`
    ///   - startDirectory: 会话**首次创建**时的工作目录;会话已存在时 tmux 会忽略它,
    ///     这正是我们要的——用户在会话里 `cd` 到别处,重连不该把他弹回去。
    static func bootstrapCommand(sessionName: String, startDirectory: String?) -> String {
        var tmux = "exec tmux -u new-session -A -s \(shellQuoted(sessionName))"
        if let startDirectory, !startDirectory.isEmpty {
            tmux += " -c \(shellQuoted(startDirectory))"
        }
        // `\;` 把后面的部分作为另一条 tmux 命令传进去(shell 会把 `\;` 变成字面分号)。
        // 开鼠标模式是必须的,不是锦上添花:进了 tmux 之后,终端的滚动由 tmux 接管,
        // 不开的话用户在 SwiftTerm 里的滑动滚屏会失灵,体感是"终端坏了"。
        tmux += " \\; set -g mouse on"

        // `-u` 强制 UTF-8。服务器 locale 不是 UTF-8 时(精简过的镜像很常见),
        // 不加这个中文和框线字符会花掉。
        //
        // 末尾的 `clear` 只在**没装 tmux**时才会执行到(exec 成功就不会回来了),
        // 用来擦掉 shell 回显的这行命令,让降级后的终端也是干净的。
        return "if command -v tmux >/dev/null 2>&1; then \(tmux); fi; clear\n"
    }

    /// 便捷入口:直接由工作区算出引导命令。
    static func bootstrapCommand(workspace: Workspace?) -> String {
        bootstrapCommand(
            sessionName: name(workspaceID: workspace?.id),
            startDirectory: workspace?.remotePath
        )
    }
}

/// SSH 终端输出由远端控制。两端采用相同的链接和 OSC 52 策略，本机终端单独处理。
enum RemoteTerminalOutput {
    static func webURL(_ link: String) -> URL? {
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        return url
    }

    static func copy(_ content: Data) {
        guard TerminalPreferences.allowRemoteClipboardWrite,
              let text = String(data: content, encoding: .utf8) else { return }
        DispatchQueue.main.async { PlatformClipboard.copy(text) }
    }
}
