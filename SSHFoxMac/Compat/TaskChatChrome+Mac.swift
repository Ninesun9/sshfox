import SwiftUI

// macOS 端的任务页顶部:不进窗口工具栏,而是对话页自己顶上的一条头部栏。
//
// 为什么:Mac 窗口里所有标签页都留在视图层级里(切走的任务不能停,见 `MainWindowView.tabArea`),
// 每个对话页都往窗口工具栏加按钮的话,开三个任务就有三组「Skills / Diff」挤在一起,
// 而且分不清哪组属于哪个任务。放进各自的窗格里,归属一目了然,分屏时也各管各的。
// iPhone 端的同名实现见 `SSHFox/Features/Tasks/TaskChatChrome.swift`。

extension View {
    func taskChatChrome<TitleMenu: View, Trailing: View>(
        @ViewBuilder titleMenu: () -> TitleMenu,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        let title = titleMenu()
        let actions = trailing()
        return safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(Color.accentColor)
                    title
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    Spacer(minLength: 8)
                    actions
                        .buttonStyle(.borderless)
                        .labelStyle(.iconOnly)
                }
                .padding(.horizontal, 14)
                .frame(height: 36)
                Divider()
            }
            .background(.bar)
        }
    }
}
