import SwiftUI

struct HostListView: View {
    @EnvironmentObject private var db: AppDatabase
    @State private var editingHost: SSHHost?
    @State private var showingAdd = false

    var body: some View {
        List {
            if db.hosts.isEmpty {
                ContentUnavailableView(
                    "还没有主机",
                    systemImage: "server.rack",
                    description: Text("添加你的 Mac mini、Linux 主机或云服务器。只需要远端开启标准 SSH。")
                )
            }
            ForEach(db.hosts) { host in
                Button {
                    editingHost = host
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(host.name).font(.headline).foregroundStyle(.primary)
                        Text("\(host.username)@\(host.hostname):\(String(host.port))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let date = host.lastConnectedAt {
                            Text("上次连接 \(date.formatted(.relative(presentation: .named)))")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            .onDelete { indexSet in
                for index in indexSet {
                    db.deleteHost(db.hosts[index])
                }
            }
        }
        .navigationTitle("SSH 主机")
        .toolbar {
            Button { showingAdd = true } label: { Image(systemName: "plus") }
        }
        .sheet(isPresented: $showingAdd) {
            NavigationStack { HostEditView(host: nil) }
        }
        .sheet(item: $editingHost) { host in
            NavigationStack { HostEditView(host: host) }
        }
    }
}
