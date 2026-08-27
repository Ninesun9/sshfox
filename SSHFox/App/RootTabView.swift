import SwiftUI

/// 四段式导航:服务器 / 任务 / Skills / 设置。
///
/// 按用户意图切,不按技术模块切。原来的「AI」「SSH」描述的是实现手段——
/// 没人打开 App 是想「去 SSH」。
///
/// 服务器是根对象:工作区、终端、任务全部长在它下面,所以它占第一页,
/// 「关于一台机器的所有事」收在它的详情页里。
///
/// 任务另开一页,是因为它回答的是另一个问题:服务器页回答「我的机器怎么样、
/// 我要在哪台机器上开工」,任务页回答「我手上有什么在进行中」。
/// 但它只是**第二扇门**——新建任务仍然只能从服务器详情的工作区分组发起,
/// 一个对象只有一个家(见 TaskTabView 顶部注释)。
struct RootTabView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @State private var showOnboarding = false

    var body: some View {
        TabView(selection: $appState.selectedTab) {
            ServerTabView()
                .tabItem { Label("服务器", systemImage: "server.rack") }
                .tag(MainTab.servers)

            TaskTabView()
                .tabItem { Label("任务", systemImage: "sparkles") }
                // 角标挂在任务页:它是任务的归属地。
                // 服务器页顶部那条「需要你处理」不因此撤掉——那是启动即可见的最短路径,
                // 而角标的职责是"你没在看这一页时也告诉你"。两者分工不同。
                .badge(tasksNeedingAttention(in: db).count)
                .tag(MainTab.tasks)

            NavigationStack {
                SkillListView()
            }
            .tabItem { Label("Skills", systemImage: "books.vertical") }
            .tag(MainTab.skills)

            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(MainTab.settings)
        }
        .onAppear {
            let onboarded = UserDefaults.standard.bool(forKey: "sshfox.onboarded")
            if !onboarded && db.hosts.isEmpty {
                showOnboarding = true
            }
        }
        .fullScreenCover(isPresented: $showOnboarding) {
            OnboardingView()
        }
    }
}
