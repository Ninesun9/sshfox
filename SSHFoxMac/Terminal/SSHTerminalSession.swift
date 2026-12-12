import AppKit
import SwiftTerm

/// SSH 服务器终端:与 iPhone 端 `ConsoleView` 的桥接逻辑相同,只是换成 AppKit。
///
/// ## 每个窗格一个 `CitadelSSHService`
///
/// iOS 端按主机复用 service(`SSHSessionManager`),因为那边一台主机同时只有一个终端。
/// Mac 上同一台主机常常开好几个窗格,而 service 内部只有**一条**终端连接:
/// 一个窗格的 shell 结束时会关掉这条连接,同主机的其它窗格跟着断。
/// 所以这里每个窗格各建一个 service(各自一条 SSH 连接),互不牵连。
/// 仍然只通过 `SSHService` 协议使用它,不在这里 import Citadel(硬约束 1)。
@MainActor
final class SSHTerminalSession: NSObject, PaneSession {
    let terminalView: TerminalView
    var onTitle: ((String) -> Void)?
    var onStatus: ((TerminalPane.Status) -> Void)?

    private let hostID: UUID
    private let tmuxSession: String
    /// tmux 会话**首次创建**时的目录;会话已存在时 tmux 忽略它。
    private let startDirectory: String?
    private let hosts: HostStore
    private var service: SSHService?
    private var inputs: AsyncStream<TerminalInput>.Continuation?
    private var runTask: Task<Void, Never>?
    /// 本次连接是否已经收到过第一段输出(收到才算真正连上)。
    private var announcedRunning = false

    /// SSH 连接是否允许通过 OSC 52 写本机剪贴板。默认关闭,理由见 iOS 端 `TerminalPreferences`。
    static let allowRemoteClipboardKey = TerminalPreferences.allowRemoteClipboardKey

    init(hostID: UUID, tmuxSession: String, startDirectory: String? = nil, hosts: HostStore, fontSize: Double) {
        self.hostID = hostID
        self.tmuxSession = tmuxSession
        self.startDirectory = startDirectory
        self.hosts = hosts
        terminalView = TerminalView(frame: .zero)
        super.init()
        terminalView.applySSHFoxTheme(fontSize: fontSize)
        terminalView.terminalDelegate = self
    }

    func start() {
        stop()
        // 每次都取最新的主机记录:用户可能刚改过地址、刚重置过指纹。
        guard let host = hosts.host(id: hostID) else {
            onStatus?(.ended("这台主机已被删除。"))
            return
        }
        guard let secret = hosts.secret(for: hostID), !secret.isEmpty else {
            onStatus?(.ended("还没有保存这台主机的\(host.authMethod.displayName),请先在主机设置里填写。"))
            return
        }

        let hostStore = hosts
        let service = CitadelSSHService(
            host: host,
            secret: secret,
            jumpResolver: hosts.appState.sshSessions.jumpResolver,
            onHostKeyCaptured: { id, keys in
                Task { @MainActor in hostStore.recordHostKeys(hostID: id, keys: keys) }
            },
            onHostKeyCaptureFailed: { [weak self] _, message in
                Task { @MainActor in
                    self?.terminalView.feed(text: "\r\n[SSHFox] 未能记录服务器指纹:\(message)\r\n")
                }
            }
        )
        self.service = service

        let (stream, continuation) = AsyncStream<TerminalInput>.makeStream()
        inputs = continuation
        // 先报当前尺寸再发引导命令:重连时视图尺寸没变,SwiftTerm 不会再回调 sizeChanged,
        // 不主动报一次的话远端会停在默认的 80×24。AsyncStream 会缓冲,不用等 PTY 就绪。
        let terminal = terminalView.getTerminal()
        if terminal.cols > 0, terminal.rows > 0 {
            continuation.yield(.resize(columns: terminal.cols, rows: terminal.rows))
        }
        let bootstrap = TerminalSession.bootstrapCommand(sessionName: tmuxSession, startDirectory: startDirectory)
        continuation.yield(.data(Data(bootstrap.utf8)))

        onStatus?(.starting)
        let label = "\(host.username)@\(host.hostname)"
        announcedRunning = false
        runTask = Task { [weak self] in
            do {
                try await service.runTerminal(inputs: stream) { [weak self] data in
                    let bytes = [UInt8](data)
                    await MainActor.run {
                        guard let self else { return }
                        if !self.announcedRunning {
                            self.announcedRunning = true
                            self.onStatus?(.running)
                            self.hosts.markConnected(hostID: self.hostID)
                        }
                        self.terminalView.feed(byteArray: bytes[...])
                    }
                }
                if !Task.isCancelled {
                    self?.onStatus?(.ended("与 \(label) 的会话已结束。"))
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled {
                    self?.onStatus?(.ended(error.localizedDescription))
                }
            }
        }
    }

    func stop() {
        inputs?.finish()
        inputs = nil
        runTask?.cancel()
        runTask = nil
        if let service {
            self.service = nil
            Task { await service.disconnect() }
        }
    }
}

extension SSHTerminalSession: TerminalViewDelegate {
    nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard newCols > 0, newRows > 0 else { return }
        MainActor.assumeIsolated { _ = inputs?.yield(.resize(columns: newCols, rows: newRows)) }
    }

    nonisolated func setTerminalTitle(source: TerminalView, title: String) {
        MainActor.assumeIsolated { onTitle?(title) }
    }

    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {
        MainActor.assumeIsolated { _ = inputs?.yield(.data(Data(data))) }
    }

    nonisolated func scrolled(source: TerminalView, position: Double) {}

    /// 链接由远端输出决定,只放行 http/https:自定义 scheme 能直接拉起本机其它 App。
    nonisolated func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return }
        DispatchQueue.main.async { NSWorkspace.shared.open(url) }
    }

    /// OSC 52 是远端**单方面**发起的写剪贴板,用户无感知。连到一台被入侵的服务器,
    /// 一句 printf 就能把剪贴板换成恶意命令等你粘贴。默认关闭,与 iPhone 端一致。
    nonisolated func clipboardCopy(source: TerminalView, content: Data) {
        guard TerminalPreferences.allowRemoteClipboardWrite,
              let text = String(data: content, encoding: .utf8)
        else { return }
        DispatchQueue.main.async {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
