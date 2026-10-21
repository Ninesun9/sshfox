import Foundation
import Combine

/// 本地数据库:主机、工作区、任务、模型配置 + 每个任务的完整对话转录。
/// 全部落在 App 沙盒内的 JSON 文件里,符合"本地优先、无自建后端"的原则。
///
/// 凭据不在这里:Keychain 只由本类在**删除**时联动清理,读写仍走 AppState。
@MainActor
final class AppDatabase: ObservableObject {
    @Published private(set) var hosts: [SSHHost] = []
    @Published private(set) var workspaces: [Workspace] = []
    @Published private(set) var tasks: [TaskRecord] = []
    @Published private(set) var modelConfigs: [ModelConfiguration] = []
    @Published private(set) var localSkills: [LocalSkill] = []
    /// 远端后台 Job 的本地登记。新增文件,老用户读不到就是空数组,不涉及迁移。
    @Published private(set) var jobs: [JobRecord] = []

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

        if !corrupted.isEmpty {
            storageWarning = "以下数据无法读取,系统已尝试隔离原文件并禁止覆盖未成功隔离的数据:"
                + corrupted.joined(separator: "、")
                + "。成功生成的备份保存在 App 文档目录中，以 .corrupt- 命名。"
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
        defaults.set(Array(seeded), forKey: Self.seededBuiltinKey)
        JSONStore.save(localSkills, to: "skills.json")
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
            JSONStore.save(tasks, to: "tasks.json")
        }
    }

    func dismissStorageWarning() {
        storageWarning = nil
    }

    // MARK: - Hosts

    func upsertHost(_ host: SSHHost) {
        if let idx = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[idx] = host
        } else {
            hosts.append(host)
        }
        JSONStore.save(hosts, to: "hosts.json")
    }

    /// 删除主机会连带删除其工作区、任务转录,以及 Keychain 里的登录凭据。
    func deleteHost(_ host: SSHHost) {
        hosts.removeAll { $0.id == host.id }
        let orphaned = workspaces.filter { $0.hostID == host.id }
        for ws in orphaned { deleteWorkspace(ws) }
        keychain.delete(key: SecretKey.host(host.id))
        JSONStore.save(hosts, to: "hosts.json")
    }

    func host(id: UUID?) -> SSHHost? {
        hosts.first { $0.id == id }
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
        if let idx = workspaces.firstIndex(where: { $0.id == ws.id }) {
            workspaces[idx] = ws
        } else {
            workspaces.append(ws)
        }
        JSONStore.save(workspaces, to: "workspaces.json")
    }

    func deleteWorkspace(_ ws: Workspace) {
        workspaces.removeAll { $0.id == ws.id }
        for task in tasks where task.workspaceID == ws.id {
            JSONStore.delete(filename: "transcript-\(task.id.uuidString).json")
        }
        tasks.removeAll { $0.workspaceID == ws.id }
        jobs.removeAll { $0.workspaceID == ws.id }
        JSONStore.save(workspaces, to: "workspaces.json")
        JSONStore.save(tasks, to: "tasks.json")
        JSONStore.save(jobs, to: "jobs.json")
    }

    func workspace(id: UUID?) -> Workspace? {
        workspaces.first { $0.id == id }
    }

    // MARK: - Tasks

    func upsertTask(_ task: TaskRecord) {
        var task = task
        task.updatedAt = Date()
        if let idx = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[idx] = task
        } else {
            tasks.append(task)
        }
        JSONStore.save(tasks, to: "tasks.json")
    }

    func deleteTask(_ task: TaskRecord) {
        tasks.removeAll { $0.id == task.id }
        JSONStore.delete(filename: "transcript-\(task.id.uuidString).json")
        JSONStore.save(tasks, to: "tasks.json")
        // 只删本地登记,不去远端杀进程:删任务是整理列表,不该顺手掐掉
        // 一个可能正跑到一半的构建。要停就显式点「终止」。
        if jobs.contains(where: { $0.taskID == task.id }) {
            jobs.removeAll { $0.taskID == task.id }
            JSONStore.save(jobs, to: "jobs.json")
        }
    }

    func updateTaskStatus(_ taskID: UUID, status: TaskStatus) {
        updateTask(taskID) { $0.status = status }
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

    // MARK: - Transcripts(任务对话转录,断线/杀进程后可恢复)

    func loadTranscript(taskID: UUID) -> [ProviderMessage] {
        JSONStore.load([ProviderMessage].self, from: "transcript-\(taskID.uuidString).json") ?? []
    }

    func saveTranscript(_ messages: [ProviderMessage], taskID: UUID) {
        JSONStore.save(messages, to: "transcript-\(taskID.uuidString).json")
    }

    // MARK: - 后台 Job

    /// 登记一个刚启动的 Job。
    func recordJob(_ job: JobRecord) {
        if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[idx] = job
        } else {
            jobs.append(job)
        }
        JSONStore.save(jobs, to: "jobs.json")
    }

    /// 用一次远端查询的结果批量更新状态。
    ///
    /// 查询回来没提到的 Job 说明远端目录已经没了(日志被清理、机器重装),
    /// 标成 `.gone` 而不是留在「运行中」——那会是个谎。
    func updateJobStates(_ states: [String: (state: JobState, exitCode: Int?)], onHostJobIDs: Set<String>) {
        var changed = false
        let now = Date()
        for index in jobs.indices where onHostJobIDs.contains(jobs[index].id) {
            let resolved = states[jobs[index].id]
            let newState = resolved?.state ?? .gone
            let newExit = resolved?.exitCode
            if jobs[index].state != newState || jobs[index].exitCode != newExit {
                jobs[index].state = newState
                jobs[index].exitCode = newExit
                changed = true
            }
            jobs[index].checkedAt = now
            changed = true
        }
        if changed { JSONStore.save(jobs, to: "jobs.json") }
    }

    func deleteJob(_ job: JobRecord) {
        jobs.removeAll { $0.id == job.id }
        JSONStore.save(jobs, to: "jobs.json")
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
        JSONStore.save(modelConfigs, to: "models.json")
    }

    /// 删除模型配置会一并清掉 Keychain 里的 API Key。
    func deleteModelConfig(_ config: ModelConfiguration) {
        modelConfigs.removeAll { $0.id == config.id }
        keychain.delete(key: SecretKey.model(config.id))
        if modelConfigs.first(where: { $0.isDefault }) == nil, !modelConfigs.isEmpty {
            modelConfigs[0].isDefault = true
        }
        JSONStore.save(modelConfigs, to: "models.json")
    }

    var defaultModelConfig: ModelConfiguration? {
        modelConfigs.first { $0.isDefault } ?? modelConfigs.first
    }

    // MARK: - Local Skills

    func upsertLocalSkill(_ skill: LocalSkill) {
        var skill = skill
        skill.updatedAt = Date()
        if let idx = localSkills.firstIndex(where: { $0.id == skill.id }) {
            localSkills[idx] = skill
        } else {
            localSkills.append(skill)
        }
        JSONStore.save(localSkills, to: "skills.json")
    }

    func deleteLocalSkill(_ skill: LocalSkill) {
        localSkills.removeAll { $0.id == skill.id }
        JSONStore.save(localSkills, to: "skills.json")
    }

    func localSkill(id: UUID) -> LocalSkill? {
        localSkills.first { $0.id == id }
    }
}
