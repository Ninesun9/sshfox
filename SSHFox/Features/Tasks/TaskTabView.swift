import SwiftUI

/// 第二页:任务。跨全部服务器的平铺列表。
///
/// ## 为什么需要它
///
/// 服务器页回答的是「我的机器怎么样 / 我要在哪台机器上开工」,
/// 任务页回答「我手上有什么在进行中」。这是两个不同的问题。
/// 只有服务器页的时候,回到昨天那个任务要走
/// 服务器 → 想起是哪台机器 → 进去 → 滚到对应工作区 → 点任务,
/// 中间还夹着一道记忆题:不记得是哪台机器就得一台台翻。
///
/// ## 它是「第二扇门」,不是「第二个家」
///
/// 这一页**只能看和进,不能建**。新建任务仍然只有一个入口——
/// 服务器详情页里工作区分组上的「＋ 新任务」。
/// 因为工作区必须由按钮所在的位置决定;脱离那个上下文就又得让用户先选工作区,
/// 那个被砍掉的四步表单就会原样回来。
///
/// 两个入口指向同一个页面正是之前的 P2(Skills 曾经在 Tab 和设置里各有一个入口),
/// 那会造成两条独立导航栈、状态互相不可预期。这里刻意不重蹈。
struct TaskTabView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @State private var path: [UUID] = []

    var body: some View {
        NavigationStack(path: $path) {
            TaskListPage()
                // 路由值就是 taskID。这个栈只有两层、只有一种目的地,
                // 再包一层单成员枚举没有信息量。
                .navigationDestination(for: UUID.self) { taskID in
                    if let task = db.tasks.first(where: { $0.id == taskID }) {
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
    }
}

private struct TaskListPage: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase

    var body: some View {
        List {
            if db.tasks.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("还没有任务", systemImage: "sparkles")
                    } description: {
                        Text("任务从服务器上的工作区开始:选一台机器,在项目目录那一组点「新任务」。")
                    } actions: {
                        // 空状态就地给动作,不写「请到某某页面去…」。
                        // 建任务必须带着工作区上下文,所以这里只能把人送过去,不能就地创建。
                        Button("去选一台服务器") { appState.selectedTab = .servers }
                            .buttonStyle(.borderedProminent)
                    }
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
        .navigationTitle("任务")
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
