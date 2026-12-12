import Foundation
import Combine

/// 任务运行时托管:按 taskID 持有任务控制器(`TaskChatViewModel`),让任务脱离页面存活。
///
/// 改造前 `AgentRuntime` 绑在页面上,页面一关就 `detach()`——任务停、审批丢,
/// 「任务在另一台服务器上等你确认」这个场景根本不可能出现,也没法同时推进两个任务。
/// 见 docs/CONTROL_PLANE.md §2。
///
/// 回收规则只有一条:**没有页面挂着,且空闲(不在跑、没有待批审批)**。
/// - 页面关了但任务在跑 → 继续跑,跑完(`onRunFinished`)再看要不要回收;
/// - 任务在等审批 → 留着,任务页角标与排序会把它顶到最前,点进去审批卡片还在;
/// - 任务 / 工作区 / 主机被删 → 立刻强制停并回收。
///
/// ⚠️ 视图仍然必须用 `@ObservedObject` 持有控制器(硬约束 5),hub 只负责生命周期,
/// 不要把控制器当普通参数往子视图里传。
@MainActor
final class TaskRunHub {
    private unowned let appState: AppState
    private var controllers: [UUID: TaskChatViewModel] = [:]
    /// 每个任务当前有几个页面挂着。Mac 上同一任务理论上只开一个窗格,计数是防御性的。
    private var attachments: [UUID: Int] = [:]
    private var runningObservers: [UUID: AnyCancellable] = [:]
    private var tasksObserver: AnyCancellable?
    /// 有任务在跑时向系统多要一点后台时间(iOS ~30 秒),到点把还在跑的任务暂停。
    /// 不声明后台模式(硬约束 5b)。macOS 上是空操作。
    private var backgroundTask: PlatformBackgroundTask?

    init(appState: AppState) {
        self.appState = appState
        // 任务被删(含删工作区 / 删主机的级联)时,把它的控制器强制停掉。
        tasksObserver = appState.database.$tasks
            .receive(on: DispatchQueue.main)
            .sink { [weak self] tasks in
                MainActor.assumeIsolated {
                    self?.dropControllers(notIn: Set(tasks.map(\.id)))
                }
            }
    }

    // MARK: - 页面挂接

    /// 页面出现时调用:取已有控制器,没有就建一个,并记一次挂接。
    func attach(task: TaskRecord) -> TaskChatViewModel? {
        let controller = controllers[task.id] ?? makeController(for: task)
        guard let controller else { return nil }
        attachments[task.id, default: 0] += 1
        // 用户已经打开了这个任务,通知中心里关于它的那条没用了。
        appState.notifier.clear(taskID: task.id)
        return controller
    }

    /// 页面消失时调用。空闲就回收,在跑 / 等审批就留着。
    func release(taskID: UUID) {
        let remaining = max(0, (attachments[taskID] ?? 0) - 1)
        attachments[taskID] = remaining == 0 ? nil : remaining
        evictIfIdle(taskID)
    }

    // MARK: - 查询

    /// 当前被托管(有页面挂着或仍在跑)的任务。
    var liveTaskIDs: Set<UUID> { Set(controllers.keys) }

    /// 某个任务正在等批准的工具名(给总管说「在等你批什么」,只用来换算动作类别)。
    func pendingApprovalTool(taskID: UUID) -> String? {
        controllers[taskID]?.pendingApproval?.toolName
    }

    /// 正在跑或等审批的任务数。
    var busyCount: Int { controllers.values.filter(\.isBusy).count }

    // MARK: - 内部

    private func makeController(for task: TaskRecord) -> TaskChatViewModel? {
        guard let controller = TaskChatViewModel(task: task, appState: appState) else { return nil }
        let taskID = task.id
        controller.onRunFinished = { [weak self] in
            // 放到下一拍:runFinished 的处理还在调用栈上,当场回收会在它中途 detach。
            Task { @MainActor in
                // 跑的时候来了信、又开着自动处理:接着交下一封,而不是回收。
                self?.deliverNextMail(taskID)
                self?.evictIfIdle(taskID)
            }
        }
        controller.onIdle = { [weak self] in
            Task { @MainActor in self?.evictIfIdle(taskID) }
        }
        controller.onAttention = { [weak self] kind, toolName in
            self?.notify(taskID, kind: kind, toolName: toolName)
        }
        runningObservers[taskID] = controller.$isRunning
            .combineLatest(controller.$pendingApproval.map { $0 != nil })
            .map { running, waiting in running && !waiting }
            .removeDuplicates()
            .sink { [weak self] _ in
                // @Published 在 willSet 时发出,读到的 isRunning 还是旧值;下一拍再统计。
                Task { @MainActor in self?.updateBackgroundTask() }
            }
        controllers[taskID] = controller
        return controller
    }

    private func evictIfIdle(_ taskID: UUID) {
        guard attachments[taskID] == nil,
              let controller = controllers[taskID],
              !controller.isBusy
        else { return }
        evict(taskID)
    }

    /// 回收:收敛状态 + 同步(`detach`),再关掉任务专属 SSH 通道。
    private func evict(_ taskID: UUID) {
        guard let controller = controllers.removeValue(forKey: taskID) else { return }
        attachments[taskID] = nil
        runningObservers[taskID] = nil
        controller.onRunFinished = nil
        controller.onAttention = nil
        controller.detach()
        let sessions = appState.sshSessions
        Task { await sessions.releaseAgentService(taskID: taskID) }
        updateBackgroundTask()
    }

    private func dropControllers(notIn existing: Set<UUID>) {
        for taskID in controllers.keys where !existing.contains(taskID) {
            evict(taskID)
        }
    }

    /// 正在占用网络推进的任务(在跑且不是停在审批上)。
    private static func isAdvancing(_ controller: TaskChatViewModel) -> Bool {
        controller.isRunning && controller.pendingApproval == nil
    }

    private func updateBackgroundTask() {
        let anyRunning = controllers.values.contains(where: Self.isAdvancing)
        if anyRunning, backgroundTask == nil {
            backgroundTask = PlatformBackgroundTask(name: "sshfox.agent") { [weak self] in
                self?.backgroundTimeExpired()
            }
        } else if !anyRunning, let task = backgroundTask {
            backgroundTask = nil
            task.end()
        }
    }

    /// 后台宽限期到了:把还在跑的任务暂停(转录已逐条落盘,回来发一条消息就能接着跑)。
    /// 等审批的不动——它不占网络,只是挂着一个 continuation,回到前台还能批。
    private func backgroundTimeExpired() {
        backgroundTask = nil
        for (taskID, controller) in controllers where Self.isAdvancing(controller) {
            controller.stop()
            notify(taskID, kind: .suspended, toolName: nil)
        }
    }

    // MARK: - 通知

    /// 发一条本机通知。正看着这个任务(且 App 在前台)时不发,判定在 `TaskNotifier.shouldDeliver`。
    /// 有信投进了某个任务的收件箱。返回是否会自动交给 AI。
    ///
    /// 收件任务开了自动处理、且没超往来轮数 / 频率上限时,空闲就立刻交,在跑就等这一轮结束
    /// (`onRunFinished` 里再取)。否则留在收件箱并发通知;用户正看着那个任务时通知不发,横幅自己会出现。
    @discardableResult
    func mailArrived(_ mail: TaskMail) -> Bool {
        let db = appState.database
        let task = db.tasks.first { $0.id == mail.toTaskID }
        if task?.mailAutoDeliver == true,
           MailAutomation.canAutoDeliver(mail, history: db.mails, now: Date()) {
            deliverNextMail(mail.toTaskID)
            return true
        }
        notify(mail.toTaskID, kind: .mail, toolName: nil)
        return false
    }

    /// 自动转交收件箱里最早一封还符合条件的信。任务没有控制器就建一个(不算页面挂接,
    /// 跑完照常回收)。在跑 / 等审批时什么都不做,本轮结束会再来。
    private func deliverNextMail(_ taskID: UUID) {
        let db = appState.database
        guard let task = db.tasks.first(where: { $0.id == taskID }), task.mailAutoDeliver == true,
              let mail = db.pendingMails(for: taskID).first(where: {
                  MailAutomation.canAutoDeliver($0, history: db.mails, now: Date())
              }),
              let controller = controllers[taskID] ?? makeController(for: task),
              !controller.isBusy
        else { return }
        controller.deliverMailToAI(mail, automatic: true)
    }

    private func notify(_ taskID: UUID, kind: TaskNoticeKind, toolName: String?) {
        let db = appState.database
        guard let task = db.tasks.first(where: { $0.id == taskID }),
              let workspace = db.workspace(id: task.workspaceID),
              let host = db.host(id: workspace.hostID)
        else { return }
        let notice = TaskNotice.make(
            taskID: taskID, kind: kind,
            taskTitle: task.notificationTitle, hostName: host.name, workspaceName: workspace.name,
            toolName: toolName
        )
        appState.notifier.post(notice, taskVisible: attachments[taskID] != nil)
    }
}

extension TaskRunHub {
    /// 主线程一次性核对并写回，确保拉取期间开始运行的任务或等待中的审批不会被覆盖。
    func checkTransfer(_ frame: ControlFrame, hostID: UUID) throws {
        let db = appState.database
        try RemoteTaskStore.validate(frame.record, expectedID: frame.id)
        guard controllers[frame.id]?.isBusy != true, controllers[frame.id]?.syncing != true else {
            throw RemoteTaskStore.StoreError.conflict("本机正在执行或同步该任务。")
        }
        if let existing = db.tasks.first(where: { $0.id == frame.id }) {
            guard !existing.status.isActive, let ws = db.workspace(id: existing.workspaceID),
                  ws.hostID == hostID, ws.remotePath == frame.record.workspacePath else {
                throw RemoteTaskStore.StoreError.conflict("本机任务正在运行或工作区不符。")
            }
            let local = db.loadTranscript(taskID: frame.id).filter { $0.role != "system" }
            let remote = frame.record.messages.filter { $0.role != "system" }
            guard remote.starts(with: local) else {
                throw RemoteTaskStore.StoreError.conflict("本机存在未同步消息，请保留两端记录并核对后再接管。")
            }
        }
    }

    func acceptSnapshot(_ record: RemoteTaskStore.Record, hostID: UUID, paired: Bool = false) throws {
        let db = appState.database
        try RemoteTaskStore.validate(record, expectedID: record.taskID)
        guard let host = db.host(id: hostID), hostID != SSHHost.localID,
              try (ControlPair.load(host: host, keychain: appState.keychain) != nil) == paired,
              paired || host.syncsTasksToServer else {
            throw RemoteTaskStore.StoreError.conflict("服务器已删除或已关闭同步。")
        }
        let existing = db.tasks.first { $0.id == record.taskID }
        let controller = controllers[record.taskID]
        guard controller?.syncing != true else {
            throw RemoteTaskStore.StoreError.conflict("本机任务正在同步，请稍后刷新再试。")
        }
        guard controller?.isBusy != true, existing?.status.isActive != true else {
            throw RemoteTaskStore.StoreError.conflict("本机任务正在运行或等待审批，请结束后再接续。")
        }
        let workspace: Workspace
        if let existing {
            guard let current = db.workspace(id: existing.workspaceID),
                  current.hostID == hostID, current.remotePath == record.workspacePath else {
                throw RemoteTaskStore.StoreError.conflict("同编号的本机任务属于其他主机或工作区，已拒绝合并。")
            }
            workspace = current
        } else {
            workspace = db.workspaces.first { $0.hostID == hostID && $0.remotePath == record.workspacePath }
                ?? Workspace(hostID: hostID, name: record.workspaceName, remotePath: record.workspacePath)
        }
        let local = db.loadTranscript(taskID: record.taskID)
        let merged = RemoteTaskStore.mergeTranscripts(local: local, remote: record.messages)
        var task = existing ?? TaskRecord(id: record.taskID, workspaceID: workspace.id, title: record.title)
        if task.title.isEmpty { task.title = record.title }
        task.tokensIn = max(task.tokensIn ?? 0, record.tokensIn ?? 0)
        task.tokensOut = max(task.tokensOut ?? 0, record.tokensOut ?? 0)
        task.parentTaskID = task.parentTaskID ?? record.parentTaskID
        task.status = .paused
        if db.workspace(id: workspace.id) == nil { db.upsertWorkspace(workspace) }
        db.saveTranscript(merged, taskID: record.taskID)
        db.upsertTask(task)
        controller?.reloadSnapshot(task: task, messages: merged)
    }

    func uploadSnapshot(taskID: UUID, hostID: UUID) async throws {
        guard let vm = controllers[taskID], !vm.isBusy, vm.host.id == hostID,
              appState.database.tasks.contains(where: { $0.id == taskID }) else {
            throw RemoteTaskStore.StoreError.conflict("任务正在运行或已关闭。请在任务结束后上传。")
        }
        try await vm.uploadSnapshot()
    }
}
