import SwiftUI
import AppKit

// macOS 端的视觉基础:整窗深色,外壳与终端同一色系(参照 Termius 一类专业终端工具)。
//
// 为什么不再跟随系统浅色:终端内容本身是深色,浅色外壳套深色终端,中间那块像一个洞;
// 系统侧边栏的半透明材质透出桌面颜色,和终端的藏青底色永远对不上。所以:
// - 外壳(侧边栏、顶栏、右侧面板)用 `Palette.chrome`,比终端底色亮一档,层次靠明度而不是边框;
// - 选中 / 悬停用白色的低透明度叠加,不用大面积强调色;
// - 强调色只用在「当前」与「需要你处理」上。
// 窗口标题栏隐藏,标签栏顶到窗口最上沿与红绿灯同一行,不再额外占一条工具栏的高度。

enum MacStyle {
    /// 顶栏的最小高度;实际高度取系统标题栏高度,让红绿灯在顶栏里垂直居中。
    static let minimumBarHeight: CGFloat = 34
    /// 红绿灯占去的宽度(侧边栏收起时,顶栏要给它让位)。
    static let trafficLightWidth: CGFloat = 78
    static let sidebarWidth: CGFloat = 248
    static let toolPanelWidth: CGFloat = 300
    /// 终端内容与窗格边缘的距离。
    static let terminalInset = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 8)
    /// 分屏分割线颜色。
    static let splitDivider = Palette.chrome
}

/// 整窗的配色。终端底色来自共享的 `TerminalTheme`,外壳从它推出来,保证同一色系。
enum Palette {
    /// 终端与内容区底色。
    static let canvas = Color(nsColor: TerminalTheme.background)
    /// 外壳:侧边栏、顶栏、右侧面板。
    static let chrome = Color(nsColor: NSColor(hex8: 0x171B22))
    /// 抬起的表面:卡片、选中的标签、输入框。
    static let raised = Color(nsColor: NSColor(hex8: 0x222833))
    /// 1pt 分隔线。
    static let hairline = Color.white.opacity(0.07)
    static let hover = Color.white.opacity(0.045)
    static let selection = Color.white.opacity(0.085)

    static let textPrimary = Color.white.opacity(0.92)
    static let textSecondary = Color.white.opacity(0.56)
    static let textTertiary = Color.white.opacity(0.34)

    /// 主机图标的底色:按主机 id 稳定取一个,和 Termius 一样一眼认出是哪台机器。
    static let hostColors: [Color] = [
        Color(nsColor: NSColor(hex8: 0x3B82F6)),
        Color(nsColor: NSColor(hex8: 0x10B981)),
        Color(nsColor: NSColor(hex8: 0x8B5CF6)),
        Color(nsColor: NSColor(hex8: 0xF59E0B)),
        Color(nsColor: NSColor(hex8: 0xEC4899)),
        Color(nsColor: NSColor(hex8: 0x06B6D4)),
        Color(nsColor: NSColor(hex8: 0xEF4444)),
        Color(nsColor: NSColor(hex8: 0x84CC16)),
    ]

    static func hostColor(_ id: UUID) -> Color {
        // 不用 hashValue:它每次启动随机加盐,颜色会变。
        let sum = id.uuidString.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }
        return hostColors[sum % hostColors.count]
    }
}

/// 一根 1pt 分隔线。
struct Hairline: View {
    var axis: Axis = .horizontal
    var body: some View {
        Palette.hairline
            .frame(width: axis == .vertical ? 1 : nil, height: axis == .horizontal ? 1 : nil)
    }
}

/// 圆角方块图标:侧边栏的主机、本机、任务都用它,尺寸统一才显得整齐。
struct IconTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 26

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(color.gradient)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                    .strokeBorder(.white.opacity(0.12), lineWidth: 0.5)
            )
    }
}

/// 隐藏标题栏后,空白处要能拖动窗口、双击缩放——和普通标题栏一样。
struct WindowDragArea: ViewModifier {
    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .simultaneousGesture(
                TapGesture(count: 2).onEnded { NSApp.keyWindow?.performZoom(nil) }
            )
            .allowsWindowActivationEvents(true)
    }
}

extension View {
    func windowDragArea() -> some View { modifier(WindowDragArea()) }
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
                .font(.system(size: size >= 24 ? 13 : 11, weight: .medium))
                .foregroundStyle(isEnabled ? (hovering ? Palette.textPrimary : Palette.textSecondary) : Palette.textTertiary)
                .frame(width: size, height: size)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(configuration.isPressed ? 0.14 : (hovering ? 0.07 : 0)))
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
                    .fill(hovering ? Palette.hover : .clear)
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
        case .tmux: return "rectangle.split.3x1"
        }
    }
}
