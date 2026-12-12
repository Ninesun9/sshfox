import SwiftUI

/// 需要用户处理的任务(跨全部服务器)。
///
/// `waitingApproval` 排在最前:审批一旦没人点,`AgentRuntime` 会一直挂在
/// `CheckedContinuation` 上,表现成「AI 不动了」。
///
/// 任务控制器由 `TaskRunHub` 托管之后,离开对话页不再把 `waitingApproval` 清成 paused,
/// 「任务在另一台服务器上等你确认」这个场景真实存在了,这里排第一位就是为它。
/// 冷启动时 `reconcileInterruptedTasks` 仍会把它回收(runtime 不跨进程存活)。
/// 同时收集 `failed`:已经跑完但失败、原本很难被发现的情况。
@MainActor
func tasksNeedingAttention(in db: AppDatabase) -> [TaskRecord] {
    // 收件箱里有信等转交的也算:不点「交给 AI」它就永远躺着(收信不会自动开跑)。
    let withMail = Set(db.mails.filter(\.isPending).map(\.toTaskID))
    return db.tasks
        .filter { $0.status == .waitingApproval || $0.status == .failed || withMail.contains($0.id) }
        .sorted { lhs, rhs in
            if lhs.status != rhs.status { return lhs.status == .waitingApproval }
            return lhs.updatedAt > rhs.updatedAt
        }
}

/// 任务在哪台机器的哪个工作区。跨服务器的列表里必须说清楚,
/// 否则两个都叫「新对话」的任务根本分不出是哪个项目的。
@MainActor
func taskLocationText(_ task: TaskRecord, in db: AppDatabase) -> String {
    guard let workspace = db.workspace(id: task.workspaceID) else { return "工作区已删除" }
    let hostName = db.host(id: workspace.hostID)?.name ?? "未知服务器"
    return "\(hostName) · \(workspace.name)"
}

// MARK: - 行

/// 任务列表的头像。复用聊天气泡同一个"sparkles"符号,颜色跟着状态走——
/// 让任务列表和对话页读起来是同一套视觉语言,而不是两个各自设计的界面。
private struct TaskAvatar: View {
    let status: TaskStatus

    var body: some View {
        Circle()
            .fill(status.color.opacity(0.16))
            .frame(width: 38, height: 38)
            .overlay {
                Image(systemName: "sparkles")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(status.color)
            }
    }
}

/// 最后一句消息预览,微信/Telegram 会话列表里名字下面那一行。
///
/// 直接在 `body` 里同步读——转录是磁盘上的小 JSON 文件,本地读取,不是网络请求,
/// 这一点和同一行里 `StatusBadge`/`RunningJobsBadge` 已经在做的事(同步查
/// `AppDatabase` 的内存状态)是同一类操作,没有理由单独为它发明一套异步加载。
private struct LastMessagePreview: View {
    @EnvironmentObject private var db: AppDatabase
    let task: TaskRecord

    var body: some View {
        if let preview = ChatLayout.lastMessagePreview(db.loadTranscript(taskID: task.id)) {
            Text(preview)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }
}

/// 服务器详情页里用的任务行:不带位置。
/// 那一页本身就属于某台机器的某个工作区分组,再写一遍是噪音。
struct TaskRowView: View {
    let task: TaskRecord

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            TaskAvatar(status: task.status)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(task.title.isEmpty ? "新对话" : task.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(task.updatedAt.formatted(.relative(presentation: .named).locale(.app)))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                LastMessagePreview(task: task)
                HStack(spacing: 8) {
                    StatusBadge(status: task.status)
                    RunningJobsBadge(taskID: task.id)
                }
            }
        }
        .padding(.vertical, 3)
    }
}

/// 跨服务器场景用的任务行:带位置。
/// 目前只有任务页这一个调用点(服务器页顶部曾经的「需要你处理」重复了同一份数据,
/// 已撤掉——角标已经是够用的信号,见 `RootTabView`)。
struct TaskLocationRowView: View {
    @EnvironmentObject private var db: AppDatabase
    let task: TaskRecord

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            TaskAvatar(status: task.status)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(task.title.isEmpty ? "新对话" : task.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(task.updatedAt.formatted(.relative(presentation: .named).locale(.app)))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                LastMessagePreview(task: task)
                HStack(spacing: 8) {
                    StatusBadge(status: task.status)
                    RunningJobsBadge(taskID: task.id)
                    PendingMailBadge(taskID: task.id)
                    Text(taskLocationText(task, in: db))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        // 尾部截断,不是头部。这里是「服务器名 · 工作区名」,
                        // 服务器名在前且最需要辨认;头部截断会把它切成「…me Mac mini」。
                        // (工作区路径那种才该头部截断——那种是尾巴更重要。)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                }
            }
        }
        .padding(.vertical, 3)
    }
}

/// 任务行上的收件箱标记:有几封信等你决定是否交给 AI。
private struct PendingMailBadge: View {
    @EnvironmentObject private var db: AppDatabase
    let taskID: UUID

    var body: some View {
        let count = db.pendingMails(for: taskID).count
        if count > 0 {
            Label("\(count)", systemImage: "envelope.fill")
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .labelStyle(.titleAndIcon)
                .accessibilityLabel("\(count) 封邮件待处理")
        }
    }
}

/// 任务行上的后台 Job 标记。
///
/// 显示的是**本地登记的最后已知状态**,不查服务器——任务列表必须保持零网络。
/// 所以这里只回答"我起过、上次看还在跑",要确认现在到底如何,
/// 去服务器详情页点一下「刷新状态」。失败过的也标出来:
/// Job 跑挂了原本除了翻对话没有别的地方能看见。
private struct RunningJobsBadge: View {
    @EnvironmentObject private var db: AppDatabase
    let taskID: UUID

    var body: some View {
        let jobs = db.jobs(taskID: taskID)
        let running = jobs.filter { $0.state.isActive }.count
        let failed = jobs.filter(\.didFail).count

        HStack(spacing: 6) {
            if running > 0 {
                Label("\(running) 个后台任务", systemImage: "circle.dotted")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.blue)
            }
            if failed > 0 {
                Label("\(failed) 个失败", systemImage: "xmark.circle")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.red)
            }
        }
    }
}
