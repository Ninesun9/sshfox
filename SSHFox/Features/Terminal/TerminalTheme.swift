import SwiftTerm
#if canImport(UIKit)
import UIKit
/// iOS 与 macOS 共用这一份主题(macOS 端见 `SSHFoxMac`):颜色与字体类型按平台取别名,
/// 调色板与字号规则只写一份,两端不会各自长歪。
typealias TerminalPlatformColor = UIColor
typealias TerminalPlatformFont = UIFont
#else
import AppKit
typealias TerminalPlatformColor = NSColor
typealias TerminalPlatformFont = NSFont
#endif

/// 终端的行为开关(与外观分开,便于设置页与 Coordinator 共用同一个键)。
enum TerminalPreferences {
    static let allowRemoteClipboardKey = "sshfox.allowRemoteClipboardWrite"

    /// 是否允许远端主机通过 OSC 52 写本机剪贴板。
    ///
    /// 默认关闭:这个动作由远端单方面发起,用户无感知。开启后 tmux / vim 里
    /// 的「复制到系统剪贴板」才会生效,代价是信任这台服务器不会滥用它。
    static var allowRemoteClipboardWrite: Bool {
        UserDefaults.standard.bool(forKey: allowRemoteClipboardKey)
    }
}

/// 终端外观主题(现代深色)。
///
/// 默认的 xterm 16 色在手机小屏上过于刺眼(纯红纯绿),长时间读 diff / 日志很累。
/// 这里用一套低饱和度、统一亮度的调色板,并配一个偏冷的深蓝灰底色。
enum TerminalTheme {

    // MARK: - 基础色

    /// 终端底色 #10141A
    static let background = TerminalPlatformColor(hex8: 0x10141A)
    /// 默认前景 #D7DCE2(不用纯白,降低对比疲劳)
    static let foreground = TerminalPlatformColor(hex8: 0xD7DCE2)
    /// 光标 #4ADE80
    static let caret = TerminalPlatformColor(hex8: 0x4ADE80)
    /// 选中背景
    static let selection = TerminalPlatformColor(hex8: 0x2C4F6B)
    /// 终端卡片外的页面底色,比终端本身再深一点,让圆角卡片浮起来
    static let pageBackground = TerminalPlatformColor(hex8: 0x0A0D12)

    // MARK: - ANSI 调色板

    /// 16 个 ANSI 颜色,顺序固定:黑红绿黄蓝品青白 + 对应的 8 个高亮色。
    /// `installColors` 要求正好 16 个元素,少一个会被整体忽略。
    static let ansiPalette: [SwiftTerm.Color] = [
        // 常规
        .from(0x2B303B),  // 0 black
        .from(0xE06C75),  // 1 red
        .from(0x98C379),  // 2 green
        .from(0xE5C07B),  // 3 yellow
        .from(0x61AFEF),  // 4 blue
        .from(0xC678DD),  // 5 magenta
        .from(0x56B6C2),  // 6 cyan
        .from(0xC8CDD4),  // 7 white
        // 高亮
        .from(0x4B5263),  // 8  bright black
        .from(0xEF8B92),  // 9  bright red
        .from(0xB5D99C),  // 10 bright green
        .from(0xF0D399),  // 11 bright yellow
        .from(0x89C4F4),  // 12 bright blue
        .from(0xD9A0E8),  // 13 bright magenta
        .from(0x7FD1DA),  // 14 bright cyan
        .from(0xF2F4F7),  // 15 bright white
    ]

    // MARK: - 字号

    static let minFontSize: Double = 9
    static let maxFontSize: Double = 22
    static let defaultFontSize: Double = 13

    static func clampFontSize(_ size: Double) -> Double {
        min(max(size, minFontSize), maxFontSize)
    }

    /// 等宽字体:优先 SF Mono,回退 Menlo,再回退系统等宽。
    /// SF Mono 在部分系统上不能按名字直接取到,所以必须有回退链。
    static func font(size: Double) -> TerminalPlatformFont {
        let points = CGFloat(clampFontSize(size))
        if let sfMono = TerminalPlatformFont(name: "SFMono-Regular", size: points) {
            return sfMono
        }
        if let menlo = TerminalPlatformFont(name: "Menlo-Regular", size: points) {
            return menlo
        }
        return TerminalPlatformFont.monospacedSystemFont(ofSize: points, weight: .regular)
    }

    /// 一次性把主题应用到终端视图。
    static func apply(to terminal: TerminalView, fontSize: Double) {
        terminal.installColors(ansiPalette)
        terminal.nativeBackgroundColor = background
        terminal.nativeForegroundColor = foreground
        terminal.caretColor = caret
        terminal.selectedTextBackgroundColor = selection
        terminal.font = font(size: fontSize)
    }
}

// MARK: - 颜色小工具

extension TerminalPlatformColor {
    /// 用 0xRRGGBB 构造。
    convenience init(hex8 value: UInt32) {
        self.init(
            red: CGFloat((value >> 16) & 0xFF) / 255,
            green: CGFloat((value >> 8) & 0xFF) / 255,
            blue: CGFloat(value & 0xFF) / 255,
            alpha: 1
        )
    }
}

extension SwiftTerm.Color {
    /// SwiftTerm 的颜色分量是 0...65535,这里从 8 位十六进制转换(乘 257 即 0xFF → 0xFFFF)。
    static func from(_ value: UInt32) -> SwiftTerm.Color {
        SwiftTerm.Color(
            red: UInt16((value >> 16) & 0xFF) * 257,
            green: UInt16((value >> 8) & 0xFF) * 257,
            blue: UInt16(value & 0xFF) * 257
        )
    }
}
