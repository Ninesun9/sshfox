import SwiftUI
import AppKit

// macOS 端的视觉基础:原生风格,尽量用系统语义色与系统控件,少自己造。
//
// 原则:
// - 窗口外壳(侧边栏、标签栏、面板)用系统材质与语义色,自动跟随浅色 / 深色模式;
//   只有终端区保持深色——终端内容本身就是深色主题,外面再套一圈浅色会像一个洞。
// - 状态用「小圆点 + 文字/提示」表达,不用大面积彩色。
// - 交互控件的悬停反馈统一走 `HoverIconButtonStyle`,和 Xcode / Finder 的工具按钮一致。

enum MacStyle {
    /// 标签栏高度。和 Safari / Terminal.app 的标签栏同一量级。
    static let tabBarHeight: CGFloat = 30
    /// 终端内容与窗格边缘的距离。
    static let terminalInset = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 6)
    /// 分屏分割线颜色:终端区是深色,用系统分隔色会太亮。
    static let splitDivider = Color.black.opacity(0.55)
}

/// 小状态点。颜色从不单独表达状态,调用方要同时给 `.help` 或文字。
struct StatusDot: View {
    let color: Color
    var size: CGFloat = 7

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .overlay(Circle().strokeBorder(.black.opacity(0.12), lineWidth: 0.5))
    }
}

/// 悬停时显出浅底的图标按钮,用于标签关闭、面板里的行内操作等。
struct HoverIconButtonStyle: ButtonStyle {
    var size: CGFloat = 20

    func makeBody(configuration: Configuration) -> some View {
        HoverIconButtonBody(configuration: configuration, size: size)
    }

    private struct HoverIconButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let size: CGFloat
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isEnabled ? (hovering ? .primary : .secondary) : .tertiary)
                .frame(width: size, height: size)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(configuration.isPressed ? 0.16 : (hovering ? 0.08 : 0)))
                )
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

extension ButtonStyle where Self == HoverIconButtonStyle {
    static var hoverIcon: HoverIconButtonStyle { HoverIconButtonStyle() }
}

/// 面板里的搜索框:系统 `NSSearchField` 的外观(放大镜、清除按钮、Esc 清空)。
struct PanelSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = placeholder
        field.delegate = context.coordinator
        field.controlSize = .regular
        field.sendsSearchStringImmediately = true
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        let text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            text.wrappedValue = field.stringValue
        }
    }
}

/// 行的悬停高亮,用在不是 List 选择行、但可点的地方(面板条目)。
struct HoverHighlight: ViewModifier {
    var cornerRadius: CGFloat = 6
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.06 : 0))
            )
            .onHover { hovering = $0 }
    }
}

extension View {
    func hoverHighlight(cornerRadius: CGFloat = 6) -> some View {
        modifier(HoverHighlight(cornerRadius: cornerRadius))
    }
}

extension TerminalPane {
    /// 窗格状态的颜色与说明,标签栏与侧边栏共用。
    var statusColor: Color {
        switch status {
        case .starting: return .orange
        case .running: return .green
        case .ended: return .red
        }
    }

    var statusHelp: String {
        switch status {
        case .starting: return "正在连接"
        case .running: return kind.hostID == nil ? "运行中" : "已连接"
        case .ended(let message): return message
        }
    }

    var symbolName: String {
        switch kind {
        case .local: return "terminal"
        case .ssh: return "server.rack"
        case .workspace: return "folder"
        }
    }
}
