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

/// 一个窗格:终端 + 连接状态遮罩 + 分屏时的焦点描边。
struct PaneView: View {
    @ObservedObject var pane: TerminalPane
    let isFocused: Bool
    let showsFocusRing: Bool
    let onClose: () -> Void

    var body: some View {
        ZStack {
            PaneTerminalHost(pane: pane)

            switch pane.status {
            case .running:
                EmptyView()
            case .starting:
                if pane.kind.hostID != nil {
                    statusCard {
                        ProgressView().controlSize(.small)
                        Text("正在连接 \(pane.baseTitle)…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            case .ended(let message):
                statusCard {
                    Label(message, systemImage: pane.kind.hostID == nil ? "terminal" : "network.slash")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                    HStack {
                        Button(pane.kind.hostID == nil ? "重新启动 shell" : "重新连接") {
                            pane.restart()
                        }
                        .keyboardShortcut(.defaultAction)
                        Button("关闭窗格", action: onClose)
                    }
                }
            }
        }
        .overlay {
            if showsFocusRing && isFocused {
                Rectangle()
                    .strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1.5)
                    .allowsHitTesting(false)
            }
        }
    }

    private func statusCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 12, content: content)
            .padding(20)
            .frame(maxWidth: 360)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
                    showsFocusRing: tab.layout.leaves.count > 1,
                    onClose: { workspace.closePane(paneID) }
                )
            } else if let taskID = workspace.taskID(ofPane: paneID) {
                TaskPaneView(
                    workspace: workspace,
                    paneID: paneID,
                    taskID: taskID,
                    isFocused: tab.focusedPaneID == paneID,
                    showsFocusRing: tab.layout.leaves.count > 1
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
            .fill(Color.black.opacity(0.6))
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
