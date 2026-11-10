import SwiftUI
import SwiftTerm

/// 把窗格自己持有的终端视图挂进 SwiftUI。不创建、不销毁,见 `TerminalPane`。
struct PaneTerminalHost: NSViewRepresentable {
    let pane: TerminalPane

    func makeNSView(context: Context) -> PaneContainerView {
        pane.container
    }

    func updateNSView(_ nsView: PaneContainerView, context: Context) {}

    static func dismantleNSView(_ nsView: PaneContainerView, coordinator: ()) {
        // 刻意什么都不做:视图归窗格,窗格关闭时才结束会话。
    }
}

/// 一个窗格:终端 + 连接状态 + 分屏时的焦点提示。
///
/// 焦点提示用「把非当前窗格压暗」而不是给当前窗格描边:描边在深色终端上很扎眼,
/// 还会挤占一圈内容;压暗是 iTerm2 / Ghostty 的做法,一眼就知道键盘在哪。
struct PaneView: View {
    @ObservedObject var pane: TerminalPane
    let isFocused: Bool
    let isSplit: Bool
    let onClose: () -> Void

    var body: some View {
        ZStack {
            PaneTerminalHost(pane: pane)

            switch pane.status {
            case .running:
                EmptyView()
            case .starting:
                // 本机 shell 起得很快,不需要提示,只给 SSH 窗格。
                if pane.kind.hostID != nil {
                    ConnectingBadge(title: pane.baseTitle)
                }
            case .ended(let message):
                PaneEndedCard(
                    isLocal: pane.kind.hostID == nil,
                    title: pane.baseTitle,
                    message: message,
                    onRestart: { pane.restart() },
                    onClose: onClose
                )
            }

            if isSplit && !isFocused {
                Color.black.opacity(0.28)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: isFocused)
        // 终端区永远是深色,里面的系统控件(按钮、进度圈)也按深色渲染。
        .environment(\.colorScheme, .dark)
    }
}

/// 连接中:不盖住整个终端,只在中间放一个小胶囊。
private struct ConnectingBadge: View {
    let title: String

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text("正在连接 \(title)…")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.08)))
    }
}

/// 进程退出 / 连接断开。
private struct PaneEndedCard: View {
    let isLocal: Bool
    let title: String
    let message: String
    let onRestart: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: isLocal ? "terminal" : "bolt.horizontal.circle")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(isLocal ? Color.secondary : Color.orange)
            VStack(spacing: 4) {
                Text(isLocal ? "shell 已结束" : "与 \(title) 的连接已断开")
                    .font(.headline)
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
            HStack(spacing: 10) {
                Button("关闭窗格", action: onClose)
                    .keyboardShortcut(.cancelAction)
                Button(isLocal ? "重新启动" : "重新连接", action: onRestart)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            if !isLocal {
                Text("服务器上的 tmux 会话还在,重新连接会接回原来的画面。")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(24)
        .frame(maxWidth: 380)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.white.opacity(0.08))
        )
        .shadow(color: .black.opacity(0.35), radius: 20, y: 8)
        .padding()
    }
}

/// 递归渲染分屏树。分割比例存在树里,拖动分割线改的是 `TerminalWorkspace` 里的值。
struct SplitTreeView: View {
    @ObservedObject var workspace: TerminalWorkspace
    let tab: TerminalTab
    let node: PaneNode

    var body: some View {
        switch node {
        case .leaf(let paneID):
            if let pane = workspace.panes[paneID] {
                PaneView(
                    pane: pane,
                    isFocused: tab.focusedPaneID == paneID,
                    isSplit: tab.layout.leaves.count > 1,
                    onClose: { workspace.closePane(paneID) }
                )
            } else if let taskID = workspace.taskID(ofPane: paneID) {
                TaskPaneView(
                    workspace: workspace,
                    paneID: paneID,
                    taskID: taskID,
                    isFocused: tab.focusedPaneID == paneID,
                    isSplit: tab.layout.leaves.count > 1
                )
            } else {
                Color(nsColor: TerminalTheme.background)
            }

        case .split(let splitID, let axis, let ratio, let first, let second):
            GeometryReader { proxy in
                let total = axis == .horizontal ? proxy.size.width : proxy.size.height
                let divider: CGFloat = 1
                let firstLength = max(0, (total - divider) * ratio)
                let secondLength = max(0, total - divider - firstLength)
                let layout = axis == .horizontal
                    ? AnyLayout(HStackLayout(spacing: 0))
                    : AnyLayout(VStackLayout(spacing: 0))

                layout {
                    SplitTreeView(workspace: workspace, tab: tab, node: first)
                        .frame(
                            width: axis == .horizontal ? firstLength : nil,
                            height: axis == .vertical ? firstLength : nil
                        )
                    SplitDivider(axis: axis, coordinateSpaceName: splitID) { location in
                        guard total > 0 else { return }
                        workspace.setRatio(location / total, splitID: splitID, inTab: tab.id)
                    }
                    SplitTreeView(workspace: workspace, tab: tab, node: second)
                        .frame(
                            width: axis == .horizontal ? secondLength : nil,
                            height: axis == .vertical ? secondLength : nil
                        )
                }
            }
            .coordinateSpace(name: splitID)
        }
    }
}

/// 1pt 的分割线,两侧加透明拖动热区,鼠标悬停时显示调整光标。
private struct SplitDivider: View {
    let axis: SplitAxis
    /// 所在分割的坐标空间名(父视图用 splitID 设置),拖动位置按它换算比例。
    let coordinateSpaceName: UUID
    /// 拖动时回调:鼠标在父容器坐标系里沿分割方向的位置。
    let onDrag: (CGFloat) -> Void

    var body: some View {
        Rectangle()
            .fill(MacStyle.splitDivider)
            .frame(width: axis == .horizontal ? 1 : nil, height: axis == .vertical ? 1 : nil)
            .overlay {
                Color.clear
                    .frame(width: axis == .horizontal ? 7 : nil, height: axis == .vertical ? 7 : nil)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside {
                            (axis == .horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
                        } else {
                            NSCursor.pop()
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .named(coordinateSpaceName))
                            .onChanged { value in
                                onDrag(axis == .horizontal ? value.location.x : value.location.y)
                            }
                    )
            }
            .zIndex(1)
    }
}
