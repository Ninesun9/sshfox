#if os(iOS)
import XCTest
import UIKit
import SwiftTerm
@testable import SSHFox

/// 终端「选择模式」的行为测试。
///
/// 背景:终端跑在 tmux 里且必须 `set -g mouse on`(硬约束 5b,去掉滚屏就废),
/// 于是 SwiftTerm 把单击、双击、拖拽全部转成鼠标事件发给 tmux,双击选词和拖拽扩选
/// 都被吃掉,界面上又没有复制入口——用户基本复制不下来。选择模式临时关掉鼠标上报、
/// 停用鼠标拖拽手势,让 SwiftTerm 自己的选择手势重新生效。
///
/// 这几条断言钉住的正是「选择模式到底改了什么」:不能顺手把选择拖拽手势也停掉,
/// 也不能在 tmux 之后才开鼠标时把拖拽手势装回来。
@MainActor
final class TerminalSelectionModeTests: XCTestCase {

    private func makeTerminal() -> SelectableTerminalView {
        SelectableTerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 480), font: nil)
    }

    /// tmux 打开鼠标模式后,终端会收到 `ESC[?1002h`(按钮事件跟踪),
    /// SwiftTerm 随之装上鼠标拖拽手势。
    private func enableTmuxMouse(_ view: SelectableTerminalView) {
        view.feed(text: "\u{1b}[?1002h")
    }

    private func pans(_ view: UIView) -> [UIPanGestureRecognizer] {
        (view.gestureRecognizers ?? []).compactMap { $0 as? UIPanGestureRecognizer }
    }

    /// 进入选择模式时停用拖拽手势是异步的(要先等 SwiftTerm 自己撤掉已有的选择拖拽手势),
    /// 这里把主队列排空一轮再断言。
    private func drainMainQueue() {
        let done = expectation(description: "主队列排空")
        DispatchQueue.main.async { done.fulfill() }
        wait(for: [done], timeout: 2)
    }

    // MARK: - 进入 / 退出

    func test进入选择模式后不再上报鼠标并停用拖拽手势() {
        let view = makeTerminal()
        enableTmuxMouse(view)
        XCTAssertTrue(pans(view).contains { $0.isEnabled }, "前置条件:tmux 开鼠标后应有可用的拖拽手势")

        view.setSelectionMode(true)
        drainMainQueue()

        XCTAssertFalse(view.allowMouseReporting, "选择模式下不能再把触摸当鼠标事件发给 tmux")
        XCTAssertTrue(pans(view).allSatisfy { !$0.isEnabled }, "鼠标拖拽手势必须停用,否则它会抢走拖拽扩选")
    }

    func test选择模式期间Tmux才开鼠标也不会装回拖拽手势() {
        let view = makeTerminal()
        view.setSelectionMode(true)
        drainMainQueue()

        enableTmuxMouse(view)

        XCTAssertTrue(pans(view).allSatisfy { !$0.isEnabled })
    }

    func test选择模式下新选区仍然可以拖拽扩选() {
        let view = makeTerminal()
        enableTmuxMouse(view)
        view.setSelectionMode(true)
        drainMainQueue()

        // 长按菜单里的「选择」/ 双击选词走的就是这条路:选区出现后 SwiftTerm 会装上选择拖拽手势。
        view.selectAll(nil)

        XCTAssertTrue(
            pans(view).contains { $0.isEnabled },
            "选择拖拽手势不能被选择模式一起停掉,否则选中之后拖不动"
        )
    }

    func test退出选择模式恢复鼠标上报与拖拽手势() {
        let view = makeTerminal()
        enableTmuxMouse(view)
        view.setSelectionMode(true)
        drainMainQueue()

        view.setSelectionMode(false)

        XCTAssertTrue(view.allowMouseReporting)
        XCTAssertTrue(pans(view).contains { $0.isEnabled }, "退出后必须能继续滚屏")
    }

    func test退出选择模式清掉选区() {
        let view = makeTerminal()
        view.feed(text: "hello sshfox")
        view.setSelectionMode(true)
        drainMainQueue()
        view.selectAll(nil)
        XCTAssertTrue(view.selectionActive)

        view.setSelectionMode(false)

        // 留着选区而鼠标上报又恢复了,用户会看到一个拖不动的选区——那是比没有选区更糟的状态。
        XCTAssertFalse(view.selectionActive)
    }

    // MARK: - 复制

    func test复制选中内容写进剪贴板() {
        let view = makeTerminal()
        view.feed(text: "hello sshfox")
        view.selectAll(nil)

        XCTAssertTrue(view.copySelectionToPasteboard())
        XCTAssertTrue(
            UIPasteboard.general.string?.contains("hello sshfox") == true,
            "选中的文字必须真的进剪贴板"
        )
    }

    func test没有选区时不动剪贴板() {
        let view = makeTerminal()
        view.feed(text: "hello sshfox")
        UIPasteboard.general.string = "原样"
        view.selectNone()

        XCTAssertFalse(view.copySelectionToPasteboard())
        XCTAssertEqual(UIPasteboard.general.string, "原样", "没有选区时不能覆盖用户剪贴板里的东西")
    }
}
#endif
