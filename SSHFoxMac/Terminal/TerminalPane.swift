import AppKit
import SwiftTerm

/// 一个终端窗格:一块终端视图 + 背后的会话(本机进程或 SSH 连接)。
///
/// ## 为什么窗格自己持有 NSView
///
/// SwiftUI 切换标签页、调整分屏时会销毁并重建 `NSViewRepresentable`。如果终端视图跟着
/// 重建,滚动缓冲区就没了,本机进程的 PTY 也会被关掉——用户只是点了一下别的标签页,
/// 回来发现 shell 被杀了。所以视图归窗格所有,`PaneTerminalHost` 每次只是把同一个视图
/// 重新挂上去,生命周期只跟窗格的「关闭」走。
@MainActor
final class TerminalPane: ObservableObject, Identifiable {

    enum Kind: Equatable {
        case local
        /// `slot` 决定 tmux 会话名,见 `TmuxNaming`。
        case ssh(hostID: UUID, slot: Int)
        /// 某个工作区(项目目录)的终端:从 AI 任务页「打开终端」进来。
        /// tmux 会话名按工作区算(`TerminalSession.name(workspaceID:)`),首次创建时落在项目目录,
        /// 与 iPhone 端同一套规则——同一个项目每次进来都接回同一个会话。
        case workspace(hostID: UUID, workspaceID: UUID)
        /// 接上一个已有的 tmux 会话:「运行中」看板里点「在终端里接上」。
        /// 会话名来自远端采集,不是我们起的,所以不参与槽位分配。
        case tmux(hostID: UUID, session: String)

        var hostID: UUID? {
            switch self {
            case .local: return nil
            case .ssh(let id, _), .workspace(let id, _), .tmux(let id, _): return id
            }
        }
    }

    enum Status: Equatable {
        case starting
        case running
        /// 进程退出或连接断开,附带给用户看的说明。
        case ended(String)
    }

    let id = UUID()
    let kind: Kind
    /// 窗格的默认名(本机 / 主机名),终端没有通过 OSC 设置标题时显示它。
    let baseTitle: String
    @Published private(set) var terminalTitle = ""
    @Published private(set) var status: Status = .starting

    let container: PaneContainerView
    private let session: PaneSession

    var displayTitle: String {
        terminalTitle.isEmpty ? baseTitle : terminalTitle
    }

    /// 窗格获得键盘焦点时回调,由 `TerminalWorkspace` 用来记录「当前窗格」。
    var onFocused: ((UUID) -> Void)? {
        didSet {
            let id = self.id
            let callback = onFocused
            container.onFocused = { callback?(id) }
        }
    }

    init(kind: Kind, baseTitle: String, session: PaneSession) {
        self.kind = kind
        self.baseTitle = baseTitle
        self.session = session
        self.container = PaneContainerView(terminal: session.terminalView)

        session.onTitle = { [weak self] title in self?.terminalTitle = title }
        session.onStatus = { [weak self] status in self?.status = status }
    }

    func start() {
        status = .starting
        session.start()
    }

    /// 重新连接 / 重新启动 shell。SSH 窗格会接回同名 tmux 会话。
    func restart() {
        session.stop()
        session.terminalView.feed(text: "\r\n")
        start()
    }

    /// 关闭窗格时调用:结束本机进程 / 断开 SSH。
    func close() {
        session.stop()
    }

    func applyFontSize(_ size: Double) {
        let target = TerminalTheme.font(size: size)
        if session.terminalView.font.pointSize != target.pointSize {
            session.terminalView.font = target
        }
    }

    /// 把一段文本送进终端,等同于用户粘贴。
    ///
    /// 终端开了括号粘贴模式(zsh、bash 5、vim 都会开)时用 `ESC[200~ … ESC[201~` 包起来:
    /// 这样多行内容不会被 shell 逐行当命令执行,用户还有机会看一眼再回车。
    /// `run` 为真时在末尾补一个回车——只给「常用片段 → 运行」这种用户明确要执行的入口用。
    func paste(_ text: String, run: Bool = false) {
        guard status == .running else { return }
        var payload = text
        if session.terminalView.getTerminal().bracketedPasteMode {
            payload = "\u{1b}[200~" + text + "\u{1b}[201~"
        }
        if run { payload += "\r" }
        session.terminalView.send(data: Array(payload.utf8)[...])
        requestFocus()
    }

    /// 下一次挂到窗口上时把键盘焦点给它(新开窗格、切换标签页后)。
    func requestFocus() {
        container.focusTerminal()
    }
}

/// 窗格背后的会话。本机与 SSH 各一个实现。
@MainActor
protocol PaneSession: AnyObject {
    var terminalView: TerminalView { get }
    var onTitle: ((String) -> Void)? { get set }
    var onStatus: ((TerminalPane.Status) -> Void)? { get set }
    func start()
    func stop()
}

// MARK: - 容器视图

/// 终端外面套一层:留出内边距(文字贴边很难看),并监听键盘焦点。
///
/// SwiftTerm 的 `becomeFirstResponder` 是 `public` 而不是 `open`,模块外不能覆写,
/// 所以焦点改为观察窗口的 `firstResponder`(它支持 KVO)。
final class PaneContainerView: NSView {
    let terminal: TerminalView
    var onFocused: (() -> Void)?

    private var responderObservation: NSKeyValueObservation?
    private var wantsFocus = false

    init(terminal: TerminalView) {
        self.terminal = terminal
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = TerminalTheme.background.cgColor
        terminal.translatesAutoresizingMaskIntoConstraints = false
        addSubview(terminal)
        NSLayoutConstraint.activate([
            terminal.leadingAnchor.constraint(equalTo: leadingAnchor, constant: MacStyle.terminalInset.left),
            terminal.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -MacStyle.terminalInset.right),
            terminal.topAnchor.constraint(equalTo: topAnchor, constant: MacStyle.terminalInset.top),
            terminal.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -MacStyle.terminalInset.bottom),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func focusTerminal() {
        if let window {
            window.makeFirstResponder(terminal)
        } else {
            wantsFocus = true
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        responderObservation = nil
        guard let window else { return }
        responderObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] window, _ in
            guard let self, window.firstResponder === self.terminal else { return }
            DispatchQueue.main.async { self.onFocused?() }
        }
        if wantsFocus {
            wantsFocus = false
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.makeFirstResponder(self.terminal)
            }
        }
    }

    /// 点在内边距上也算点了终端。
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(terminal)
    }
}

// MARK: - 主题

extension TerminalView {
    /// macOS 上的主题应用。调色板与字体规则与 iPhone 端共用 `TerminalTheme`。
    func applySSHFoxTheme(fontSize: Double) {
        TerminalTheme.apply(to: self, fontSize: fontSize)
        allowMouseReporting = true
        // Option 作 Meta:Emacs/readline 的 Alt 组合键要靠它;代价是 Option 打不出特殊字符,
        // 对终端用户这是通常的取舍(Terminal.app 也提供同样的开关)。
        optionAsMetaKey = true
    }
}
