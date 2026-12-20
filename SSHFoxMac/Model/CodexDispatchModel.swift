import Foundation

@MainActor
final class CodexDispatchModel: ObservableObject {
    typealias Node = RemoteCodex.Node
    typealias Failure = RemoteCodex.Failure
    @Published var prompt = ""
    @Published var access = RemoteCodex.Access.read
    @Published var use = ResourceUse.compute
    @Published var size = ""
    @Published var chosen: UUID?
    @Published var plan: RemoteCodex.Plan?
    @Published var busy = false
    @Published var nodes: [UUID: Node] = [:]
    @Published var issues: [UUID: String] = [:]
    @Published var message = ""
    @Published var log = ""
    @Published var logID: String?
    @Published var showHistory = false

    var amount: Int? { size.isEmpty ? 0 : Int(size) }
    var valid: Bool {
        (amount ?? -1) >= 0 && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !prompt.contains("\0") && prompt.utf8.count <= 16384
    }

    func connected<T>(_ host: SSHHost, app: AppState, perform: (SSHService) async throws -> T) async throws -> T {
        guard let live = app.database.host(id: host.id), !live.isLocal,
              SSHSessionManager.sameEndpoint(host, live), live.trustedPublicKeys == host.trustedPublicKeys else {
            throw Failure("连接配置已变化，请重新检测")
        }
        guard live.hasTrustedHostKey else { throw Failure("请先连接并核对主机指纹") }
        guard let secret = app.hostSecret(for: live) else { throw Failure("没有保存登录凭据") }
        let lane = UUID()
        let ssh = await app.sshSessions.agentService(for: live, secret: secret, taskID: lane)
        do {
            let result = try await perform(ssh)
            await app.sshSessions.releaseAgentService(taskID: lane)
            return result
        } catch {
            await app.sshSessions.releaseAgentService(taskID: lane)
            throw error
        }
    }

    func inspect(_ host: SSHHost, workspace: Workspace, app: AppState) async throws -> Node {
        try await connected(host, app: app) { ssh in
            let root = try await PathGuard(workspaceRoot: workspace.remotePath).resolveCanonical(".", ssh: ssh)
            guard root.hasPrefix("/"), root != "/" else { throw Failure("请选择具体的项目目录") }
            let marker = RemoteProbe.makeMarker()
            let result = try await ssh.run(RemoteCodex.probe(cwd: root, marker: marker), cwd: nil, timeout: 25)
            let (node, snapshot) = try RemoteCodex.parse(result.output, marker: marker, host: host,
                                                        workspace: workspace, cwd: root, now: Date())
            guard app.database.workspace(id: workspace.id) == workspace,
                  let live = app.database.host(id: host.id), live.sameResourceTarget(host) else {
                throw Failure("工作区或主机已变更")
            }
            app.database.recordProbe(snapshot, hostID: host.id)
            return node
        }
    }

    /// 每次分配都重新采集。最多同时检测三台，单台失败不拖垮其余候选。
    func prepare(app: AppState, dispatch: Bool) async {
        guard !busy, !dispatch || valid else { return }
        busy = true
        defer { busy = false }
        nodes = [:]
        issues = [:]
        message = ""
        let db = app.database
        let selectedID = chosen
        let explicit = db.workspace(id: selectedID)
        if selectedID != nil && explicit == nil { message = "原工作区已删除，请重新选择。"; return }
        var candidates: [(SSHHost, Workspace?)] = []
        for host in (explicit == nil ? db.fleetHosts : db.hosts) {
            if let explicit, host.id != explicit.hostID { continue }
            let profile = db.resources[host.id] ?? ResourceProfile()
            if explicit == nil && profile.excluded == true { issues[host.id] = "已排除自动分配"; continue }
            if let days = profile.daysLeft(now: Date()), days <= 0 { issues[host.id] = "已到期，请先核对租期"; continue }
            guard let space = RemoteCodex.target(host, spaces: db.workspaces, profile: profile, selected: selectedID) else {
                if dispatch { issues[host.id] = "请添加工作区，或在资源中心指定收件工作区" }
                else { candidates.append((host, nil)) }
                continue
            }
            candidates.append((host, space))
        }
        await withTaskGroup(of: Void.self) { group in
            for (index, pair) in candidates.enumerated() {
                if index >= 3 { await group.next() }
                if Task.isCancelled { break }
                group.addTask { @MainActor in
                    do {
                        guard let space = pair.1 else {
                            let version = try await self.connected(pair.0, app: app) { ssh in
                                let result = try await ssh.run(RemoteCodex.checkCLI, cwd: nil, timeout: 20)
                                return try RemoteCodex.cliVersion(result.output)
                            }
                            self.issues[pair.0.id] = version + " 已登录 · 请添加或指定收件工作区"
                            return
                        }
                        let node = try await self.inspect(pair.0, workspace: space, app: app)
                        self.nodes[pair.0.id] = node
                    } catch { self.issues[pair.0.id] = error.localizedDescription }
                }
            }
        }
        guard !Task.isCancelled, selectedID == chosen else { return }
        let automatic = selectedID == nil
        let now = Date()
        guard let size = amount, size >= 0 else { message = "所需空间请填非负整数。"; return }
        guard let best = RemoteCodex.best(Array(nodes.values), profiles: db.resources, use: use, size: size,
                                          automatic: automatic, now: now) else {
            message = "没有符合条件的节点，请查看检测结果。"
            return
        }
        let reason = RemoteCodex.score(best, profile: db.resources[best.id] ?? ResourceProfile(), use: use,
                                        size: size, automatic: automatic, now: now).1
        if dispatch {
            plan = RemoteCodex.Plan(node: best, prompt: prompt, access: access, reason: reason, use: use, size: size, automatic: automatic)
        } else { message = "首选「\(best.host.name)」 · \(reason)" }
    }

    // 多个窗口可能同时向同一 SSH 入口提交，锁定到启动回执返回。
    private static var launching = Set<FleetEndpoint>()
    private(set) var attemptedLaunch = false

    func submit(_ approved: RemoteCodex.Plan, app: AppState) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = ""
        let node = approved.node
        let db = app.database
        attemptedLaunch = false
        let endpoint = FleetEndpoint(node.host)
        guard Self.launching.insert(endpoint).inserted else {
            message = "该节点正在启动另一项作业，请稍后刷新。"
            return
        }
        defer { Self.launching.remove(endpoint) }
        do {
            try await connected(node.host, app: app) { ssh in
                let cwd = try await PathGuard(workspaceRoot: node.workspace.remotePath).resolveCanonical(".", ssh: ssh)
                let profile = db.resources[node.id] ?? ResourceProfile()
                guard cwd == node.cwd, db.workspace(id: node.workspace.id) == node.workspace,
                      let live = db.host(id: node.id), live.sameResourceTarget(node.host),
                      live.trustedPublicKeys == node.host.trustedPublicKeys,
                      !approved.automatic || db.fleetHosts.contains(where: { $0.id == node.id }),
                      !approved.automatic || RemoteCodex.target(live, spaces: db.workspaces, profile: profile, selected: nil) == node.workspace,
                      RemoteCodex.score(node, profile: profile, use: approved.use, size: approved.size,
                                        automatic: approved.automatic, now: Date()).0 != nil,
                      !db.jobs(hostID: node.id).contains(where: { RemoteCodex.validID($0.id) && $0.state == .running })
                else { throw Failure("主机状态、目录或选机条件已变化，请重新分配。") }
                let command = try RemoteCodex.launch(approved)
                // 先登记未知态，避免远端已启动而连接断开时丢失作业编号。不会自动重发。
                var record = JobRecord(id: approved.jobID, taskID: approved.id, workspaceID: node.workspace.id,
                                       command: approved.access.invocation, cwd: cwd, state: .unknown)
                record.dispatchTitle = String(approved.prompt.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48))
                guard db.reserveJob(record) else {
                    throw Failure("无法登记本地作业，未发送启动命令。请检查存储和作业记录。")
                }
                attemptedLaunch = true
                let response = try await ssh.run(command, cwd: nil, timeout: 30)
                let line = response.output.trimmingCharacters(in: .whitespacesAndNewlines)
                guard response.succeeded, line.hasPrefix("SSHFoxStarted|"),
                      let pid = Int(line.dropFirst("SSHFoxStarted|".count)), pid > 0 else {
                    throw Failure("未收到远端启动回执")
                }
                guard db.jobs.contains(where: { $0.id == record.id }) else { throw Failure("本地记录已删除") }
                record.pid = String(pid)
                record.state = .running
                record.checkedAt = Date()
                db.recordJob(record)
            }
            message = "已交给「\(node.host.name)」，可在作业记录中查看结果。"
            prompt = ""
            nodes = [:]
            showHistory = true
            logID = nil
            log = ""
        } catch {
            message = attemptedLaunch ? "启动状态未确认，请先刷新作业记录，避免重复提交。" : error.localizedDescription
            if attemptedLaunch { showHistory = true }
        }
    }

    func refresh(_ job: JobRecord, app: AppState) async {
        guard !busy, let workspace = app.database.workspace(id: job.workspaceID),
              let host = app.database.host(id: workspace.hostID) else { return }
        busy = true
        defer { busy = false }
        logID = job.id
        log = ""
        message = ""
        do {
            let result = try await connected(host, app: app) { ssh in
                try await ssh.run(RemoteCodex.logCommand(job.id), cwd: nil, timeout: 20)
            }
            guard result.succeeded else { throw Failure("读取远端记录失败") }
            let (state, code, output) = try RemoteCodex.parseLog(result.output)
            app.database.updateJobStates([job.id: (state, code)], onHostJobIDs: [job.id])
            log = output.isEmpty ? state.displayName : output
        } catch { message = error.localizedDescription }
    }
}
