import XCTest
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 任务间邮件:参数校验、审批卡片、策略、收件人列表、交给 AI 的正文、通知文案。
final class TaskMailTests: XCTestCase {
    private let to = UUID()

    @MainActor
    func testApprovalSourceAndPrivateNotificationTitle() {
        let task = TaskRecord(workspaceID: UUID(), title: "私密主题", parentTaskID: UUID())
        XCTAssertEqual(task.notificationTitle, "邮件任务")
        var mail = TaskMail(fromTaskID: UUID(), fromLabel: "发件人", toTaskID: task.id,
                            subject: task.title, body: "正文")
        XCTAssertTrue(TaskMailCourier.compose(mail).contains("审批方式未知"))
        mail.autoApproved = true
        XCTAssertTrue(TaskMailCourier.compose(mail).contains("未逐封确认"))
        mail.autoApproved = false
        XCTAssertTrue(TaskMailCourier.compose(mail).contains("用户已确认发送"))
    }

    private struct NoNetworkProvider: ModelProvider {
        func stream(messages: [ProviderMessage], tools: [[String: Any]]) -> AsyncThrowingStream<ModelEvent, Error> {
            XCTFail("取消后不能启动模型")
            return AsyncThrowingStream { $0.finish() }
        }
    }

    func testCancelledPreparationCannotStartRuntime() async {
        let runtime = AgentRuntime(provider: NoNetworkProvider(),
            router: ToolRouter(context: ToolContext(ssh: FakeSSHService(), workspaceRoot: "/p")),
            workspaceRoot: "/p", initialTranscript: [])
        let preparing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await runtime.send(userMessage: "停止", systemPrompt: "测试")
        }
        await preparing.value
        let messages = await runtime.currentTranscript
        XCTAssertTrue(messages.isEmpty)
    }

    // MARK: - 参数

    func testParseAcceptsMinimalMail() throws {
        let parsed = try MailTools.parse(args: [
            "to": to.uuidString, "subject": " 接口改了 ", "body": "请同步前端",
        ])
        XCTAssertEqual(parsed.to, to)
        XCTAssertEqual(parsed.subject, "接口改了")
        XCTAssertNil(parsed.inReplyTo)
        XCTAssertEqual(parsed.files, [])
    }

    func testParseRejectsBadInput() {
        XCTAssertThrowsError(try MailTools.parse(args: ["to": "nope", "subject": "a", "body": "b"]))
        XCTAssertThrowsError(try MailTools.parse(args: ["to": to.uuidString, "subject": "", "body": "b"]))
        XCTAssertThrowsError(try MailTools.parse(args: ["to": to.uuidString, "subject": "a", "body": "  "]))
        XCTAssertThrowsError(try MailTools.parse(args: [
            "to": to.uuidString, "subject": String(repeating: "长", count: 61), "body": "b",
        ]))
        XCTAssertThrowsError(try MailTools.parse(args: [
            "to": to.uuidString, "subject": "a", "body": String(repeating: "x", count: MailTools.maxBodyChars + 1),
        ]))
        XCTAssertThrowsError(try MailTools.parse(args: [
            "to": to.uuidString, "subject": "a", "body": "b", "in_reply_to": "not-a-uuid",
        ]))
        XCTAssertThrowsError(try MailTools.parse(args: [
            "to": to.uuidString, "subject": "a", "body": "b",
            "files": (1...6).map { "f\($0).txt" },
        ]))
    }

    func testParseDedupesFilesAndReadsReply() throws {
        let reply = UUID()
        let parsed = try MailTools.parse(args: [
            "to": to.uuidString, "subject": "a", "body": "b",
            "in_reply_to": reply.uuidString, "files": ["a.txt", " a.txt ", "", "b.txt"],
        ])
        XCTAssertEqual(parsed.inReplyTo, reply)
        XCTAssertEqual(parsed.files, ["a.txt", "b.txt"])
    }

    func testEmptyReplyIsIgnored() throws {
        let parsed = try MailTools.parse(args: [
            "to": to.uuidString, "subject": "a", "body": "b", "in_reply_to": "",
        ])
        XCTAssertNil(parsed.inReplyTo)
    }

    // MARK: - 工具声明与策略

    func testToolsHiddenWithoutBridge() {
        let names = ToolRouter(context: ToolContext(ssh: FakeSSHService(), workspaceRoot: "/p"))
            .schemas.compactMap { $0["name"] as? String }
        XCTAssertFalse(names.contains("send_mail"))
        XCTAssertFalse(names.contains("list_mail_recipients"))
    }

    func testSendMailAlwaysAsksAndListIsReadOnly() {
        let engine = PolicyEngine()
        if case .ask = engine.evaluate(
            toolName: "send_mail", arguments: ["files": ["a"]], workspaceRoot: "/p"
        ) {} else { XCTFail("send_mail 必须审批") }
        if case .allow = engine.evaluate(
            toolName: "list_mail_recipients", arguments: [:], workspaceRoot: "/p"
        ) {} else { XCTFail("list_mail_recipients 是只读的") }
    }

    func testApprovalDetailShowsRecipientBodyAndFiles() throws {
        let detail = try XCTUnwrap(AgentRuntime.approvalDetail(
            toolName: "send_mail",
            args: ["to": to.uuidString, "subject": "接口改了", "body": "第一行\n第二行", "files": ["api.yaml"]],
            targetLabel: "任务「前端」(mini · web)"
        ))
        XCTAssertTrue(detail.contains("任务「前端」(mini · web)"))
        XCTAssertTrue(detail.contains("接口改了"))
        XCTAssertTrue(detail.contains("第一行\n第二行"))
        XCTAssertTrue(detail.contains("- api.yaml"))
    }

    func testApprovalDetailFlagsUnknownRecipient() throws {
        let detail = try XCTUnwrap(AgentRuntime.approvalDetail(
            toolName: "send_mail", args: ["to": to.uuidString, "subject": "a", "body": "b"]
        ))
        XCTAssertTrue(detail.contains("认不出"))
    }

    func testRecipientLabelIsLookedUpLive() async {
        var context = ToolContext(ssh: FakeSSHService(), workspaceRoot: "/p")
        let id = to
        context.mail = MailBridge(
            recipients: { [MailRecipient(id: id, kind: .workspace, name: "web", location: "mini · web")] },
            send: { _ in "" }
        )
        let label = await ToolRouter(context: context)
            .mailRecipientLabel(toolName: "send_mail", args: ["to": id.uuidString])
        XCTAssertEqual(label, "工作区 mini · web(会新建一个任务)")
    }

    // MARK: - 收件人与正文

    @MainActor
    func testRecipientsExcludeSenderAndListWorkspaces() {
        let host = SSHHost(name: "mini", hostname: "h", username: "u")
        let ws = Workspace(hostID: host.id, name: "api", remotePath: "/srv/api")
        let sender = TaskRecord(workspaceID: ws.id, title: "后端")
        let other = TaskRecord(workspaceID: ws.id, title: "")
        let orphan = TaskRecord(workspaceID: UUID(), title: "孤儿")
        let list = TaskMailCourier.recipients(
            tasks: [sender, other, orphan], workspaces: [ws], hosts: [host], excluding: sender.id
        )
        XCTAssertEqual(list.map(\.id), [other.id, ws.id])
        XCTAssertEqual(list[0].name, "未命名任务")
        XCTAssertEqual(list[1].location, "mini · api")
    }

    @MainActor
    func testComposeCarriesReplyIDsAndAttachments() {
        let mail = TaskMail(
            fromTaskID: UUID(), fromLabel: "「后端」mini · api", toTaskID: UUID(),
            subject: "接口改了", body: "把 /v1 换成 /v2", attachments: ["sshfox-attachments/api.yaml"]
        )
        let text = TaskMailCourier.compose(mail)
        XCTAssertTrue(text.contains(mail.id.uuidString))
        XCTAssertTrue(text.contains(mail.fromTaskID.uuidString))
        XCTAssertTrue(text.contains("把 /v1 换成 /v2"))
        XCTAssertTrue(text.contains("- sshfox-attachments/api.yaml"))
    }

    func testMailDecodesWithoutOptionalFields() throws {
        let json = #"{"id":"\#(UUID().uuidString)","fromTaskID":"\#(UUID().uuidString)","fromLabel":"x","toTaskID":"\#(UUID().uuidString)","subject":"s","body":"b","attachments":[],"sentAt":0}"#
        let mail = try JSONDecoder().decode(TaskMail.self, from: Data(json.utf8))
        XCTAssertTrue(mail.isPending)
    }

    // MARK: - 通知

    func testMailNoticeDoesNotLeakSubject() {
        let notice = TaskNotice.make(
            taskID: UUID(), kind: .mail, taskTitle: "前端", hostName: "mini", workspaceName: "web"
        )
        XCTAssertEqual(notice.title, "收到任务邮件")
        XCTAssertTrue(notice.body.contains("前端"))
        XCTAssertTrue(notice.body.contains("mini · web"))
    }

    // MARK: - 自动化

    func testAutoApproveOnlyCoversSendMail() async {
        var context = ToolContext(ssh: FakeSSHService(), workspaceRoot: "/p")
        context.mail = MailBridge(recipients: { [] }, send: { _ in "" }, autoApprove: { true })
        let router = ToolRouter(context: context)
        let mailOK = await router.mailAutoApproved(toolName: "send_mail")
        let commandOK = await router.mailAutoApproved(toolName: "run_command")
        XCTAssertTrue(mailOK)
        XCTAssertFalse(commandOK)
    }

    func testAutoApproveDefaultsOff() async {
        var context = ToolContext(ssh: FakeSSHService(), workspaceRoot: "/p")
        context.mail = MailBridge(recipients: { [] }, send: { _ in "" })
        let ok = await ToolRouter(context: context).mailAutoApproved(toolName: "send_mail")
        XCTAssertFalse(ok)
    }

    private func mail(to: UUID, hop: Int? = nil, auto: Bool = false, handled: Date? = nil) -> TaskMail {
        var mail = TaskMail(fromTaskID: UUID(), fromLabel: "x", toTaskID: to, subject: "s", body: "b")
        mail.hop = hop
        mail.autoDelivered = auto ? true : nil
        mail.handledAt = handled
        return mail
    }

    func testHopCountsUpAlongReplies() {
        XCTAssertEqual(MailAutomation.hop(replyingTo: nil), 1)
        XCTAssertEqual(MailAutomation.hop(replyingTo: mail(to: to, hop: 3)), 4)
        // 老数据没有 hop,当第 1 轮。
        XCTAssertEqual(MailAutomation.hop(replyingTo: mail(to: to)), 2)
    }

    func testHopLimitStopsAutoDelivery() {
        let now = Date()
        XCTAssertTrue(MailAutomation.canAutoDeliver(mail(to: to, hop: MailAutomation.maxAutoHops), history: [], now: now))
        let over = mail(to: to, hop: MailAutomation.maxAutoHops + 1)
        XCTAssertFalse(MailAutomation.canAutoDeliver(over, history: [], now: now))
        XCTAssertNotNil(MailAutomation.holdReason(over, history: [], now: now))
    }

    func testHourlyLimitCountsOnlyRecentAutoMailToSameTask() {
        let now = Date()
        var history = (0..<MailAutomation.maxAutoPerHour - 1).map { _ in
            mail(to: to, auto: true, handled: now.addingTimeInterval(-60))
        }
        history.append(mail(to: to, auto: true, handled: now.addingTimeInterval(-7200)))   // 一小时前
        history.append(mail(to: to, auto: false, handled: now))                            // 手动转交
        history.append(mail(to: UUID(), auto: true, handled: now))                         // 别的任务
        let incoming = mail(to: to, hop: 1)
        XCTAssertTrue(MailAutomation.canAutoDeliver(incoming, history: history, now: now))
        history.append(mail(to: to, auto: true, handled: now))
        XCTAssertFalse(MailAutomation.canAutoDeliver(incoming, history: history, now: now))
    }
}
