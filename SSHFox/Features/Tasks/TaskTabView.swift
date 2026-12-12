import SwiftUI

/// 第二页:任务。跨全部服务器的平铺列表,也是新建任务的唯一入口。
///
/// ## 为什么需要它
///
/// 服务器页回答的是「我的机器怎么样 / 我要在哪台机器上开工」,
/// 任务页回答「我手上有什么在进行中」。这是两个不同的问题。
/// 只有服务器页的时候,回到昨天那个任务要走
/// 服务器 → 想起是哪台机器 → 进去 → 滚到对应工作区 → 点任务,
/// 中间还夹着一道记忆题:不记得是哪台机器就得一台台翻。
///
/// ## 创建入口从服务器页搬了过来
///
/// 曾经的规则是「只能看和进,不能建」,新建只有服务器详情页工作区分组上的
/// 「＋ 新任务」一个入口——理由是工作区必须由按钮所在位置决定,脱离那个上下文
/// 就得先让用户选工作区。但这也正是问题本身:入口在服务器页、落点在任务页,
/// 标签栏却不会跟着切换,跳转感觉像走错了地方。
///
/// 现在反过来,把"位置决定工作区"换成"向导里现选"——右上角「＋」打开一个
/// 类似「加好友」的向导(见 `NewTaskFlowView`):选服务器 → 选/建工作区 → 直接
/// 落地对话。单入口原则没有变,服务器详情页那个「＋新任务」按钮已经撤掉,
/// 避免两个入口各自维护一套创建逻辑。
struct TaskTabView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @State private var path: [UUID] = []
    @State private var showingNewTask = false

    var body: some View {
        NavigationStack(path: $path) {
            TaskListPage(showingNewTask: $showingNewTask)
                // 别的页要求打开某个任务时落在这里(目前是服务器详情页拉完远端任务)。
                // 用赋值而不是 append:请求方刚把标签栏切过来,这里应该是一条干净的
                // 「列表 → 这个任务」路径,而不是叠在用户上次浏览剩下的栈上面。
                .onChange(of: appState.pendingTaskID) { _, taskID in
                    consumePendingTask(taskID)
                }
                // 从通知冷启动时,请求可能在这一页建出来之前就到了,onChange 看不到那次变化。
                .onAppear { consumePendingTask(appState.pendingTaskID) }
                // 路由值就是 taskID。这个栈只有两层、只有一种目的地,
                // 再包一层单成员枚举没有信息量。
                .navigationDestination(for: UUID.self) { taskID in
                    // 总管借用同一条路由(固定 id),不必为它单独起一层枚举。
                    if taskID == CoordinatorState.id {
                        CoordinatorView()
                    } else if let task = db.tasks.first(where: { $0.id == taskID }) {
                        TaskChatView(task: task)
                    } else {
                        ContentUnavailableView(
                            "任务已删除",
                            systemImage: "sparkles",
                            description: Text("这个任务已经不存在了。")
                        )
                    }
                }
        }
        .sheet(isPresented: $showingNewTask) {
            NewTaskFlowView { taskID in path.append(taskID) }
        }
    }

    private func consumePendingTask(_ taskID: UUID?) {
        guard let taskID, db.tasks.contains(where: { $0.id == taskID }) else { return }
        // 已经开着就不重推一遍,否则同一个任务页会被拆掉重建。
        if path.last != taskID { path = [taskID] }
        appState.pendingTaskID = nil
    }
}

private struct TaskListPage: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @Binding var showingNewTask: Bool

    /// 「任务」看全部 AI 任务,「运行中」看各台服务器上在跑的东西(docs/CONTROL_PLANE.md §4)。
    /// 放在任务页顶部而不是新开一个底部标签:四页结构不变,也不新增第二个任务创建入口(4e)。
    enum Mode: Hashable { case tasks, running }
    @State private var mode: Mode = .tasks

    var body: some View {
        Group {
            switch mode {
            case .tasks: taskList
            case .running: RunBoardView(appState: appState)
            }
        }
        .navigationTitle(mode == .tasks ? "任务" : "运行中")
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("显示", selection: $mode) {
                    Text("任务").tag(Mode.tasks)
                    Text("运行中").tag(Mode.running)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 220)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showingNewTask = true } label: { Image(systemName: "plus") }
            }
        }
    }

    private var taskList: some View {
        List {
            if db.tasks.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("还没有任务", systemImage: "sparkles")
                    } description: {
                        Text("点右上角「＋」,选一台服务器开始。")
                    } actions: {
                        Button("新任务") { showingNewTask = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }

            if !db.tasks.isEmpty {
                Section {
                    NavigationLink(value: CoordinatorState.id) { CoordinatorRow() }
                }
            }

            ForEach(sortedTasks) { task in
                NavigationLink(value: task.id) {
                    TaskLocationRowView(task: task)
                }
            }
            .onDelete { indexSet in
                for index in indexSet { db.deleteTask(sortedTasks[index]) }
            }
        }
    }

    /// 需要处理的排最前,其余按最近更新。
    /// 「最近改过的」和「出问题的」是用户来这一页的两个理由,后者更急。
    private var sortedTasks: [TaskRecord] {
        let attention = Set(tasksNeedingAttention(in: db).map(\.id))
        return db.tasks.sorted { lhs, rhs in
            let lhsUrgent = attention.contains(lhs.id)
            let rhsUrgent = attention.contains(rhs.id)
            if lhsUrgent != rhsUrgent { return lhsUrgent }
            return lhs.updatedAt > rhs.updatedAt
        }
    }
}
