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
/// 新建任务的入口也在这一页(右上角「＋」,见 `NewTaskFlowView`),
/// 服务器详情页只留只读的任务列表——单入口原则没变,只是入口挪了地方
/// (见 `TaskTabView` 顶部注释)。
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
                // 角标是"需要处理"这件事唯一的被动信号,不在服务器页重复一份。
                //
                // 原来两处都有:服务器页顶部一条列表 + 这个角标。撤掉服务器页那条是因为
                // 两处渲染的是同一份 tasksNeedingAttention()、同一个 TaskLocationRowView,
                // 而任务页本来就把它们排到最前面、还带着预览——服务器页那条纯属重复维护。
                // 当初留着它的理由是"服务器页是默认落地页,零点击可见",但按当前架构站不住:
                // waitingApproval(真正紧急、AI 卡住等你点的那种)离开页面就被清成 paused,
                // 这里今天只会出现 failed——一个已经跑完但失败的任务,不会因为晚一分钟
                // 看见而变得更糟,不值得为它单独占服务器页一块地方。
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
