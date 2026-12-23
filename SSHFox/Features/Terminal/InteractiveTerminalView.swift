import SwiftUI
import SwiftTerm
import UIKit

// MARK: - SwiftTerm 桥接

/// 弱引用避免搜索入口延长已关闭会话的生命周期。
final class TerminalLookup {
    weak var terminal: TerminalView?
}

struct InteractiveTerminalView: UIViewRepresentable {
    let service: SSHService
    let lookup: TerminalLookup
    let generation: Int
    /// PTY 打开后先写进去的引导命令,见 `TerminalSession`。
    let bootstrap: String
    @Binding var fontSize: Double
    @Binding var title: String
    /// 选择模式开关,见 `SelectableTerminalView`。
    @Binding var selectionMode: Bool
    let onDisconnect: @MainActor @Sendable (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            service: service, bootstrap: bootstrap,
            fontSize: $fontSize, title: $title,
            onDisconnect: { [onDisconnect] message in onDisconnect(message) }
        )
    }

    func makeUIView(context: Context) -> TerminalCardView {
        let terminal = SelectableTerminalView(frame: .zero, font: TerminalTheme.font(size: fontSize))
        lookup.terminal = terminal
        terminal.terminalDelegate = context.coordinator
        TerminalTheme.apply(to: terminal, fontSize: fontSize)
        terminal.allowMouseReporting = true
        terminal.setSelectionMode(selectionMode)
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
        // 选择模式由菜单切换,这里跟着 binding 落到终端上(重复设置同一个值是空操作)。
        card.terminal.setSelectionMode(selectionMode)
    }

    static func dismantleUIView(_ card: TerminalCardView, coordinator: Coordinator) {
        coordinator.stop()
        card.terminal.terminalDelegate = nil
    }

    // MARK: 带内边距的圆角容器

    /// SwiftTerm 的 TerminalView 自己不支持内容内边距,所以外面套一层容器,
    /// 靠约束把终端向内缩,文字才不会顶到卡片边缘。
    final class TerminalCardView: UIView {
        let terminal: SelectableTerminalView

        init(terminal: SelectableTerminalView) {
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
        private let onDisconnect: @MainActor @Sendable (String) -> Void
        private let inputs = AsyncStream<TerminalInput>.makeStream()
        private var runTask: Task<Void, Never>?
        private var pinchBaseFontSize: Double = TerminalTheme.defaultFontSize
        weak var terminalView: TerminalView?

        init(
            service: SSHService,
            bootstrap: String,
            fontSize: Binding<Double>,
            title: Binding<String>,
            onDisconnect: @escaping @MainActor @Sendable (String) -> Void
        ) {
            self.service = service
            self.bootstrap = bootstrap
            self.fontSize = fontSize
            self.title = title
            self.onDisconnect = onDisconnect
        }

        func start() {
            guard runTask == nil else { return }
            runTask = TerminalSession.start(
                service: service, inputs: inputs, bootstrap: bootstrap,
                endMessage: "远端 shell 已结束。",
                onOutput: { [weak self] bytes in self?.terminalView?.feed(byteArray: bytes[...]) },
                onDisconnect: onDisconnect
            )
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
            guard let url = RemoteTerminalOutput.webURL(link) else { return }
            Task { @MainActor in UIApplication.shared.open(url) }
        }

        /// OSC 52:远端主机写本机剪贴板。
        ///
        /// 这是**远端单方面发起**的——一段 `printf '\e]52;c;...'` 就能悄悄覆盖
        /// 用户的 iOS 剪贴板,不需要用户做任何操作。威胁模型是「连到了一台被入侵的
        /// 服务器」,对 SSH 客户端来说并不牵强,所以默认关闭,由用户在设置里显式打开。
        func clipboardCopy(source: TerminalView, content: Data) {
            RemoteTerminalOutput.copy(content)
        }

        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
