import Foundation

/// 一轮只持有一份执行权。心跳负责展示与收信，真正的工具必须等写前检查点提交。
@MainActor
final class ControlSession {
    let link: ControlLink
    private(set) var frame: ControlFrame
    private weak var vm: TaskChatViewModel?
    private weak var app: AppState?
    private var polling: Task<Void, Never>?
    private var consumed: Set<UUID> = []
    private var closed = false
    private var publishing = false
    private var lastContact = ContinuousClock.now

    init(link: ControlLink, frame: ControlFrame, app: AppState) {
        self.link = link
        self.frame = frame
        self.app = app
    }

    func attach(_ controller: TaskChatViewModel) {
        vm = controller
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.closed, self.vm != nil else { return }
                await self.tick()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func validate() throws {
        try Task.checkCancellation()
        guard !closed, let app,
              app.database.tasks.contains(where: { $0.id == frame.id }) else { throw ControlStore.Failure.lost }
        try link.check(app)
    }

    private func tick() async {
        guard let vm else { return }
        do {
            try validate()
            let live = ControlLive(revision: frame.revision, text: String(vm.streamingText.suffix(1800)),
                                   activity: vm.currentActivity.map { String($0.prefix(360)) }, receipt: frame.receipt)
            let bytes = try link.pair.seal(JSONEncoder().encode(live), context: "live/1/\(frame.id)/\(frame.run)")
            let started = ContinuousClock.now
            let incoming = try await link.store.pulse(frame.id, run: frame.run, live: bytes)
            try validate()
            guard started.duration(to: .now) < .seconds(30) else { lose(); return }
            lastContact = started
            guard !publishing, let incoming, let message = try? link.open(incoming, for: frame),
                  message.matches(frame, now: Date()), !consumed.contains(message.id) else { return }
            let short = String(message.id.uuidString.prefix(8))
            switch message.action {
            case .approve, .deny:
                guard let approval = frame.approval, vm.pendingApproval?.id == approval.id else { return }
                frame.receipt = (message.action == .approve ? "已批准 " : "已拒绝 ") + short
                vm.resolveApproval(approved: message.action == .approve)
            case .stop:
                frame.receipt = "已停止 " + short
                vm.stop()
            case .append(let text):
                guard frame.queued.count < 8 else { frame.receipt = "追加队列已满 " + short; break }
                frame.queued.append(text)
                frame.receipt = "已收到追加指令 " + short
            }
            consumed.insert(message.id)
        } catch is CancellationError {
            return
        } catch {
            guard !closed, !Task.isCancelled else { return }
            if case ControlStore.Failure.lost = error { lose() }
            else if lastContact.duration(to: .now) >= .seconds(30) { lose() }
            else { vm.syncNote = "远程控制正在重连，无法确认执行权时将暂停。" }
        }
    }

    private func lose() {
        closed = true
        polling?.cancel()
        vm?.stop()
        vm?.syncNote = "无法确认执行权，已暂停。请在跨设备接续中核对最新检查点。"
    }

    var hasInstructions: Bool { !frame.queued.isEmpty }

    func takeInstructions() -> [String] {
        defer { frame.queued.removeAll() }
        return frame.queued
    }

    enum Phase {
        case thinking, waiting(ApprovalRequest, ToolCallPayload), executing(ToolCallPayload), result
    }

    func checkpoint(_ messages: [ProviderMessage], phase: Phase) async throws {
        try validate()
        guard !publishing else { throw ControlStore.Failure.lost }
        publishing = true
        defer { publishing = false }
        var value = frame
        value.record.messages = messages
        value.approval = nil
        value.arguments = nil
        value.uncertain = nil
        switch phase {
        case .thinking: value.activity = "正在请求模型"
        case .waiting(let approval, let call):
            value.approval = approval
            value.arguments = call.function.arguments
            value.activity = "等待批准"
        case .executing(let call):
            value.activity = "执行 " + call.function.name
            value.uncertain = call.function.name + "\n" + call.function.arguments
        case .result:
            value.step += 1
            value.activity = "已记录工具结果"
        }
        // 回包途中设备可能休眠。超过安全窗口后，旧回包不能作为执行依据。
        let started = ContinuousClock.now
        try await publish(value, release: false)
        guard started.duration(to: .now) < .seconds(30) else { throw ControlStore.Failure.lost }
        try validate()
    }

    private func publish(_ next: ControlFrame, release: Bool) async throws {
        guard let app else { throw ControlStore.Failure.lost }
        try link.check(app)
        var value = next
        value.revision = UUID()
        value.updatedAt = Date()
        value.record.updatedAt = value.updatedAt
        value.record.tokensIn = vm?.tokensIn ?? value.record.tokensIn
        value.record.tokensOut = vm?.tokensOut ?? value.record.tokensOut
        value.jobs = app.database.jobs(taskID: value.id)
        value.active = !release
        let bytes = try value.encoded(link.pair)
        try await link.store.publish(value.id, run: value.run, revision: value.revision,
                                     bytes: bytes, release: release)
        frame = value
        lastContact = .now
    }

    /// 未知结果不允许被本机的“已取消”占位消息覆盖。只能通过核查后接管解除。
    func finish(messages: [ProviderMessage], status: TaskStatus) -> Task<Void, Never>? {
        guard !closed else { return nil }
        closed = true
        polling?.cancel()
        // 如果写前提交仍在路上，避免和它并发发布；让租约自然到期。
        guard !publishing else { return nil }
        return Task {
            var value = frame
            value.needsResume = false
            if value.uncertain == nil {
                value.record.messages = messages
                value.approval = nil
                value.arguments = nil
                value.record.status = status.isActive ? TaskStatus.paused.rawValue : status.rawValue
            }
            value.activity = value.uncertain == nil ? status.displayName : "操作结果待核查"
            do { try await publish(value, release: true) }
            catch { vm?.syncNote = "最后检查点未确认，请稍后刷新远程进度。" }
        }
    }
}
