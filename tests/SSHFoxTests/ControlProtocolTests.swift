import XCTest
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

final class ControlProtocolTests: XCTestCase {
    private func pending() -> ControlFrame {
        let calls = ["a", "b", "c"].map {
            ToolCallPayload(id: $0, function: .init(name: "run_command", arguments: "{}"))
        }
        let record = RemoteTaskStore.Record(taskID: UUID(), title: "测试", status: TaskStatus.paused.rawValue,
            workspacePath: "/work", workspaceName: "测试", updatedAt: Date(), deviceLabel: "Mac",
            messages: [.assistant(nil, toolCalls: calls), .toolResult(callID: "a", name: "run_command", output: "完成")])
        var frame = ControlFrame(owner: "Mac", record: record)
        frame.approval = ApprovalRequest(id: "b", toolName: "run_command", preview: "测试", cwd: "/work", risk: .medium, reason: "")
        frame.arguments = "{}"
        return frame
    }

    func testApprovalBindsArgumentsRevisionAndTime() {
        var frame = pending()
        let command = ControlMessage(frame: frame, action: .approve)
        XCTAssertTrue(command.matches(frame, now: command.issued))
        XCTAssertFalse(command.matches(frame, now: command.issued.addingTimeInterval(61)))
        XCTAssertFalse(command.matches(frame, now: command.issued.addingTimeInterval(-6)))
        frame.arguments = "修改"
        XCTAssertFalse(command.matches(frame, now: command.issued))
        frame.arguments = "{}"
        frame.revision = UUID()
        XCTAssertFalse(command.matches(frame, now: command.issued))
    }

    func testTransferInvalidatesOldCommands() throws {
        var frame = pending()
        let commands = [ControlAction.approve, .deny, .stop, .append("补充")].map { ControlMessage(frame: frame, action: $0) }
        XCTAssertThrowsError(try frame.transferred(to: "手机", verification: ""))
        frame.active = false
        let next = try frame.transferred(to: "手机", verification: "")
        XCTAssertTrue(next.needsResume)
        XCTAssertEqual(next.outstanding.map(\.id), ["b", "c"])
        for command in commands { XCTAssertFalse(command.matches(next, now: Date())) }
    }

    func testUnknownResultRequiresVerificationAndPauses() throws {
        var frame = pending()
        frame.active = false
        frame.approval = nil
        frame.arguments = nil
        frame.uncertain = "run_command"
        XCTAssertThrowsError(try frame.transferred(to: "手机", verification: " "))
        let next = try frame.transferred(to: "手机", verification: "已完成部署")
        XCTAssertFalse(next.needsResume)
        XCTAssertNil(next.uncertain)
        XCTAssertTrue(next.outstanding.isEmpty)
        XCTAssertEqual(next.record.messages.compactMap(\.toolCallID), ["a", "b", "c"])
        XCTAssertTrue(next.record.messages.last?.content?.contains("未执行") == true)
    }
}
