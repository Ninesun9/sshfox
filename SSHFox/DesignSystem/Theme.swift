import SwiftUI

extension Color {
    /// 警示/待处理语义色,独立于品牌强调色(现在是桔色),避免两者视觉混淆。
    static var caution: Color { Color("CautionColor") }
}

extension TaskStatus {
    var color: Color {
        switch self {
        case .running: return .blue
        case .waitingApproval: return .caution
        case .completed: return .green
        case .failed: return .red
        case .paused: return .gray
        }
    }
}

extension RiskLevel {
    var color: Color {
        switch self {
        case .low: return .green
        case .medium: return .caution
        case .high: return .red
        }
    }
}

/// 状态徽章:颜色 + 文字,颜色不作为唯一状态表达。
struct StatusBadge: View {
    let status: TaskStatus

    var body: some View {
        Label(status.displayName, systemImage: icon)
            .font(.caption.weight(.medium))
            .foregroundStyle(status.color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(status.color.opacity(0.12), in: Capsule())
    }

    private var icon: String {
        switch status {
        case .running: return "arrow.triangle.2.circlepath"
        case .waitingApproval: return "hand.raised"
        case .completed: return "checkmark.circle"
        case .failed: return "xmark.circle"
        case .paused: return "pause.circle"
        }
    }
}

// MARK: - 跨平台导航修饰符

// 任务、Diff 等页面与 macOS 端(SSHFoxMac)共享源文件。`navigationBarTitleDisplayMode` 与
// `.topBarTrailing` 在 macOS 上被标为 unavailable,不能靠同名兜底函数绕过去,
// 所以收拢成这两个入口:iOS 上行为与原来完全一致。

extension View {
    /// 列表里「整行可点」的按钮。iOS 的 List 本来就把按钮画成整行;macOS 会画成一个个
    /// 宽窄不一的灰色按钮,这里改成铺满整行、无边框,点哪都算。
    @ViewBuilder
    func listRowButton() -> some View {
        #if os(iOS)
        self
        #else
        self
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        #endif
    }

    /// macOS 的 sheet 按内容收缩,列表会塌成一小条,要给个尺寸;iOS 的 sheet 自己铺满,原样返回。
    @ViewBuilder
    func macSheetFrame(width: CGFloat = 460, height: CGFloat = 480) -> some View {
        #if os(iOS)
        self
        #else
        frame(minWidth: width, idealWidth: width, minHeight: height, idealHeight: height)
        #endif
    }

    /// iOS:导航栏标题用 inline 样式。macOS:没有这个概念,原样返回。
    @ViewBuilder
    func inlineNavigationTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }
}

extension ToolbarItemPlacement {
    /// iOS:导航栏右侧。macOS:窗口工具栏的主操作位。
    static var trailingBar: ToolbarItemPlacement {
        #if os(iOS)
        .topBarTrailing
        #else
        .primaryAction
        #endif
    }
}

extension Locale {
    /// 界面文案全是中文,日期格式(尤其相对时间)不能跟系统语言走,
    /// 否则英文系统上会拼出「采集于 14 seconds ago」。
    static let app = Locale(identifier: "zh_CN")
}
