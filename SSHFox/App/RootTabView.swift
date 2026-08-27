import SwiftUI

/// 三段式导航:服务器 / Skills / 设置。
///
/// 按用户意图切,不按技术模块切。原来的「AI」「SSH」描述的是实现手段——
/// 没人打开 App 是想「去 SSH」;而且那个 SSH 页的主体内容其实是工作区,终端只是里面的一个按钮。
///
/// 服务器是根对象:工作区、终端、任务全部长在它下面,所以它占第一页,
/// 「关于一台机器的所有事」收在它的详情页里。Skills 与设置是扁平的配置面。
struct RootTabView: View {
    @EnvironmentObject private var db: AppDatabase
    @State private var showOnboarding = false

    var body: some View {
        TabView {
            ServerTabView()
                .tabItem { Label("服务器", systemImage: "server.rack") }
                .badge(tasksNeedingAttention(in: db).count)

            NavigationStack {
                SkillListView()
            }
            .tabItem { Label("Skills", systemImage: "books.vertical") }

            SettingsView()
                .tabItem { Label("设置", systemImage: "gearshape") }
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
