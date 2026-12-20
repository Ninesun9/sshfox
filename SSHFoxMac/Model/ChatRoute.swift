import Foundation

struct ChatRoute {
    let host: SSHHost?
    let body: String
    typealias Failure = RemoteCodex.Failure

    static func parse(_ text: String, hosts: [SSHHost], pinned: UUID?) throws -> Self {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var target: SSHHost?
        if let pinned {
            guard let host = hosts.first(where: { $0.id == pinned }) else { throw Failure("指定连接已删除，请重新选择。") }
            target = host
        }
        if body.hasPrefix("@") || body.hasPrefix("＠") {
            let name = String(body.dropFirst().prefix { !$0.isWhitespace })
            let matches = hosts.filter { !name.isEmpty && ($0.name.caseInsensitiveCompare(name) == .orderedSame ||
                $0.hostname.caseInsensitiveCompare(name) == .orderedSame) }
            guard matches.count == 1, let match = matches.first else {
                throw Failure("未找到唯一的服务器。请从 @ 列表选择，再输入任务。")
            }
            if let target, target.id != match.id { throw Failure("目标冲突。一个对话只能指定一台服务器。") }
            target = match
            body = String(body.dropFirst(1 + name.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !body.isEmpty, !body.contains("\0"), body.utf8.count <= 16384 else { throw Failure("请输入不超过 16 KiB 的任务。") }
        if body.split(whereSeparator: \.isWhitespace).contains(where: { $0.hasPrefix("@") || $0.hasPrefix("＠") }) {
            throw Failure("请在消息开头指定一台服务器，或直接从 @ 列表选择。")
        }
        return Self(host: target, body: body)
    }

    static func best(_ hosts: [SSHHost], profiles: [UUID:ResourceProfile], use: ResourceUse, now: Date) -> SSHHost? {
        ChatSelection(use: use, size: 0, now: now).rank(hosts, profiles: profiles).first { $0.score != nil }?.host
    }
}

@MainActor
final class ChatLauncher: ObservableObject {
    struct Offer: Identifiable {
        let id = UUID()
        let host: SSHHost
        let message: String
        var space: Workspace?
        let size: Int
        let spaces: [Workspace]
        let reason: String
        let model: ModelConfiguration
        let automatic: Bool
        let use: ResourceUse
        var folder: String { "sshfox-" + id.uuidString.lowercased() }
    }
    @Published var text = ""
    @Published var pin: UUID?
    @Published var use = ResourceUse.compute
    @Published var size = ""
    @Published var progress = ""
    @Published var ranking: [ChatSelection.Result] = []
    private var selectionTask: Task<Void, Never>?
    @Published var busy = false
    @Published var error = ""
    @Published var offer: Offer?
    @Published var picking = false
    private let connection = CodexDispatchModel()
    typealias Failure = RemoteCodex.Failure

    static func createWorkspace(_ id: UUID, ssh: SSHService) async throws -> String {
        let folder = "sshfox-" + id.uuidString.lowercased()
        let command = """
        (umask 077 && cd "$HOME" && test -n "$HOME" && mkdir -m 700 \(shellQuoted(folder)) && cd \(shellQuoted(folder)) && pwd -P)
        """
        let result = try await ssh.run(command,cwd:nil,timeout:20)
        let path = result.output.trimmingCharacters(in:.whitespacesAndNewlines)
        guard result.succeeded, path.hasPrefix("/"), path.hasSuffix("/"+folder), !path.contains("\n"),
              !PathGuard.isSensitivePath(path) else { throw Failure("无法创建独立工作区，请检查家目录权限。") }
        return try await PathGuard(workspaceRoot:path).resolveCanonical(".",ssh:ssh)
    }

    func submit(_ app: AppState) {
        guard !busy, selectionTask == nil else { return }
        selectionTask = Task {
            defer { selectionTask = nil }
            await prepare(app)
        }
    }

    func cancelSelection() {
        selectionTask?.cancel()
    }

    private func selectHost(_ app: AppState, use: ResourceUse, size: Int) async throws -> ChatSelection.Result {
        let db = app.database
        let pool = db.fleetHosts
        guard !pool.isEmpty else { throw Failure("资源池暂无节点。请从节点页添加，或用 @ 直接指定连接。") }
        let policy = ChatSelection(use: use, size: size, now: Date())
        let pending = pool.filter { policy.needsSample($0, db.resources[$0.id] ?? ResourceProfile()) }
        progress = "采集资源 0 / \(pending.count)"
        var completed = 0
        await withTaskGroup(of: Void.self) { group in
            for (i, host) in pending.enumerated() {
                if i >= 3 {
                    await group.next()
                    completed += 1
                    progress = "采集资源 \(completed) / \(pending.count)"
                }
                guard !Task.isCancelled else { break }
                group.addTask { @MainActor in
                    guard !Task.isCancelled, let live = db.host(id: host.id), live.sameResourceTarget(host),
                          live.trustedPublicKeys == host.trustedPublicKeys,
                          db.fleetHosts.contains(where: { $0.id == live.id }),
                          policy.exclusion(live, db.resources[live.id] ?? ResourceProfile()) == nil else { return }
                    await db.sampleCapacity(host.id, app: app)
                }
            }
            for await _ in group {
                completed += 1
                progress = "采集资源 \(completed) / \(pending.count)"
            }
        }
        try Task.checkCancellation()
        let current = Set(db.fleetHosts.map(\.id))
        var skipped = [UUID:String]()
        for h in pool {
            guard current.contains(h.id), let live = db.host(id:h.id), live.sameResourceTarget(h),
                  live.trustedPublicKeys == h.trustedPublicKeys else {
                skipped[h.id] = "连接或资源池已变化"
                continue
            }
            if db.sampling.contains(h.id) { skipped[h.id] = "另一个窗口正在采集" }
        }
        let latest = ChatSelection(use: use, size: size, now: Date())
        var results = latest.rank(pool, profiles: db.resources, busy: db.occupiedEndpoints, skipped: skipped)
        // 缓存命中后也要核验被选中入口的凭据，缺少凭据时继续查找下一个可用候选。
        for candidate in results where candidate.score != nil {
            if app.hostSecret(for: candidate.host) != nil {
                ranking = results
                return candidate
            }
            skipped[candidate.id] = "未保存登录凭据"
            results = latest.rank(pool, profiles: db.resources, busy: db.occupiedEndpoints, skipped: skipped)
        }
        ranking = results
        throw Failure("没有符合条件的节点，请查看选机详情。")
    }

    func prepare(_ app: AppState) async {
        guard !busy, offer == nil, !Task.isCancelled else { return }
        busy = true
        defer { busy = false; progress = "" }
        error = ""
        ranking = []
        let db = app.database
        do {
            let route = try ChatRoute.parse(text, hosts: db.hosts, pinned: pin)
            let use = self.use
            guard let size = Int(route.host != nil || self.size.isEmpty ? "0" : self.size), size >= 0 else {
                throw Failure("所需空间请填写非负整数。")
            }
            guard let model = db.defaultModelConfig, app.providerIdentity(for:model)?.isEmpty == false else {
                throw Failure("请先在设置中配置默认模型或本机 CLI。")
            }
            let host: SSHHost
            let reason: String
            if let explicit = route.host {
                host = explicit
                reason = "仅使用指定连接，失败时不换机"
            } else {
                let winner = try await selectHost(app, use: use, size: size)
                host = winner.host
                reason = winner.reason
            }
            try Task.checkCancellation()
            guard host.hasTrustedHostKey else { throw Failure("请先在节点页连接这台机器，核对 SSH 主机指纹。") }
            guard app.hostSecret(for:host) != nil else { throw Failure("这条连接没有保存凭据，请在节点页编辑。") }
            let ws = RemoteCodex.target(host,spaces:db.workspaces,profile:db.resources[host.id] ?? ResourceProfile(),selected:nil)
            offer = Offer(host:host,message:route.body,space:ws,size:size,spaces:db.workspaces.filter { $0.hostID == host.id },
                          reason:reason,model:model,automatic:route.host == nil,use:use)
        } catch is CancellationError {
            error = "已取消选机，任务未发送。"
        } catch { self.error = error.localizedDescription }
    }

    func start(_ plan: Offer, app: AppState, workspace: TerminalWorkspace) async {
        guard !busy, offer?.id == plan.id else { return }
        offer = nil
        busy = true
        defer { busy = false; progress = "" }
        let db = app.database
        let host = plan.host
        func check() throws {
            guard let live = db.host(id:host.id), live.sameResourceTarget(host),
                  live.trustedPublicKeys == host.trustedPublicKeys, db.defaultModelConfig == plan.model,
                  !plan.automatic || (db.fleetHosts.contains { $0.id == host.id } &&
                    db.resources[host.id]?.assessment(plan.use,size:plan.size,now:Date()).score != nil)
            else { throw Failure("目标、模型或资源条件已变化，请重新核对。") }
        }
        do {
            try check()
            let space: Workspace
            if let selected = plan.space {
                guard selected.hostID == host.id, db.workspace(id:selected.id) == selected else { throw Failure("工作区已变化，请重新核对。") }
                space = selected
            } else {
                let root = try await connection.connected(host,app:app) { ssh in
                    try await Self.createWorkspace(plan.id, ssh: ssh)
                }
                try check()
                space = Workspace(hostID:host.id,name:"任务工作区",remotePath:root)
                db.upsertWorkspace(space)
            }
            if plan.size > 0 {
                progress = "核对工作区实际可用空间"
                try await connection.connected(host, app: app) { ssh in
                    let root = try await PathGuard(workspaceRoot: space.remotePath).resolveCanonical(".", ssh: ssh)
                    let result = try await ssh.run(CapacitySample.command(path: root), cwd: nil, timeout: 15)
                    guard result.succeeded, let sample = CapacitySample.parse(result.output),
                          sample.freeGiB >= Double(plan.size) else {
                        throw Failure("实际工作区空间不足或无法读取，任务未发送。")
                    }
                }
                try check()
                guard db.workspace(id: space.id) == space else { throw Failure("工作区已变化，请重新核对。") }
            }
            var task = TaskRecord(workspaceID:space.id,title:String(plan.message.prefix(54)))
            task.lockedConnection = host
            db.upsertTask(task)
            guard let vm = app.runs.attach(task:task) else { throw Failure("无法打开任务，请检查连接配置。") }
            vm.send(plan.message)
            app.runs.release(taskID:task.id)
            text = ""
            pin = nil
            error = ""
            use = .compute
            size = ""
            ranking = []
            workspace.openTask(task.id)
        } catch { self.error = error.localizedDescription }
    }
}
