import Foundation
import Combine
import UserNotifications

/// 本地数据库:主机、工作区、任务、模型配置 + 每个任务的完整对话转录。
/// 全部落在 App 沙盒内的 JSON 文件里,符合"本地优先、无自建后端"的原则。
///
/// 凭据不在这里:Keychain 只由本类在**删除**时联动清理,读写仍走 AppState。
@MainActor
final class AppDatabase: ObservableObject {
    @Published private(set) var resources: [UUID: ResourceProfile] = [:]
    @Published private(set) var sampling: Set<UUID> = []

    func saveResource(_ profile: ResourceProfile, id: UUID) {
        guard host(id: id) != nil else { return }
        resources[id] = profile
        persist(resources, to: "resources.json")
    }

    private func removeResource(_ id: UUID) {
        RenewalNotice.cancel(id)
        if resources.removeValue(forKey: id) != nil { persist(resources, to: "resources.json") }
    }

    func sampleCapacity(_ id: UUID, app: AppState) async {
        guard let target = host(id: id), sampling.insert(id).inserted else { return }
        defer { sampling.remove(id) }
        let path = resources[id]?.directory ?? "/"
        var sample: CapacitySample?
        if let secret = app.hostSecret(for: target), !Task.isCancelled {
            // 独立短连接，超时不会掐断同一主机上的终端、监控或任务。
            let lane = UUID()
            let service = await app.sshSessions.agentService(for: target, secret: secret, taskID: lane)
            if let result = try? await service.run(CapacitySample.command(path: path), cwd: nil, timeout: 15),
               result.succeeded { sample = CapacitySample.parse(result.output) }
            await app.sshSessions.releaseAgentService(taskID: lane)
        }
        var profile = resources[id] ?? ResourceProfile()
        guard !Task.isCancelled, let current = host(id: id), current.sameResourceTarget(target),
              current.trustedPublicKeys == target.trustedPublicKeys, profile.directory == path else { return }
        if let sample { profile.sample = sample }
        profile.failed = sample == nil
        saveResource(profile, id: id)
    }

    @Published private(set) var hosts: [SSHHost] = []
    @Published private(set) var workspaces: [Workspace] = []
    @Published private(set) var tasks: [TaskRecord] = []
    @Published private(set) var modelConfigs: [ModelConfiguration] = []
    @Published private(set) var localSkills: [LocalSkill] = []
    /// 远端后台 Job 的本地登记。新增文件,老用户读不到就是空数组,不涉及迁移。
    @Published private(set) var jobs: [JobRecord] = []
    /// 每台主机最后一次采集到的运行态(「运行中」看板用)。**最后已知**,不是实时的。
    @Published private(set) var probes: [UUID: ProbeSnapshot] = [:]
    /// 任务间邮件(`mail.json`)。新增文件,老用户读不到就是空数组。
    @Published private(set) var mails: [TaskMail] = [] {
        didSet { pendingIndex = nil }
    }
    private var pendingIndex: [UUID: [TaskMail]]?
    /// 总管的设置与用量(`coordinator.json`)。
    @Published private(set) var coordinator = CoordinatorState()

    /// 有数据文件损坏并被隔离时的提示文案(设置页展示,避免用户以为数据凭空消失)。
    @Published private(set) var storageWarning: String?

    /// TOFU 捕获主机公钥失败时的提示(按 hostID)。连接可用但未启用指纹强校验。
    @Published private(set) var hostKeyWarnings: [UUID: String] = [:]

    private let keychain: KeychainStore

    init(keychain: KeychainStore) {
        self.keychain = keychain
        JSONStore.migrateIfNeeded()

        var corrupted: [String] = []
        hosts = Self.loadOrWarn([SSHHost].self, "hosts.json", label: "主机", into: &corrupted) ?? []
        workspaces = Self.loadOrWarn(
            [Workspace].self, "workspaces.json", label: "工作区", into: &corrupted
        ) ?? []
        tasks = Self.loadOrWarn([TaskRecord].self, "tasks.json", label: "任务", into: &corrupted) ?? []
        modelConfigs = Self.loadOrWarn(
            [ModelConfiguration].self, "models.json", label: "模型配置", into: &corrupted
        ) ?? []
        localSkills = Self.loadOrWarn(
            [LocalSkill].self, "skills.json", label: "本机 Skills", into: &corrupted
        ) ?? []
        jobs = Self.loadOrWarn(
            [JobRecord].self, "jobs.json", label: "后台任务", into: &corrupted
        ) ?? []
        mails = Self.loadOrWarn([TaskMail].self, "mail.json", label: "任务邮件", into: &corrupted) ?? []
        coordinator = Self.loadOrWarn(
            CoordinatorState.self, "coordinator.json", label: "总管设置", into: &corrupted
        ) ?? CoordinatorState()
        // 快照只是缓存,坏了重采一次就有,不进 storageWarning 去吓用户。
        if case .value(let stored) = JSONStore.loadResult([HostProbeRecord].self, from: "probes.json") {
            probes = Dictionary(stored.map { ($0.hostID, $0.snapshot) }, uniquingKeysWith: { $1 })
        }

        resources = Self.loadOrWarn([UUID: ResourceProfile].self, "resources.json", label: "资源与续费", into: &corrupted) ?? [:]
        if !corrupted.isEmpty {
            storageWarning = "以下数据无法读取,系统已尝试隔离原文件并禁止覆盖未成功隔离的数据:"
                + corrupted.joined(separator: "、")
                + "。隔离的备份位于本机 sshfox-db 数据目录，文件名含 .corrupt-。"
        }

        seedBuiltinSkillsIfNeeded()
        reconcileInterruptedTasks()
    }

    // MARK: - 内置 Skill 播种

    /// 已播种过的内置 skill id。
    ///
    /// 用「播种记录」而不是「库里有没有」来判断:用户删掉内置 skill 是一个明确的决定,
    /// 下次启动不能又给他装回来。
    private static let seededBuiltinKey = "sshfox.seededBuiltinSkills"

    /// 首次启动时把内置 skill 装进本机库。
    ///
    /// 只装一次,之后完全交给用户:改了不会被覆盖,删了不会被复活。
    /// 代价是 App 升级后内置 skill 的正文更新不会自动生效——这是刻意的取舍,
    /// 用户编辑过的内容比我们的新版本更重要。真要推更新时再引入版本号。
    private func seedBuiltinSkillsIfNeeded() {
        let defaults = UserDefaults.standard
        var seeded = Set(defaults.stringArray(forKey: Self.seededBuiltinKey) ?? [])
        var changed = false

        for skill in BuiltinSkills.loadAll() {
            let key = skill.id.uuidString
            guard !seeded.contains(key) else { continue }
            seeded.insert(key)
            changed = true
            // 极端情况:用户自己造了一个同 id 的 skill。以用户的为准。
            guard !localSkills.contains(where: { $0.id == skill.id }) else { continue }
            localSkills.append(skill)
        }

        guard changed else { return }
        if persist(localSkills, to: "skills.json") {
            defaults.set(Array(seeded), forKey: Self.seededBuiltinKey)
        }
    }

    /// 解码失败时不会返回空数组冒充"没有数据",而是记入警告,让上层知道这次加载不可信。
    private static func loadOrWarn<T: Codable>(
        _ type: T.Type, _ filename: String, label: String, into corrupted: inout [String]
    ) -> T? {
        switch JSONStore.loadResult(type, from: filename) {
        case .value(let value):
            return value
        case .missing:
            return nil
        case .corrupted:
            corrupted.append(label)
            return nil
        }
    }

    /// App 被杀 / 崩溃后,任务状态可能停留在"执行中"或"等待确认"。
    /// AgentRuntime 不会跨启动存活,启动时统一回收为"暂停",用户可以继续发消息推进。
    private func reconcileInterruptedTasks() {
        var changed = false
        for index in tasks.indices where tasks[index].status.isActive {
            tasks[index].status = .paused
            changed = true
        }
        if changed {
            persist(tasks, to: "tasks.json")
        }
    }

    private func warnStorage(_ message: String) {
        if storageWarning?.contains(message) == true { return }
        storageWarning = [storageWarning, message].compactMap { $0 }.joined(separator: "\n")
    }

    @discardableResult
    private func persist<T: Codable>(_ value: T, to file: String) -> Bool {
        guard JSONStore.save(value, to: file) else {
            warnStorage("本机数据保存失败，部分更改可能丢失。请检查可用空间和数据目录权限。")
            return false
        }
        return true
    }

    func dismissStorageWarning() {
        storageWarning = nil
    }

    // MARK: - Hosts

    /// 能建工作区、跑 AI 任务的主机。Mac 上「本机」排第一(它不在 `hosts` 里,见 `SSHHost.local`)。
    /// 新建任务、看板、总管、任务邮件的收件人用它;服务器管理、备份、文件面板仍只用 `hosts`。
    var agentHosts: [SSHHost] {
        #if os(macOS)
        return [.local] + hosts
        #else
        return hosts
        #endif
    }

    func upsertHost(_ host: SSHHost) {
        // 本机是虚拟的,写进 hosts.json 就会在服务器列表里多出一台「本机」,而且删不掉对应的真身。
        guard !host.isLocal else { return }
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) {
            if !hosts[idx].sameResourceTarget(host) { removeResource(host.id) }
            else if hosts[idx].trustedPublicKeys != host.trustedPublicKeys, var profile = resources[host.id] {
                profile.sample = nil
                profile.failed = nil
                saveResource(profile, id: host.id)
            }
            hosts[idx] = host
        } else {
            hosts.append(host)
        }
        persist(hosts, to: "hosts.json")
    }

    /// 删除主机会连带删除其工作区、任务转录,以及 Keychain 里的登录凭据。
    func deleteHost(_ host: SSHHost) {
        guard !host.isLocal else { return }
        ControlPair.revoke(hostID: host.id, keychain: keychain)
        removeResource(host.id)
        hosts.removeAll { $0.id == host.id }
        let orphaned = workspaces.filter { $0.hostID == host.id }
        for ws in orphaned { deleteWorkspace(ws) }
        keychain.delete(key: SecretKey.host(host.id))
        persist(hosts, to: "hosts.json")
        if probes.removeValue(forKey: host.id) != nil { saveProbes() }
    }

    /// 某台主机下挂了多少工作区与任务。删除确认框要把后果说成具体数字(同硬约束 4g)。
    func dependents(ofHostID hostID: UUID) -> (workspaces: Int, tasks: Int) {
        let ids = Set(workspaces.filter { $0.hostID == hostID }.map(\.id))
        return (ids.count, tasks.filter { ids.contains($0.workspaceID) }.count)
    }

    func host(id: UUID?) -> SSHHost? {
        #if os(macOS)
        if id == SSHHost.localID { return .local }
        #endif
        return hosts.first { $0.id == id }
    }

    /// TOFU:记录首次连接捕获的**全部**主机公钥与指纹。
    ///
    /// 只存一把 key 有个隐蔽的坑:握手协商用的算法未必是我们存下的那一种,
    /// 下次连接就会因为"公钥不匹配"误报主机身份变化。所以这里把远端提供的
    /// ed25519 / ecdsa / rsa 公钥全部记录并全部信任。
    func recordHostKeys(hostID: UUID, keys: [HostKeyUtil.ParsedKey]) {
        guard !keys.isEmpty, var host = hosts.first(where: { $0.id == hostID }) else { return }
        host.hostPublicKeys = keys.map(\.normalizedLine)
        host.hostKeyFingerprints = keys.map { "\($0.keyType) \($0.fingerprint)" }
        // 旧字段保持同步,方便回退到上一个版本时仍可用。
        host.hostPublicKey = keys.first?.normalizedLine
        host.hostKeyFingerprint = keys.first?.fingerprint
        host.lastConnectedAt = Date()
        upsertHost(host)
        // 成功拿到公钥后清掉失败警告。
        if hostKeyWarnings[hostID] != nil {
            hostKeyWarnings[hostID] = nil
        }
    }

    /// TOFU 首次连接后读不到 host key:必须让用户看见,不能静默停留在 acceptAnything。
    func noteHostKeyCaptureFailure(hostID: UUID, message: String) {
        hostKeyWarnings[hostID] = message
    }

    func dismissHostKeyWarning(hostID: UUID) {
        hostKeyWarnings[hostID] = nil
    }

    /// 重置主机指纹(服务器重装系统等场景),下次连接重新 TOFU。
    func resetHostKey(hostID: UUID) {
        guard var host = hosts.first(where: { $0.id == hostID }) else { return }
        host.hostPublicKey = nil
        host.hostKeyFingerprint = nil
        host.hostPublicKeys = nil
        host.hostKeyFingerprints = nil
        upsertHost(host)
        hostKeyWarnings[hostID] = nil
    }

    // MARK: - Workspaces

    func upsertWorkspace(_ ws: Workspace) {
        workspaces.upsert(ws)
        persist(workspaces, to: "workspaces.json")
    }

    func deleteWorkspace(_ ws: Workspace) {
        workspaces.removeAll { $0.id == ws.id }
        let removedTaskIDs = Set(tasks.lazy.filter { $0.workspaceID == ws.id }.map(\.id))
        for id in removedTaskIDs { deleteTranscript(id) }
        tasks.removeAll { $0.workspaceID == ws.id }
        jobs.removeAll { $0.workspaceID == ws.id }
        removeMails(to: removedTaskIDs)
        persist(workspaces, to: "workspaces.json")
        persist(tasks, to: "tasks.json")
        persist(jobs, to: "jobs.json")
    }

    func workspace(id: UUID?) -> Workspace? {
        workspaces.first { $0.id == id }
    }

    // MARK: - Tasks

    /// 同一个任务即使有多封未读邮件或同时等审批，也只记一次。
    var attentionTaskIDs: Set<UUID> {
        let pending = pendingByTask
        return Set(tasks.lazy.filter {
            $0.status == .waitingApproval || $0.status == .failed || pending[$0.id] != nil
        }.map(\.id))
    }

    func sortedTasks(attention: Set<UUID>) -> [TaskRecord] {
        tasks.sorted { lhs, rhs in
            let left = attention.contains(lhs.id)
            let right = attention.contains(rhs.id)
            return left != right ? left : lhs.updatedAt > rhs.updatedAt
        }
    }

    func upsertTask(_ task: TaskRecord) {
        var task = task
        task.updatedAt = Date()
        tasks.upsert(task)
        persist(tasks, to: "tasks.json")
    }

    func deleteTask(_ task: TaskRecord) {
        tasks.removeAll { $0.id == task.id }
        removeMails(to: [task.id])
        deleteTranscript(task.id)
        persist(tasks, to: "tasks.json")
        // 只删本地登记,不去远端杀进程:删任务是整理列表,不该顺手掐掉
        // 一个可能正跑到一半的构建。要停就显式点「终止」。
        if jobs.contains(where: { $0.taskID == task.id }) {
            jobs.removeAll { $0.taskID == task.id }
            persist(jobs, to: "jobs.json")
        }
    }

    /// 以数据库里的**最新**记录为底,只改调用方关心的字段。
    ///
    /// 手里攥着任务副本的一方(典型是 `TaskChatViewModel`)不能整条 `upsertTask` 回来:
    /// 副本是打开页面时拷的,其余字段早就可能过期,整条写回会把别处的修改盖掉——
    /// 曾经每轮模型请求结束记 token 时,都会把任务状态打回打开页面那一刻的值。
    /// 任务已被删除时什么也不做,不会把它凭空复活。
    func updateTask(_ taskID: UUID, _ change: (inout TaskRecord) -> Void) {
        guard var task = tasks.first(where: { $0.id == taskID }) else { return }
        change(&task)
        upsertTask(task)
    }

    // MARK: - 任务间邮件

    /// 任务列表、角标和总管共享收件箱索引。邮件变更后首次查询才重建。
    private var pendingByTask: [UUID: [TaskMail]] {
        if let pendingIndex { return pendingIndex }
        let grouped = Dictionary(grouping: mails.lazy.filter(\.isPending), by: \.toTaskID)
            .mapValues { $0.sorted { $0.sentAt < $1.sentAt } }
        pendingIndex = grouped
        return grouped
    }

    /// 旧信在前，按到达顺序转交。
    func pendingMails(for taskID: UUID) -> [TaskMail] {
        pendingByTask[taskID] ?? []
    }

    func mail(id: UUID) -> TaskMail? {
        mails.first { $0.id == id }
    }

    func deliverMail(_ mail: TaskMail) {
        mails.append(mail)
        persist(mails, to: "mail.json")
    }

    /// 交给 AI(`dismissed == false`)或忽略。`automatic`:自动转交,没经过用户的手。
    func markMailHandled(_ id: UUID, dismissed: Bool, automatic: Bool = false) {
        guard let index = mails.firstIndex(where: { $0.id == id }), mails[index].isPending else { return }
        var mail = mails[index]
        mail.handledAt = Date()
        mail.dismissed = dismissed
        if automatic { mail.autoDelivered = true }
        mails[index] = mail
        persist(mails, to: "mail.json")
    }

    /// 收件任务没了,信跟着删。**发出去**的信不删:它属于收件方,发信任务删了对方照样要看。
    private func removeMails(to taskIDs: Set<UUID>) {
        guard mails.contains(where: { taskIDs.contains($0.toTaskID) }) else { return }
        mails.removeAll { taskIDs.contains($0.toTaskID) }
        persist(mails, to: "mail.json")
    }

    // MARK: - 总管

    func updateCoordinator(_ change: (inout CoordinatorState) -> Void) {
        change(&coordinator)
        persist(coordinator, to: "coordinator.json")
    }

    /// 总管实际用的模型:选过且还在就用它,否则跟随默认模型。
    var coordinatorModelConfig: ModelConfiguration? {
        if let id = coordinator.modelConfigID, let config = modelConfigs.first(where: { $0.id == id }) {
            return config
        }
        return defaultModelConfig
    }

    // MARK: - Transcripts(任务对话转录,断线/杀进程后可恢复)

    private func deleteTranscript(_ id: UUID) {
        if !JSONStore.delete(filename: "transcript-\(id.uuidString).json") {
            warnStorage("部分对话文件未能删除，请检查本机数据目录权限。")
        }
    }

    func loadTranscript(taskID: UUID) -> [ProviderMessage] {
        switch JSONStore.loadResult([ProviderMessage].self, from: "transcript-\(taskID.uuidString).json") {
        case .value(let messages): return messages
        case .missing: return []
        case .corrupted(let backup):
            warnStorage(backup == nil ? "对话记录无法读取，原件已禁止覆盖。" : "对话记录无法解码，原件已隔离到本机数据目录。")
            return []
        }
    }

    func saveTranscript(_ messages: [ProviderMessage], taskID: UUID) {
        persist(messages, to: "transcript-\(taskID.uuidString).json")
    }

    // MARK: - 后台 Job

    /// 远端启动前必须先持久化编号。失败时不发布不存在的作业。
    func reserveJob(_ job: JobRecord) -> Bool {
        guard !jobs.contains(where: { $0.id == job.id }) else { return false }
        let next = jobs + [job]
        guard persist(next, to: "jobs.json") else { return false }
        jobs = next
        return true
    }

    /// 登记一个刚启动的 Job。
    func recordJob(_ job: JobRecord) {
        jobs.upsert(job)
        persist(jobs, to: "jobs.json")
    }

    /// 用一次远端查询的结果批量更新状态。
    ///
    /// 查询回来没提到的 Job 说明远端目录已经没了(日志被清理、机器重装),
    /// 标成 `.gone` 而不是留在「运行中」——那会是个谎。
    func updateJobStates(_ states: [String: (state: JobState, exitCode: Int?)], onHostJobIDs: Set<String>) {
        guard !onHostJobIDs.isEmpty else { return }
        // 一次快照只发布一次，避免每条作业更新反复通知所有窗口。
        var next = jobs
        var changed = false
        let now = Date()
        for index in next.indices where onHostJobIDs.contains(next[index].id) {
            let resolved = states[next[index].id]
            next[index].state = resolved?.state ?? .gone
            next[index].exitCode = resolved?.exitCode
            next[index].checkedAt = now
            changed = true
        }
        if changed {
            jobs = next
            persist(next, to: "jobs.json")
        }
    }

    // MARK: - 运行态快照

    /// 记下一次采集结果,并顺手把这台主机上已登记 Job 的状态更新掉(同一份数据,不必再查一次)。
    ///
    /// ⚠️ 只有**完整**的快照才能把「没提到的 Job」判成 `.gone`:输出被截断时,
    /// 没提到只说明没读到,不说明不存在。
    func recordProbe(_ snapshot: ProbeSnapshot, hostID: UUID) {
        probes[hostID] = snapshot
        saveProbes()

        let states = Dictionary(
            snapshot.jobs.map { ($0.id, (state: $0.state, exitCode: $0.exitCode)) },
            uniquingKeysWith: { $1 }
        )
        let scope = Self.probeJobScope(snapshot, onHost: Set(jobs(hostID: hostID).map(\.id)))
        if !scope.isEmpty {
            updateJobStates(states, onHostJobIDs: scope)
        }
    }

    /// 这次快照有资格更新哪些 Job 的状态。不完整的快照只能更新它提到的那些,
    /// 不能把没读到的判成「记录已清理」。
    nonisolated static func probeJobScope(_ snapshot: ProbeSnapshot, onHost: Set<String>) -> Set<String> {
        snapshot.complete ? onHost : onHost.intersection(snapshot.jobs.map(\.id))
    }

    private func saveProbes() {
        let records = probes.map { HostProbeRecord(hostID: $0.key, snapshot: $0.value) }
            .sorted { $0.hostID.uuidString < $1.hostID.uuidString }
        persist(records, to: "probes.json")
    }

    func deleteJob(_ job: JobRecord) {
        jobs.removeAll { $0.id == job.id }
        persist(jobs, to: "jobs.json")
    }

    func jobs(taskID: UUID) -> [JobRecord] {
        jobs.filter { $0.taskID == taskID }.sorted { $0.startedAt > $1.startedAt }
    }

    /// 某台服务器上的全部 Job(经 workspace 归属)。
    func jobs(hostID: UUID) -> [JobRecord] {
        let ids = Set(workspaces.filter { $0.hostID == hostID }.map(\.id))
        return jobs.filter { ids.contains($0.workspaceID) }
            .sorted { $0.startedAt > $1.startedAt }
    }

    // MARK: - Model Configurations

    func upsertModelConfig(_ config: ModelConfiguration) {
        var config = config
        if let idx = modelConfigs.firstIndex(where: { $0.id == config.id }) {
            modelConfigs[idx] = config
        } else {
            if modelConfigs.isEmpty { config.isDefault = true }
            modelConfigs.append(config)
        }
        if config.isDefault {
            for i in modelConfigs.indices where modelConfigs[i].id != config.id {
                modelConfigs[i].isDefault = false
            }
        } else if !modelConfigs.contains(where: { $0.isDefault }) {
            // 用户把当前默认模型的「设为默认」关掉了。不补一个的话,
            // `defaultModelConfig` 会回落到列表第一个——往往正是刚关掉的那个,
            // 用户以为换了模型,实际还在用旧的。优先交给另一个配置。
            let fallback = modelConfigs.firstIndex(where: { $0.id != config.id })
                ?? modelConfigs.firstIndex(where: { $0.id == config.id })
            if let fallback { modelConfigs[fallback].isDefault = true }
        }
        persist(modelConfigs, to: "models.json")
    }

    /// 删除模型配置会一并清掉 Keychain 里的 API Key。
    func deleteModelConfig(_ config: ModelConfiguration) {
        modelConfigs.removeAll { $0.id == config.id }
        keychain.delete(key: SecretKey.model(config.id))
        if modelConfigs.first(where: { $0.isDefault }) == nil, !modelConfigs.isEmpty {
            modelConfigs[0].isDefault = true
        }
        persist(modelConfigs, to: "models.json")
    }

    var defaultModelConfig: ModelConfiguration? {
        modelConfigs.first { $0.isDefault } ?? modelConfigs.first
    }

    // MARK: - Local Skills

    func upsertLocalSkill(_ skill: LocalSkill) {
        var skill = skill
        skill.updatedAt = Date()
        localSkills.upsert(skill)
        persist(localSkills, to: "skills.json")
    }

    func deleteLocalSkill(_ skill: LocalSkill) {
        localSkills.removeAll { $0.id == skill.id }
        persist(localSkills, to: "skills.json")
    }
}

private extension Array where Element: Identifiable {
    mutating func upsert(_ item: Element) {
        if let index = firstIndex(where: { $0.id == item.id }) {
            self[index] = item
        } else {
            append(item)
        }
    }
}
