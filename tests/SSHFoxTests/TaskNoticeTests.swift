import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 本机任务通知的文案与投递判定(docs/CONTROL_PLANE.md §5)。
final class TaskNoticeTests: XCTestCase {

    private let taskID = UUID()

    private func notice(_ kind: TaskNoticeKind, title: String = "修登录页的 bug", tool: String? = nil) -> TaskNotice {
        TaskNotice.make(
            taskID: taskID, kind: kind,
            taskTitle: title, hostName: "mini", workspaceName: "api",
            toolName: tool
        )
    }

    func testEveryKindNamesTaskAndLocation() {
        for kind in [TaskNoticeKind.waitingApproval, .completed, .failed, .paused, .suspended] {
            let n = notice(kind, tool: "run_command")
            XCTAssertFalse(n.title.isEmpty)
            XCTAssertTrue(n.body.contains("修登录页的 bug"), "\(kind)")
            XCTAssertTrue(n.body.contains("mini · api"), "\(kind)")
        }
    }

    func testApprovalSaysWhatKindOfActionOnly() {
        XCTAssertTrue(notice(.waitingApproval, tool: "run_command").body.contains("运行命令"))
        XCTAssertTrue(notice(.waitingApproval, tool: "apply_patch").body.contains("修改文件"))
        XCTAssertTrue(notice(.waitingApproval, tool: "something_new").body.contains("执行操作"))
    }

    /// 通知会上锁屏:make 根本不接收命令、输出或错误详情,这里守住接口不被加回去。
    /// (如果有人想往通知里放命令,得先改 make 的签名,这条测试会逼他想清楚。)
    func testNoticeHasNoChannelForCommandText() {
        let n = notice(.failed)
        XCTAssertFalse(n.body.contains("HTTP"))
        XCTAssertTrue(n.body.contains("打开查看原因"))
    }

    func testLongAndEmptyTitles() {
        let long = String(repeating: "长", count: 100)
        let n = notice(.completed, title: long)
        XCTAssertTrue(n.body.hasPrefix(String(repeating: "长", count: TaskNotice.titleLimit) + "…"))
        XCTAssertTrue(notice(.completed, title: "  \n").body.hasPrefix("未命名任务"))
    }

    func testOneNotificationPerTask() {
        XCTAssertEqual(notice(.waitingApproval).identifier, notice(.completed).identifier,
                       "同一任务的新通知替换旧的,不在通知中心堆一串")
        XCTAssertEqual(notice(.completed).identifier, TaskNotice.identifier(for: taskID))
    }

    func testShouldDeliver() {
        // 正看着这个任务:不打扰。
        XCTAssertFalse(TaskNotifier.shouldDeliver(enabled: true, appActive: true, taskVisible: true))
        // 在 App 里但在别的页:要提醒。
        XCTAssertTrue(TaskNotifier.shouldDeliver(enabled: true, appActive: true, taskVisible: false))
        // App 在后台:任务页开着也要提醒。
        XCTAssertTrue(TaskNotifier.shouldDeliver(enabled: true, appActive: false, taskVisible: true))
        // 关了就不发。
        XCTAssertFalse(TaskNotifier.shouldDeliver(enabled: false, appActive: false, taskVisible: false))
    }
}
