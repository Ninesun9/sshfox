import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

final class ChatLayoutTests: XCTestCase {
    @MainActor
    func testStreamFlushAndDiscard() async {
        var batches: [String] = []
        let buffer = ChatStreamBuffer { batches.append($0) }
        buffer.append("第一")
        buffer.append("段")
        XCTAssertTrue(batches.isEmpty)
        buffer.flushPendingDelta()
        buffer.flushPendingDelta()
        buffer.append("已写入转录")
        buffer.discard()
        XCTAssertEqual(batches, ["第一段"])

        let published = expectation(description: "独立对话按时刷新")
        let other = ChatStreamBuffer { text in
            XCTAssertFalse(Task.isCancelled, "定时刷新不应在已取消的任务中发布")
            XCTAssertEqual(text, "新消息")
            published.fulfill()
        }
        other.append("新")
        other.append("消息")
        await fulfillment(of: [published], timeout: 2)
        XCTAssertEqual(batches, ["第一段"])
    }

    // 固定在本地中午，避免深夜执行时「同一天」样本跨过午夜。
    private let anchor = Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 12))!
    private func msg(_ role: String, _ minutesFromNow: Double = 0, day dayOffset: Int = 0) -> ProviderMessage {
        var date = anchor.addingTimeInterval(minutesFromNow * 60)
        if dayOffset != 0 {
            date = Calendar.current.date(byAdding: .day, value: dayOffset, to: date) ?? date
        }
        return ProviderMessage(role: role, content: "x", createdAt: date)
    }

    private func messageItems(_ items: [ChatLayout.Item]) -> [(role: String, first: Bool, last: Bool)] {
        items.compactMap {
            guard case .message(let m, let first, let last) = $0.kind else { return nil }
            return (m.role, first, last)
        }
    }

    func testSingleMessageIsFirstAndLastInItsGroup() {
        let items = ChatLayout.plan(for: [msg("user")])
        let rows = messageItems(items)
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(rows[0].first)
        XCTAssertTrue(rows[0].last)
    }

    /// assistant 文字 + 期间的 tool 卡片算同一桶,中途不该重新露出头像。
    func testAssistantAndToolShareOneGroup() {
        let items = ChatLayout.plan(for: [
            msg("user", 0),
            msg("assistant", 1),
            msg("tool", 2),
            msg("assistant", 3),
        ])
        let rows = messageItems(items)
        XCTAssertEqual(rows.map(\.role), ["user", "assistant", "tool", "assistant"])
        // user 单独一组
        XCTAssertTrue(rows[0].first); XCTAssertTrue(rows[0].last)
        // assistant/tool/assistant 是同一组
        XCTAssertTrue(rows[1].first); XCTAssertFalse(rows[1].last)
        XCTAssertFalse(rows[2].first); XCTAssertFalse(rows[2].last)
        XCTAssertFalse(rows[3].first); XCTAssertTrue(rows[3].last)
    }

    func testConsecutiveUserMessagesGroupTogether() {
        let items = ChatLayout.plan(for: [msg("user", 0), msg("user", 1), msg("user", 2)])
        let rows = messageItems(items)
        XCTAssertEqual(rows.map(\.first), [true, false, false])
        XCTAssertEqual(rows.map(\.last), [false, false, true])
    }

    func testAlternatingSendersAreAllSingletonGroups() {
        let items = ChatLayout.plan(for: [msg("user", 0), msg("assistant", 1), msg("user", 2)])
        let rows = messageItems(items)
        XCTAssertEqual(rows.map { ($0.first, $0.last) }.map { $0.0 && $0.1 }, [true, true, true])
    }

    // MARK: 日期分隔线

    func testNoTimestampMeansNoDayDivider() {
        let noTime = ProviderMessage(role: "user", content: "x", createdAt: nil)
        let items = ChatLayout.plan(for: [noTime])
        XCTAssertFalse(items.contains { if case .dayDivider = $0.kind { return true } else { return false } })
    }

    /// 第一条带时间的消息也要有一条分隔线("今天"),不能因为是第一条就跳过。
    func testFirstTimestampedMessageGetsADivider() {
        let items = ChatLayout.plan(for: [msg("user", 0)])
        let dividers = items.filter { if case .dayDivider = $0.kind { return true } else { return false } }
        XCTAssertEqual(dividers.count, 1)
    }

    func testSameDayMessagesGetOnlyOneDivider() {
        let items = ChatLayout.plan(for: [msg("user", 0), msg("assistant", 5), msg("user", 10)])
        let dividers = items.filter { if case .dayDivider = $0.kind { return true } else { return false } }
        XCTAssertEqual(dividers.count, 1)
    }

    func testCrossingMidnightInsertsASecondDivider() {
        let items = ChatLayout.plan(for: [msg("user", 0, day: -1), msg("assistant", 0, day: 0)])
        let dividers = items.filter { if case .dayDivider = $0.kind { return true } else { return false } }
        XCTAssertEqual(dividers.count, 2)
    }

    /// 跨过分隔线之后,哪怕和上一条同一发送者,也要强制重新露出头像/尖角。
    func testMessageAfterDayDividerStartsNewGroupEvenIfSameSender() {
        let items = ChatLayout.plan(for: [msg("assistant", 0, day: -1), msg("assistant", 0, day: 0)])
        let rows = messageItems(items)
        XCTAssertEqual(rows.map(\.first), [true, true])
    }

    /// 混着没有时间的老消息:不该崩溃,也不该给它们编造分隔线。
    func testMixedNilAndPresentTimestampsIsStable() {
        let noTime1 = ProviderMessage(role: "user", content: "旧消息 1", createdAt: nil)
        let noTime2 = ProviderMessage(role: "assistant", content: "旧消息 2", createdAt: nil)
        let items = ChatLayout.plan(for: [noTime1, noTime2, msg("user", 0)])
        let rows = messageItems(items)
        XCTAssertEqual(rows.count, 3)
        let dividers = items.filter { if case .dayDivider = $0.kind { return true } else { return false } }
        XCTAssertEqual(dividers.count, 1, "只有那条带时间的消息才触发分隔线")
    }

    func testEmptyTranscriptProducesEmptyPlan() {
        XCTAssertTrue(ChatLayout.plan(for: []).isEmpty)
    }

    // MARK: 列表预览

    func testPreviewPrefersLastNonSystemMessage() {
        let messages = [
            ProviderMessage(role: "system", content: "你是…"),
            ProviderMessage(role: "user", content: "修一下登录跳转"),
            ProviderMessage(role: "assistant", content: "好的,我看一下路由"),
        ]
        XCTAssertEqual(ChatLayout.lastMessagePreview(messages), "好的,我看一下路由")
    }

    func testPreviewCollapsesMultilineContent() {
        let messages = [ProviderMessage(role: "assistant", content: "第一行\n  第二行\t带 tab")]
        XCTAssertEqual(ChatLayout.lastMessagePreview(messages), "第一行 第二行 带 tab")
    }

    /// 纯工具调用、没有文字回复的一轮:不能显示空白,要有个占位说明。
    func testPreviewFallsBackWhenAssistantHasNoText() {
        let messages = [ProviderMessage(role: "assistant", content: nil, toolCalls: [
            ToolCallPayload(id: "1", function: FunctionCallPayload(name: "read_file", arguments: "{}")),
        ])]
        XCTAssertEqual(ChatLayout.lastMessagePreview(messages), "AI 正在处理…")
    }

    func testPreviewMarksDeniedTool() {
        let messages = [ProviderMessage(role: "tool", content: "用户拒绝了此操作。", toolName: "run_command")]
        XCTAssertEqual(ChatLayout.lastMessagePreview(messages), "已拒绝:run_command")
    }

    func testPreviewMarksExecutedTool() {
        let messages = [ProviderMessage(role: "tool", content: "exit code: 0\nOK", toolName: "read_file")]
        XCTAssertEqual(ChatLayout.lastMessagePreview(messages), "已执行:read_file")
    }

    func testPreviewIsNilForEmptyTranscript() {
        XCTAssertNil(ChatLayout.lastMessagePreview([]))
    }

    func testPreviewIsNilWhenOnlySystemMessageExists() {
        XCTAssertNil(ChatLayout.lastMessagePreview([ProviderMessage(role: "system", content: "你是…")]))
    }
}
