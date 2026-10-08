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
///
/// **同一套四页有两种外壳**:紧凑宽度(手机、iPad 的 Slide Over 与 1/3 分屏)用底部标签栏,
/// 常规宽度(iPad 全屏与 1/2 分屏)用左侧边栏。分页本身、每页内部的导航栈、
/// 以及 `AppState.selectedTab` 这个跨页跳转出口都是共用的——两种外壳只换"怎么选页",
/// 不换"有哪些页"。不要为 iPad 复制一套页面出来,那会立刻开始各自长歪。
struct RootTabView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showOnboarding = false
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                sidebarLayout
            } else {
                tabLayout
            }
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

    // MARK: - 紧凑宽度:底部标签栏

    private var tabLayout: some View {
        TabView(selection: $appState.selectedTab) {
            ServerTabView()
                .tabItem { Label(MainTab.servers.title, systemImage: MainTab.servers.systemImage) }
                .tag(MainTab.servers)

            TaskTabView()
                .tabItem { Label(MainTab.tasks.title, systemImage: MainTab.tasks.systemImage) }
                // 角标是"需要处理"这件事唯一的被动信号,不在服务器页重复一份。
                //
                // 原来两处都有:服务器页顶部一条列表 + 这个角标。撤掉服务器页那条是因为
                // 两处渲染的是同一份 tasksNeedingAttention()、同一个 TaskLocationRowView,
                // 而任务页本来就把它们排到最前面、还带着预览——服务器页那条纯属重复维护。
                // 当初留着它的理由是"服务器页是默认落地页,零点击可见",但按当前架构站不住:
                // waitingApproval(真正紧急、AI 卡住等你点的那种)离开页面就被清成 paused,
                // 这里今天只会出现 failed——一个已经跑完但失败的任务,不会因为晚一分钟
                // 看见而变得更糟,不值得为它单独占服务器页一块地方。
                .badge(attentionCount)
                .tag(MainTab.tasks)

            NavigationStack {
                SkillListView()
            }
            .tabItem { Label(MainTab.skills.title, systemImage: MainTab.skills.systemImage) }
            .tag(MainTab.skills)

            SettingsView()
                .tabItem { Label(MainTab.settings.title, systemImage: MainTab.settings.systemImage) }
                .tag(MainTab.settings)
        }
    }

    // MARK: - 常规宽度:侧边栏

    /// iPad 上四个标签挤在底部会浪费掉整条横向空间,而且和系统自带 App 的习惯不一致。
    /// 侧边栏常驻,右侧那一列保持各页自己的导航栈(服务器→详情、任务→对话),
    /// 于是"选哪一页"和"页内在哪一层"变成两件独立的事,回退不会互相牵连。
    private var sidebarLayout: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: sidebarSelection) {
                ForEach(MainTab.allCases) { tab in
                    Label(tab.title, systemImage: tab.systemImage)
                        .badge(tab == .tasks ? attentionCount : 0)
                        .tag(tab)
                }
            }
            .navigationTitle("SSHFox")
            .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
        } detail: {
            switch appState.selectedTab {
            case .servers: ServerTabView()
            case .tasks: TaskTabView()
            case .skills: NavigationStack { SkillListView() }
            case .settings: SettingsView()
            }
        }
        // 两栏并排,不要三栏那种自动折叠行为。
        .navigationSplitViewStyle(.balanced)
    }

    /// `List(selection:)` 要的是可选绑定(空选中态),而 `selectedTab` 永远有值——
    /// 用户在侧边栏点空白处取消选中时保持当前页不变,右侧不该变成一片空白。
    private var sidebarSelection: Binding<MainTab?> {
        Binding(
            get: { appState.selectedTab },
            set: { if let newValue = $0 { appState.selectedTab = newValue } }
        )
    }

    private var attentionCount: Int { tasksNeedingAttention(in: db).count }
}
