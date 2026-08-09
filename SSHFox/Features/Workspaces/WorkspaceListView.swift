import SwiftUI

struct WorkspaceListView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @State private var pickingForHost: SSHHost?
    @State private var consoleForHost: SSHHost?

    var body: some View {
        NavigationStack {
            List {
                if db.hosts.isEmpty {
                    Section {
                        ContentUnavailableView(
                            "先添加一台主机",
                            systemImage: "server.rack",
                            description: Text("在设置里添加 SSH 主机后,就可以在这里选择项目目录作为工作区。")
                        )
                    }
                }

                ForEach(db.hosts) { host in
                    Section {
                        let items = db.workspaces.filter { $0.hostID == host.id }
                        if items.isEmpty {
                            Text("还没有工作区")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(items) { ws in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(ws.name).font(.headline)
                                Text(ws.remotePath)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if ws.gitRoot != nil {
                                    Label("Git 仓库", systemImage: "arrow.triangle.branch")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                        .onDelete { indexSet in
                            for index in indexSet { db.deleteWorkspace(items[index]) }
                        }

                        Button {
                            pickingForHost = host
                        } label: {
                            Label("添加工作区", systemImage: "plus")
                                .font(.subheadline)
                        }

                        Button {
                            consoleForHost = host
                        } label: {
                            Label("打开控制台", systemImage: "terminal")
                                .font(.subheadline)
                        }
                    } header: {
                        Text(host.name)
                    }
                }
            }
            .navigationTitle("SSH")
            .sheet(item: $pickingForHost) { host in
                NavigationStack {
                    RemoteDirectoryPickerView(host: host)
                }
            }
            .sheet(item: $consoleForHost) { host in
                NavigationStack {
                    ConsoleView(host: host)
                }
            }
        }
    }
}
