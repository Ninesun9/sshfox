import SwiftUI
import AppKit

// iOS 专属 API 在 macOS 上的兜底实现。
//
// 任务对话、Skills、Diff、模型配置这些页面是和 iPhone 端共享的同一份源文件(见 mac/project.yml)。
// 它们里面零星用到几个只在 iOS 上存在的修饰符和系统颜色,Mac 上没有意义(没有软键盘、
// 没有导航栏标题样式)。在这里给出空实现或等价物,共享文件就不必为 Mac 到处加 #if——
// 那样的话两端的页面迟早会各自长歪。
//
// 只放「iOS 上有、Mac 上没有」的东西。真正需要 Mac 专属行为的,写在 SSHFoxMac 的页面里。

// MARK: - 软键盘

/// Mac 没有软键盘,收起键盘的工具栏没有意义。
enum KeyboardDismisser {
    @MainActor static func dismiss() {
        NSApp.keyWindow?.makeFirstResponder(nil)
    }
}

extension View {
    func keyboardDismissBar() -> some View { self }
}

/// 对应 iOS 的 `UIKeyboardType`,Mac 上忽略。
enum UIKeyboardType {
    case `default`, URL, decimalPad, numberPad, asciiCapable, emailAddress
}

/// 对应 iOS 的 `TextInputAutocapitalization`。Mac 的文本框本来就不自动大写。
struct TextInputAutocapitalization {
    static let never = TextInputAutocapitalization()
    static let words = TextInputAutocapitalization()
    static let sentences = TextInputAutocapitalization()
    static let characters = TextInputAutocapitalization()
}

extension View {
    func keyboardType(_ type: UIKeyboardType) -> some View { self }
    func textInputAutocapitalization(_ style: TextInputAutocapitalization?) -> some View { self }
}

// MARK: - 系统颜色

/// iOS 的分层背景色在 Mac 上的对应物。共享页面里写的是 `Color(.secondarySystemBackground)`。
/// Mac 版整窗深色(见 `MacStyle.swift` 的 `Palette`),这里直接给同一色系的固定值,
/// 任务对话页的气泡、卡片才和终端、侧边栏是一家人;用系统色会是中性灰,与藏青底色打架。
extension NSColor {
    static var systemBackground: NSColor { TerminalTheme.background }
    static var secondarySystemBackground: NSColor { NSColor(hex8: 0x1D222B) }
    static var tertiarySystemBackground: NSColor { NSColor(hex8: 0x252B36) }
    static var separator: NSColor { .separatorColor }
}

// MARK: - 付费墙

/// Mac 版暂不设门槛(`PurchaseManager.isPro` 在 macOS 上恒为 true),这个页面理论上不会出现。
/// 留一个占位而不是把 iOS 的付费墙搬过来:Mac 版还没有内购商品,买了也没有东西可给。
struct PaywallView: View {
    var trigger: ProFeature?
    @Environment(\.dismiss) private var dismiss

    init(trigger: ProFeature? = nil) {
        self.trigger = trigger
    }

    var body: some View {
        VStack(spacing: 12) {
            Text("Mac 版暂未开放内购,所有功能均可使用。")
            Button("好") { dismiss() }.keyboardShortcut(.defaultAction)
        }
        .padding(24)
    }
}

/// iOS 付费墙页里的「PRO」角标。Mac 版不设门槛,不显示。
struct ProTag: View {
    var body: some View { EmptyView() }
}
