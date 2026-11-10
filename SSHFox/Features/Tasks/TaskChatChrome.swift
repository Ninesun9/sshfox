import SwiftUI

// iPhone 端的任务页顶部:标题菜单放导航栏中间,操作按钮放右侧。
//
// macOS 端(SSHFoxMac)有自己的同名实现(`SSHFoxMac/Compat/TaskChatChrome+Mac.swift`),
// 把同样的内容放进对话页自己的头部栏。本文件只编进 iOS target(Mac target 按文件列出共享源码,
// 不包含它)。

extension View {
    func taskChatChrome<TitleMenu: View, Trailing: View>(
        @ViewBuilder titleMenu: () -> TitleMenu,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        let title = titleMenu()
        let actions = trailing()
        return toolbar {
            ToolbarItem(placement: .principal) { title }
            ToolbarItem(placement: .trailingBar) { actions }
        }
    }
}
