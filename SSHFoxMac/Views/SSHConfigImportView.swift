import SwiftUI

/// 从 `~/.ssh/config` 导入主机。
///
/// 默认**只导入连接信息,不读私钥**:私钥内容一旦存进钥匙串就多了一份副本,
/// 这一步应当由用户明确选择。勾选后才去读 `IdentityFile` 指向的文件。
struct SSHConfigImportView: View {
    @EnvironmentObject private var hosts: HostStore
    @Environment(\.dismiss) private var dismiss

    @State private var entries: [SSHConfigEntry] = []
    @State private var selected: Set<String> = []
    @State private var readsIdentityFiles = false
    @State private var loadError: String?
    @State private var resultMessage: String?

    private static var configURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh/config")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("从 ~/.ssh/config 导入")
                .font(.headline)

            if let loadError {
                Text(loadError).foregroundStyle(.secondary)
            } else if entries.isEmpty {
                Text("没有找到可导入的主机(带通配符的 Host 条目只作默认值,不会导入)。")
                    .foregroundStyle(.secondary)
            } else {
                List(entries) { entry in
                    Toggle(isOn: binding(for: entry)) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(entry.alias).fontWeight(.medium)
                                if isAlreadyImported(entry) {
                                    Text("已存在").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Text("\(entry.user)@\(entry.hostname):\(entry.port)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            if let identity = entry.identityFile {
                                Text("私钥 \(identity)")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .disabled(isAlreadyImported(entry))
                }
                .frame(minHeight: 220)

                Toggle("同时读取 IdentityFile 指向的私钥,保存到钥匙串", isOn: $readsIdentityFiles)
                Text("不勾选时,用私钥的主机会先以「私钥」方式导入但没有凭据,首次连接前需在编辑页里选择私钥文件。暂不支持 Include、Match 与 ProxyJump。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let resultMessage {
                Text(resultMessage).font(.callout).foregroundStyle(.orange)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("导入 \(selected.count) 台") { importSelected() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selected.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear(perform: load)
    }

    private func binding(for entry: SSHConfigEntry) -> Binding<Bool> {
        Binding(
            get: { selected.contains(entry.id) },
            set: { isOn in
                if isOn { selected.insert(entry.id) } else { selected.remove(entry.id) }
            }
        )
    }

    private func isAlreadyImported(_ entry: SSHConfigEntry) -> Bool {
        hosts.hosts.contains {
            $0.hostname.caseInsensitiveCompare(entry.hostname) == .orderedSame
                && $0.port == entry.port && $0.username == entry.user
        }
    }

    private func load() {
        guard let text = try? String(contentsOf: Self.configURL, encoding: .utf8) else {
            loadError = "读取不到 ~/.ssh/config。"
            return
        }
        entries = SSHConfigParser.parse(
            text,
            defaultUser: NSUserName(),
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser.path
        )
        selected = Set(entries.filter { !isAlreadyImported($0) }.map(\.id))
    }

    private func importSelected() {
        var failures: [String] = []
        for entry in entries where selected.contains(entry.id) {
            var host = SSHHost(name: entry.alias, hostname: entry.hostname, port: entry.port, username: entry.user)
            var secret: String?
            if let identity = entry.identityFile {
                host.authMethod = .privateKey
                if readsIdentityFiles {
                    if let text = try? String(contentsOfFile: identity, encoding: .utf8),
                       text.contains("PRIVATE KEY") {
                        secret = text
                    } else {
                        failures.append(entry.alias)
                    }
                }
            }
            hosts.upsert(host, secret: secret)
        }
        if failures.isEmpty {
            dismiss()
        } else {
            selected.removeAll()
            resultMessage = "已导入,但这些主机的私钥文件读取失败,请在编辑页手动选择:"
                + failures.joined(separator: "、")
        }
    }
}
