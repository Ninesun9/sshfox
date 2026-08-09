import SwiftUI
import UIKit

/// 键盘收起。
///
/// 手机上没有 Esc,也没有"点空白处失焦"这种桌面习惯,收起键盘必须由 App 显式提供。
/// 这件事在本工程里尤其要紧:
/// - 任务页键盘升起后会盖住对话,**权限审批卡片也可能被挡在后面**——
///   而审批卡不点,`AgentRuntime` 就一直挂在 `CheckedContinuation` 上,表现为任务假死。
/// - `.numberPad` / `.decimalPad` 这两种键盘**根本没有回车键**(端口、用量单价),
///   不给收起入口的话,用户只能靠去点另一个输入框来脱身。
enum KeyboardDismisser {
    /// 让当前第一响应者退位。
    ///
    /// 走 UIKit 的响应链而不是 `@FocusState`:表单里有十几个字段,
    /// 为了一个"收起"按钮给每个字段都接一根 FocusState 并不划算。
    /// 需要在代码里精确控制某个输入框焦点的地方(比如发送后要收起的聊天输入框),
    /// 仍然用 `@FocusState`。
    @MainActor
    static func dismiss() {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil
        )
    }
}

private struct KeyboardDismissBar: ViewModifier {
    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button {
                    KeyboardDismisser.dismiss()
                } label: {
                    Label("收起键盘", systemImage: "keyboard.chevron.compact.down")
                        .labelStyle(.titleAndIcon)
                        .font(.callout.weight(.medium))
                }
            }
        }
    }
}

extension View {
    /// 在键盘上方挂一条「收起键盘」栏。
    ///
    /// 加在**承载输入框的那个视图**上(表单、编辑页、聊天页),不要加在 App 根视图:
    /// 终端页有自己的 `TerminalAccessoryBar`(还带 Ctrl/Tab/方向键),
    /// 系统一次只显示一个 inputAccessoryView,两者会互相顶掉。
    func keyboardDismissBar() -> some View {
        modifier(KeyboardDismissBar())
    }
}
