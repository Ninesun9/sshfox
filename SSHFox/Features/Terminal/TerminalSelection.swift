#if os(iOS)
import UIKit
import SwiftTerm

/// 带「选择模式」的终端视图。
///
/// ## 为什么需要它
///
/// 终端跑在服务器的 tmux 会话里，而 tmux 必须开 `set -g mouse on`（硬约束 5b：进去之后
/// 滚动由 tmux 接管，不开的话在 SwiftTerm 里滑动滚屏会失灵）。代价是 SwiftTerm 会把
/// **单击、双击、拖拽全部转成鼠标事件发给 tmux**——双击选词（`doubleTap`）和拖拽扩选
/// （`panSelectionHandler`）都被吃掉，界面上又没有显式的复制入口，用户基本复制不下来。
///
/// 选择模式临时关掉鼠标上报、停用鼠标拖拽手势，让 SwiftTerm 自己的选择手势重新生效；
/// 退出后原样恢复。**代价是选择模式下不能滚屏**——界面必须写明，不能让用户以为终端坏了。
///
/// ## 为什么停用手势而不是只关 `allowMouseReporting`
///
/// 只关上报的话，鼠标拖拽手势仍然挂在视图上，它会和选择拖拽手势抢同一个拖拽，
/// 选中之后照样拖不动。SwiftTerm 的两个拖拽手势都是 `internal`，app 侧拿不到引用，
/// 只能按类型扫 `gestureRecognizers`；因此进入模式时先清掉已有选区（让 SwiftTerm
/// 自己撤掉选择拖拽手势），再在下一个主队列回合停用剩下的那个——只剩鼠标拖拽。
@MainActor
final class SelectableTerminalView: TerminalView {

    /// 当前是否处于选择模式。
    private(set) var selectionMode = false

    /// 进入选择模式时停用的拖拽手势。不含之后 SwiftTerm 为新选区装上的选择拖拽手势。
    private var suspendedPans: [UIPanGestureRecognizer] = []

    /// 切换选择模式。重复设置同一个值是空操作。
    func setSelectionMode(_ enabled: Bool) {
        guard enabled != selectionMode else { return }
        selectionMode = enabled
        allowMouseReporting = !enabled

        if enabled {
            // 已有选区时先清掉：SwiftTerm 的选择拖拽手势只在有选区时存在，
            // 不清掉它就会和鼠标拖拽手势一起被停用，之后选中就再也拖不动。
            if selectionActive { selectNone() }
            // SwiftTerm 是在下一个主队列回合里撤掉选择拖拽手势的，停用也排到那之后。
            DispatchQueue.main.async { [weak self] in
                self?.suspendPanGestures()
            }
        } else {
            // 留着选区而鼠标上报又恢复了,用户会看到一个拖不动的选区——那比没有选区更糟。
            if selectionActive { selectNone() }
            resumePanGestures()
            // 选择模式期间 `mouseModeChanged` 被跳过（不装鼠标拖拽），
            // 退出时按当前鼠标模式补一次，装回或卸掉鼠标拖拽手势。
            super.mouseModeChanged(source: getTerminal())
        }
    }

    /// 把当前选区写进系统剪贴板。
    ///
    /// 没有选区、或选区是空的时什么都不写并返回 false——不能覆盖用户剪贴板里已有的东西。
    @discardableResult
    func copySelectionToPasteboard() -> Bool {
        guard let text = getSelection(), !text.isEmpty else { return false }
        UIPasteboard.general.string = text
        return true
    }

    /// 选择模式期间 tmux 才打开鼠标模式时，不要把鼠标拖拽手势装回来。
    override func mouseModeChanged(source: Terminal) {
        guard !selectionMode else { return }
        super.mouseModeChanged(source: source)
    }

    private func suspendPanGestures() {
        for gesture in gestureRecognizers ?? [] {
            guard let pan = gesture as? UIPanGestureRecognizer, pan.isEnabled else { continue }
            pan.isEnabled = false
            suspendedPans.append(pan)
        }
    }

    private func resumePanGestures() {
        // 期间被 SwiftTerm 卸掉的手势（`view == nil`）不用恢复，交给下面的 `mouseModeChanged` 重新装。
        for pan in suspendedPans where pan.view != nil {
            pan.isEnabled = true
        }
        suspendedPans.removeAll()
    }
}
#endif
