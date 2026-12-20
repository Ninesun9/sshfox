import Foundation
import UserNotifications

// MARK: - 通知内容(纯逻辑,可测)

/// 任务需要你的几种时刻。
enum TaskNoticeKind: String {
    /// 卡在审批上,不点就永远不动。
    case waitingApproval
    case completed
    case failed
    /// 自己停下来了(例如达到单次最大步数),发一条消息就能接着跑。
    case paused
    /// App 在后台待太久,系统给的宽限期到了,SSHFox 主动把在跑的任务暂停了。
    case suspended
    /// 别的任务写来了信,在收件箱里等你转交给 AI。
    case mail
}

/// 一条任务通知。
///
/// ⚠️ 文案里**不放命令、代码、工具输出和错误详情**:通知会出现在锁屏上,
/// 而命令行里常有 token、连接串,错误信息里常有路径和远端输出。
/// 只说「哪个任务、在哪台机器、发生了什么」,细节点进去看。
struct TaskNotice: Equatable {
    let taskID: UUID
    let kind: TaskNoticeKind
    let title: String
    let body: String

    /// 同一任务只保留最新一条:后来的通知替换先前的,不在通知中心里堆一串。
    var identifier: String { TaskNotice.identifier(for: taskID) }

    static func identifier(for taskID: UUID) -> String { "task-" + taskID.uuidString }

    static let titleLimit = 40

    static func make(
        taskID: UUID,
        kind: TaskNoticeKind,
        taskTitle: String,
        hostName: String,
        workspaceName: String,
        toolName: String? = nil
    ) -> TaskNotice {
        let trimmed = taskTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let name: String
        if trimmed.isEmpty {
            name = "未命名任务"
        } else if trimmed.count > titleLimit {
            name = String(trimmed.prefix(titleLimit)) + "…"
        } else {
            name = trimmed
        }
        let location = "\(hostName) · \(workspaceName)"

        switch kind {
        case .waitingApproval:
            return TaskNotice(
                taskID: taskID, kind: kind,
                title: "等待你确认",
                body: "\(name)\n\(location) · 需要批准:\(actionName(for: toolName))"
            )
        case .completed:
            return TaskNotice(taskID: taskID, kind: kind, title: "任务完成", body: "\(name)\n\(location)")
        case .failed:
            return TaskNotice(
                taskID: taskID, kind: kind,
                title: "任务失败",
                body: "\(name)\n\(location) · 打开查看原因"
            )
        case .paused:
            return TaskNotice(
                taskID: taskID, kind: kind,
                title: "任务已暂停",
                body: "\(name)\n\(location) · 发送一条消息可继续"
            )
        case .suspended:
            return TaskNotice(
                taskID: taskID, kind: kind,
                title: "任务已暂停",
                body: "\(name)\n\(location) · App 在后台停留过久,回到任务发送消息可继续"
            )
        case .mail:
            // 不放主题:那是另一个 AI 写的,什么都可能有(见类型注释)。
            return TaskNotice(
                taskID: taskID, kind: kind,
                title: "收到任务邮件",
                body: "\(name)\n\(location) · 别的任务写来一封信,点开决定是否交给 AI"
            )
        }
    }

    /// 需要审批的工具 → 人话。只说动作类别,不带参数(见类型注释)。
    static func actionName(for toolName: String?) -> String {
        switch toolName {
        case "run_command": return "运行命令"
        case "apply_patch": return "修改文件"
        case "create_file": return "新建文件"
        case "start_background_job": return "启动后台 Job"
        case "kill_job": return "终止后台 Job"
        case "send_mail": return "给另一个任务写信"
        default: return "执行操作"
        }
    }
}

// MARK: - 投递

/// 本机通知:任务等你确认、完成、失败、暂停,而你不在这个任务页时提醒你。
///
/// 只用 `UNUserNotificationCenter` 的本地通知,没有推送证书、不经任何服务器(「明确不做」里的
/// 推送通知说的是自建推送后端,这里不涉及)。代价是只在 App 进程还活着时有效:
/// iOS 切到后台约 30 秒后会被挂起(`TaskRunHub` 到点暂停任务并发一条 `.suspended`),
/// 之后发生的事要回到 App 才知道。远端 Job 的完成提醒是另一条通道(docs/CONTROL_PLANE.md §5)。
@MainActor
final class TaskNotifier: NSObject {
    static let enabledKey = "sshfox.taskNotifications"

    /// 用户点了通知。由 `AppState` 接到任务页(硬约束 4f:改 pendingTaskID 的同时切标签页)。
    var onOpenTask: ((UUID) -> Void)?

    /// 默认开:这是控制台改造里「需要你时叫你」的那一半,不开的话任务托管的价值少一半。
    /// 系统授权仍要用户点头,第一次发任务时才弹(见 `requestAuthorizationIfNeeded`)。
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    /// 投递判定:开着,且不是「App 在前台、用户正看着这个任务」。
    ///
    /// 「看着」用的是 `TaskRunHub` 的挂接计数。Mac 上隐藏的标签页也算挂接着——
    /// 那里有标签上的橙点,App 在前台时不再弹通知。
    nonisolated static func shouldDeliver(enabled: Bool, appActive: Bool, taskVisible: Bool) -> Bool {
        enabled && !(appActive && taskVisible)
    }

    private var center: UNUserNotificationCenter { .current() }

    /// App 启动时调用。delegate 必须在启动阶段就位,否则从通知冷启动时点击事件会丢。
    func install() {
        center.delegate = self
    }

    /// 第一次发任务时调用(那时用户一定在前台,系统弹窗才有意义)。已经问过就什么都不做。
    func requestAuthorizationIfNeeded() {
        guard Self.isEnabled else { return }
        let center = self.center
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    func post(_ notice: TaskNotice, taskVisible: Bool) {
        guard Self.shouldDeliver(
            enabled: Self.isEnabled,
            appActive: PlatformAppActivity.isActive,
            taskVisible: taskVisible
        ) else { return }
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        content.threadIdentifier = "tasks"
        content.userInfo = ["taskID": notice.taskID.uuidString]
        center.add(UNNotificationRequest(identifier: notice.identifier, content: content, trigger: nil))
    }

    /// 用户打开了任务:它的通知已经没用了,从通知中心撤掉。
    func clear(taskID: UUID) {
        let id = [TaskNotice.identifier(for: taskID)]
        center.removeDeliveredNotifications(withIdentifiers: id)
        center.removePendingNotificationRequests(withIdentifiers: id)
    }
}

extension TaskNotifier: UNUserNotificationCenterDelegate {
    /// App 在前台时也显示横幅:能走到投递这一步,说明用户此刻不在这个任务页(见 `shouldDeliver`)。
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let raw = response.notification.request.content.userInfo["taskID"] as? String
        completionHandler()
        guard let raw, let taskID = UUID(uuidString: raw) else { return }
        Task { @MainActor in self.onOpenTask?(taskID) }
    }
}

enum RenewalNotice {
    static func cancel(_ id: UUID) {
        let ids = ["renewal-" + id.uuidString]
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    static func schedule(_ profile: ResourceProfile, id: UUID) async throws {
        let center = UNUserNotificationCenter.current()
        guard let expiry = profile.expiry, let date = profile.reminder(now: Date()) else { return }
        guard try await center.requestAuthorization(options: [.alert, .sound]) else {
            throw NoticeError.denied
        }
        let content = UNMutableNotificationContent()
        content.title = "服务器续费提醒"
        content.body = "有服务器将于\(expiry.formatted(date: .abbreviated, time: .omitted))到期，请在资源中心核对。"
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSinceNow), repeats: false)
        try await center.add(UNNotificationRequest(identifier: "renewal-" + id.uuidString, content: content, trigger: trigger))
    }

    enum NoticeError: Error { case denied }
}
