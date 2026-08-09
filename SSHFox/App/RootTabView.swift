import SwiftUI

struct RootTabView: View {
    @EnvironmentObject private var db: AppDatabase
    @State private var showOnboarding = false

    var body: some View {
        TabView {
            TaskListView()
                .tabItem { Label("AI", systemImage: "sparkles") }

            WorkspaceListView()
                .tabItem { Label("SSH", systemImage: "terminal") }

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
