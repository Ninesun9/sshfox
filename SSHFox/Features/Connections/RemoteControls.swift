import Foundation
import Combine

/// 打开的控制面板才读取远端。版本不变只读小包，所有可操作内容都由已配对设备签名。
@MainActor
final class RemoteControls: ObservableObject {
    @Published private(set) var items: [ControlFrame] = []
    private var channel: String?

    func refresh(host: SSHHost, app: AppState) async throws {
        let link = try await ControlLink.connect(host, app: app)
        if channel != link.pair.channel { items = []; channel = link.pair.channel }
        let known = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let ids = try await link.store.list()
        var result: [ControlFrame] = []
        for id in Set(ids) {
            try Task.checkCancellation()
            guard let state = try await link.store.watch(id) else { continue }
            var frame: ControlFrame
            if let cached = known[id], cached.revision == state.revision {
                frame = cached
                frame.active = state.active
            } else if let fresh = try await link.read(id) {
                frame = fresh
            } else { continue }
            if let live = state.live, frame.active, state.revision == frame.revision,
               let body = try? link.pair.open(live, context: "live/1/\(id)/\(frame.run)", sender: frame.owner),
               let update = try? JSONDecoder().decode(ControlLive.self, from: body),
               update.revision == frame.revision, update.time >= frame.updatedAt {
                frame.updatedAt = update.time
                frame.streaming = update.text
                frame.activity = update.activity ?? frame.activity
                frame.receipt = update.receipt
            }
            result.append(frame)
        }
        try link.check(app)
        try Task.checkCancellation()
        items = result.sorted { $0.active != $1.active ? $0.active : $0.updatedAt > $1.updatedAt }
    }

    func send(_ action: ControlAction, frame: ControlFrame, host: SSHHost, app: AppState) async throws {
        let link = try await ControlLink.connect(host, app: app)
        let message = ControlMessage(frame: frame, action: action)
        guard frame.owner == link.pair.peerID, frame.active, message.matches(frame, now: Date()),
              let current = try await link.store.watch(frame.id), current.active,
              current.revision == frame.revision else { throw ControlStore.Failure.lost }
        try link.check(app)
        try await link.store.command(frame.id, run: frame.run, bytes: link.seal(message))
    }

    func takeOver(_ frame: ControlFrame, verification: String, host: SSHHost, app: AppState) async throws {
        let link = try await ControlLink.connect(host, app: app)
        guard !frame.active, let latest = try await link.read(frame.id), !latest.active,
              latest.revision == frame.revision, latest.run == frame.run,
              let secret = app.hostSecret(for: host) else { throw ControlStore.Failure.lost }
        var next = try latest.transferred(to: link.pair.localID, verification: verification)
        let ssh = await app.sshSessions.service(for: host, secret: secret)
        let root = try await PathGuard(workspaceRoot: next.record.workspacePath).resolveCanonical(".", ssh: ssh)
        guard root.hasPrefix("/"), root != "/", !PathGuard.isWriteProtected(root, root: "/"),
              try await ssh.run("test -d " + shellQuoted(root), cwd: nil, timeout: 15).succeeded
        else { throw RemoteTaskStore.StoreError.malformed("接管工作区不可用。") }
        if next.needsResume {
            guard let model = app.database.defaultModelConfig,
                  let key = app.providerIdentity(for: model), !key.isEmpty else {
                throw RemoteTaskStore.StoreError.conflict("请先在本机配置可用的默认模型。")
            }
        }
        try link.check(app)
        try app.runs.checkTransfer(next, hostID: host.id)
        // 在同一个远端提交点更换执行者，旧端随后的续租、写前提交都会失败。
        try await link.store.claim(next.id, previous: latest.revision, run: next.run,
                                   revision: next.revision, bytes: next.encoded(link.pair))
        try link.check(app)
        try app.runs.checkTransfer(next, hostID: host.id)
        try app.runs.acceptSnapshot(next.record, hostID: host.id, paired: true)
        guard let task = app.database.tasks.first(where: { $0.id == next.id }) else { throw ControlStore.Failure.lost }
        for var job in next.jobs {
            job.workspaceID = task.workspaceID
            if !app.database.jobs.contains(where: { $0.id == job.id }) { app.database.recordJob(job) }
        }
        if next.needsResume {
            guard let controller = app.runs.attach(task: task) else { throw ControlStore.Failure.lost }
            controller.resumePaired(ControlSession(link: link, frame: next, app: app))
            app.runs.release(taskID: task.id)
        } else {
            next.revision = UUID()
            next.active = false
            try await link.store.publish(next.id, run: next.run, revision: next.revision,
                                         bytes: next.encoded(link.pair), release: true)
        }
        app.openTask(task.id)
    }
}

extension ControlFrame {
    /// 暂停中的不确定调用不再提交给工具层。把核查结论与原始调用配对，交给用户决定下一步。
    func transferred(to newOwner: String, verification: String) throws -> Self {
        guard !active else { throw ControlStore.Failure.lost }
        var next = self
        next.run = UUID()
        next.revision = UUID()
        next.owner = newOwner
        next.mine = true
        next.active = true
        next.updatedAt = Date()
        next.record.updatedAt = next.updatedAt
        next.record.deviceLabel = RemoteTaskStore.deviceLabel
        next.record.status = TaskStatus.paused.rawValue
        next.receipt = nil
        next.activity = "已接管"
        next.streaming = ""
        if uncertain != nil {
            let text = verification.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.utf8.count <= 8192, !outstanding.isEmpty else {
                throw RemoteTaskStore.StoreError.conflict("请先核查服务器实际结果并填写结论。")
            }
            for (index, call) in outstanding.enumerated() {
                let note = index == 0 ? "执行结果曾中断，用户核查记录：\(text)。禁止自动重试。" : "接管时取消，未执行。"
                next.record.messages.append(.toolResult(callID: call.id, name: call.function.name, output: note))
            }
            next.uncertain = nil
            next.needsResume = false
        }
        if !next.needsResume {
            next.record.messages = AgentRuntime.repairingDanglingToolCalls(next.record.messages)
            next.record.messages += next.queued.map(ProviderMessage.user)
            next.queued = []
            next.approval = nil
            next.arguments = nil
        }
        return next
    }
}
