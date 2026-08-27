import SwiftUI

/// 需要用户处理的任务(跨全部服务器)。
///
/// `waitingApproval` 排在最前:审批一旦没人点,`AgentRuntime` 会一直挂在
/// `CheckedContinuation` 上,表现成「AI 不动了」。
///
/// ⚠️ 但按当前架构,`waitingApproval` **只在对话页开着时存在**——
/// 离开页面 `detach()` 会把它转成 paused,冷启动 `reconcileInterruptedTasks` 也会。
/// 也就是说"任务在另一台服务器上等你确认"这个场景现在不可能出现,
/// 这一条要等 `AgentRuntime` 提升到 `AppState`(见 AGENTS.md P1)之后才会真正亮起。
/// 所以这里同时收集 `failed`:那是今天就会发生、而且原本很难被发现的情况。
@MainActor
func tasksNeedingAttention(in db: AppDatabase) -> [TaskRecord] {
    db.tasks
        .filter { $0.status == .waitingApproval || $0.status == .failed }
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

/// 服务器详情页里用的任务行:不带位置。
/// 那一页本身就属于某台机器的某个工作区分组,再写一遍是噪音。
struct TaskRowView: View {
    @EnvironmentObject private var db: AppDatabase
    let task: TaskRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(task.title.isEmpty ? "新对话" : task.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
            HStack(spacing: 8) {
                StatusBadge(status: task.status)
                RunningJobsBadge(taskID: task.id)
                Spacer()
                Text(task.updatedAt.formatted(.relative(presentation: .named)))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 跨服务器场景用的任务行:带位置。
/// 任务页和服务器页顶部的「需要你处理」共用这一个,两处显示保持一致。
struct TaskLocationRowView: View {
    @EnvironmentObject private var db: AppDatabase
    let task: TaskRecord
    var showsTime: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(task.title.isEmpty ? "新对话" : task.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
            HStack(spacing: 8) {
                StatusBadge(status: task.status)
                RunningJobsBadge(taskID: task.id)
                Text(taskLocationText(task, in: db))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    // 尾部截断,不是头部。这里是「服务器名 · 工作区名」,
                    // 服务器名在前且最需要辨认;头部截断会把它切成「…me Mac mini」。
                    // (工作区路径那种才该头部截断——那种是尾巴更重要。)
                    .truncationMode(.tail)
                    .layoutPriority(1)
                if showsTime {
                    Spacer(minLength: 4)
                    Text(task.updatedAt.formatted(.relative(presentation: .named)))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 2)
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
