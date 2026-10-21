import SwiftUI
import SwiftTerm
import UIKit

/// 持续 PTY SSH 终端。ANSI/VT100 渲染、光标、滚屏、选择、控制键和交互式程序
/// 均由 SwiftTerm 处理;SSH 双向字节流由 CitadelSSHService 提供。
///
/// 外观:深色主题见 `TerminalTheme`,键盘快捷栏见 `TerminalAccessoryBar`。
/// 终端本体放在带内边距的圆角卡片里——文字直接贴屏幕边缘是"控件感"最重的来源。
struct ConsoleView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    let host: SSHHost
    /// 从任务页进来时带上工作区:决定 tmux 会话名和首次创建时的目录。
    /// 从服务器详情页直接开终端时为 nil,落到该机器共用的会话。
    var workspace: Workspace?

    private enum ConnectionState: Equatable {
        case connecting
        case connected
        case failed(String)

        var label: String {
            switch self {
            case .connecting: return "正在连接"
            case .connected: return "已连接"
            case .failed: return "连接断开"
            }
        }

        var color: SwiftUI.Color {
            switch self {
            case .connecting: return .caution
            case .connected: return .green
            case .failed: return .red
            }
        }
    }

    @AppStorage("sshfox.terminalFontSize") private var fontSize: Double = TerminalTheme.defaultFontSize

    @State private var service: SSHService?
    @State private var state: ConnectionState = .connecting
    @State private var terminalTitle = ""
    @State private var connectionGeneration = 0

    var body: some View {
        ZStack {
            SwiftUI.Color(uiColor: TerminalTheme.pageBackground).ignoresSafeArea()

            switch state {
            case .connecting:
                VStack(spacing: 14) {
                    ProgressView().tint(.green)
                    Text("正在连接 \(host.username)@\(host.hostname)")
                        .font(.callout.monospaced())
                        .foregroundStyle(.white.opacity(0.75))
                }

            case .failed(let message):
                ContentUnavailableView {
                    Label("SSH 连接已断开", systemImage: "network.slash")
                } description: {
                    Text(message)
                } actions: {
                    Button("重新连接") { reconnect() }
                        .buttonStyle(.borderedProminent)
                }
                .foregroundStyle(.white)

            case .connected:
                if let service {
                    terminalCard(service: service)
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            connectionBar
        }
        .navigationTitle(terminalTitle.isEmpty ? host.name : terminalTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                displayMenu
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
        .task(id: connectionGeneration) {
            await connect()
        }
    }

    // MARK: - 终端卡片

    private func terminalCard(service: SSHService) -> some View {
        InteractiveTerminalView(
            service: service,
            generation: connectionGeneration,
            bootstrap: TerminalSession.bootstrapCommand(workspace: workspace),
            fontSize: $fontSize,
            title: $terminalTitle,
            onDisconnect: { message in
                state = .failed(message)
            }
        )
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.white.opacity(0.07), lineWidth: 1)
        )
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
        // 不能忽略键盘安全区。TerminalView 本身就是第一响应者，系统输入法与
        // 候选栏出现后必须压缩终端卡片高度，否则最底部的 shell 输入行会落到
        // 键盘下面。尺寸变化会继续通过 TerminalViewDelegate 同步给远端 PTY。
    }

    // MARK: - 顶部状态胶囊

    private var connectionBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(state.color)
                .frame(width: 7, height: 7)
                .overlay(
                    Circle()
                        .stroke(state.color.opacity(0.35), lineWidth: 4)
                        .scaleEffect(state == .connected ? 1 : 1.4)
                )
                .animation(.easeInOut(duration: 0.25), value: state)

            Text(state.label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.9))

            Text("\(host.username)@\(host.hostname):\(String(host.port))")
                .font(.caption2.monospaced())
                .foregroundStyle(.white.opacity(0.45))
                .lineLimit(1)
                .truncationMode(.middle)

            if case .failed = state {
                Button {
                    reconnect()
                } label: {
                    Label("重连", systemImage: "arrow.clockwise")
                        .font(.caption2.weight(.semibold))
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.08), lineWidth: 1))
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
    }

    // MARK: - 字号菜单

    private var displayMenu: some View {
        Menu {
            Section("字号 \(Int(fontSize))pt") {
                Button {
                    fontSize = TerminalTheme.clampFontSize(fontSize + 1)
                } label: {
                    Label("增大", systemImage: "textformat.size.larger")
                }
                .disabled(fontSize >= TerminalTheme.maxFontSize)

                Button {
                    fontSize = TerminalTheme.clampFontSize(fontSize - 1)
                } label: {
                    Label("减小", systemImage: "textformat.size.smaller")
                }
                .disabled(fontSize <= TerminalTheme.minFontSize)

                Button {
                    fontSize = TerminalTheme.defaultFontSize
                } label: {
                    Label("恢复默认", systemImage: "arrow.counterclockwise")
                }
            }
            Button {
                reconnect()
            } label: {
                Label("重新连接", systemImage: "arrow.clockwise")
            }
        } label: {
            Image(systemName: "textformat.size")
        }
    }

    // MARK: - 连接

    private func reconnect() {
        state = .connecting
        service = nil
        terminalTitle = ""
        connectionGeneration += 1
    }

    @MainActor
    private func connect() async {
        // 每次(含重连)都取数据库里的最新记录,不用打开页面时的快照,理由见 `SSHSessionManager`。
        let host = appState.database.host(id: self.host.id) ?? self.host
        guard let secret = appState.hostSecret(for: host), !secret.isEmpty else {
            state = .failed("找不到该主机的凭据,请到设置中重新保存。")
            return
        }
        let ssh = await appState.sshSessions.service(for: host, secret: secret)
        service = ssh
        state = .connected
    }
}

// MARK: - SwiftTerm 桥接

private struct InteractiveTerminalView: UIViewRepresentable {
    let service: SSHService
    let generation: Int
    /// PTY 打开后先写进去的引导命令,见 `TerminalSession`。
    let bootstrap: String
    @Binding var fontSize: Double
    @Binding var title: String
    let onDisconnect: @MainActor (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            service: service, bootstrap: bootstrap,
            fontSize: $fontSize, title: $title, onDisconnect: onDisconnect
        )
    }

    func makeUIView(context: Context) -> TerminalCardView {
        let terminal = TerminalView(frame: .zero, font: TerminalTheme.font(size: fontSize))
        terminal.terminalDelegate = context.coordinator
        TerminalTheme.apply(to: terminal, fontSize: fontSize)
        terminal.allowMouseReporting = true
        terminal.isUserInteractionEnabled = true

        // 替换 SwiftTerm 自带的快捷键栏。
        let accessory = TerminalAccessoryBar()
        accessory.onSend = { [weak terminal] bytes in
            terminal?.send(bytes)
        }
        accessory.onDismissKeyboard = { [weak terminal] in
            _ = terminal?.resignFirstResponder()
        }
        terminal.inputAccessoryView = accessory

        let card = TerminalCardView(terminal: terminal)
        context.coordinator.terminalView = terminal
        context.coordinator.start()

        // 双指捏合缩放字号。
        let pinch = UIPinchGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handlePinch(_:))
        )
        card.addGestureRecognizer(pinch)

        DispatchQueue.main.async {
            _ = terminal.becomeFirstResponder()
        }
        return card
    }

    func updateUIView(_ card: TerminalCardView, context: Context) {
        let target = TerminalTheme.clampFontSize(fontSize)
        if abs(Double(card.terminal.font.pointSize) - target) > 0.01 {
            card.terminal.font = TerminalTheme.font(size: target)
        }
    }

    static func dismantleUIView(_ card: TerminalCardView, coordinator: Coordinator) {
        coordinator.stop()
        card.terminal.terminalDelegate = nil
    }

    // MARK: 带内边距的圆角容器

    /// SwiftTerm 的 TerminalView 自己不支持内容内边距,所以外面套一层容器,
    /// 靠约束把终端向内缩,文字才不会顶到卡片边缘。
    final class TerminalCardView: UIView {
        let terminal: TerminalView

        init(terminal: TerminalView) {
            self.terminal = terminal
            super.init(frame: .zero)
            backgroundColor = TerminalTheme.background
            terminal.translatesAutoresizingMaskIntoConstraints = false
            addSubview(terminal)
            NSLayoutConstraint.activate([
                terminal.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                terminal.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
                terminal.topAnchor.constraint(equalTo: topAnchor, constant: 10),
                terminal.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            ])
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
    }

    // MARK: Coordinator

    final class Coordinator: NSObject, TerminalViewDelegate {
        private let service: SSHService
        private let bootstrap: String
        private let fontSize: Binding<Double>
        private let title: Binding<String>
        private let onDisconnect: @MainActor (String) -> Void
        private let inputs = AsyncStream<TerminalInput>.makeStream()
        private var runTask: Task<Void, Never>?
        private var pinchBaseFontSize: Double = TerminalTheme.defaultFontSize
        weak var terminalView: TerminalView?

        init(
            service: SSHService,
            bootstrap: String,
            fontSize: Binding<Double>,
            title: Binding<String>,
            onDisconnect: @escaping @MainActor (String) -> Void
        ) {
            self.service = service
            self.bootstrap = bootstrap
            self.fontSize = fontSize
            self.title = title
            self.onDisconnect = onDisconnect
        }

        func start() {
            guard runTask == nil else { return }
            // 先排队,再起循环。AsyncStream 会缓冲,所以不用等 PTY 就绪——
            // 反过来"等 shell 打好提示符再发"才是错的:那需要去猜提示符长什么样。
            if !bootstrap.isEmpty {
                inputs.continuation.yield(.data(Data(bootstrap.utf8)))
            }
            runTask = Task { [weak self] in
                guard let self else { return }
                do {
                    try await service.runTerminal(inputs: inputs.stream) { [weak self] data in
                        guard let self else { return }
                        let bytes = [UInt8](data)
                        await MainActor.run {
                            self.terminalView?.feed(byteArray: bytes[...])
                        }
                    }
                    if !Task.isCancelled {
                        await onDisconnect("远端 shell 已结束。")
                    }
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled {
                        await onDisconnect(error.localizedDescription)
                    }
                }
            }
        }

        func stop() {
            inputs.continuation.finish()
            runTask?.cancel()
            runTask = nil
        }

        @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            switch gesture.state {
            case .began:
                pinchBaseFontSize = fontSize.wrappedValue
            case .changed:
                let proposed = (pinchBaseFontSize * Double(gesture.scale)).rounded()
                let clamped = TerminalTheme.clampFontSize(proposed)
                if clamped != fontSize.wrappedValue {
                    fontSize.wrappedValue = clamped
                }
            default:
                break
            }
        }

        // MARK: TerminalViewDelegate

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            guard newCols > 0, newRows > 0 else { return }
            inputs.continuation.yield(.resize(columns: newCols, rows: newRows))
        }

        func setTerminalTitle(source: TerminalView, title: String) {
            Task { @MainActor in self.title.wrappedValue = title }
        }

        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            inputs.continuation.yield(.data(Data(data)))
        }

        func scrolled(source: TerminalView, position: Double) {}

        /// 终端里的链接由远端输出决定,只放行 http/https。
        /// 自定义 scheme 可以直接拉起本机其它 App(甚至带上参数),
        /// 不该由一台远程主机的输出来决定。
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            guard let url = URL(string: link),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https"
            else { return }
            Task { @MainActor in UIApplication.shared.open(url) }
        }

        /// OSC 52:远端主机写本机剪贴板。
        ///
        /// 这是**远端单方面发起**的——一段 `printf '\e]52;c;...'` 就能悄悄覆盖
        /// 用户的 iOS 剪贴板,不需要用户做任何操作。威胁模型是「连到了一台被入侵的
        /// 服务器」,对 SSH 客户端来说并不牵强,所以默认关闭,由用户在设置里显式打开。
        func clipboardCopy(source: TerminalView, content: Data) {
            guard TerminalPreferences.allowRemoteClipboardWrite else { return }
            guard let text = String(data: content, encoding: .utf8) else { return }
            Task { @MainActor in UIPasteboard.general.string = text }
        }

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
