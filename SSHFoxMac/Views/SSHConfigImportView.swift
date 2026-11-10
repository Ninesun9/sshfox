import SwiftUI

/// 从 `~/.ssh/config` 导入主机。
///
/// 默认**连同私钥一起导入**:配了 `IdentityFile` 的主机,不读私钥就连不上,
/// 原来默认不读的结果是导进来一排「没有凭据」的主机,用户只能逐台去编辑页补。
/// 想只导连接信息的,可以取消勾选。
///
/// 已导入过、但钥匙串里没有私钥的主机(早先没勾选读取),不再置灰,而是「补齐私钥」:
/// 更新原来那条主机记录,不新建重复项——工作区和任务都挂在原来的 id 上。
struct SSHConfigImportView: View {
    @EnvironmentObject private var hosts: HostStore
    @Environment(\.dismiss) private var dismiss

    @State private var entries: [SSHConfigEntry] = []
    @State private var selected: Set<String> = []
    @State private var readsIdentityFiles = true
    /// 已导入但缺私钥的条目 → 原主机 id。在 `load()` 里算一次,不在每次渲染时读钥匙串。
    @State private var needsKey: [String: UUID] = [:]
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
                                if needsKey[entry.id] != nil {
                                    Text("已存在 · 缺私钥,将补齐").font(.caption).foregroundStyle(.orange)
                                } else if isAlreadyImported(entry) {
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
                    .disabled(isAlreadyImported(entry) && needsKey[entry.id] == nil)
                }
                .frame(minHeight: 220)

                Toggle("同时读取 IdentityFile 指向的私钥,保存到钥匙串", isOn: $readsIdentityFiles)
                Text("私钥只复制进本机钥匙串,原文件不动。取消勾选则只导入连接信息,之后需在编辑页里选择私钥文件。暂不支持带 passphrase 的私钥,以及 Include、Match 与 ProxyJump。")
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
                Button(importButtonTitle) { importSelected() }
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

    private func existingHost(for entry: SSHConfigEntry) -> SSHHost? {
        hosts.hosts.first {
            $0.hostname.caseInsensitiveCompare(entry.hostname) == .orderedSame
                && $0.port == entry.port && $0.username == entry.user
        }
    }

    private func isAlreadyImported(_ entry: SSHConfigEntry) -> Bool {
        existingHost(for: entry) != nil
    }

    private var importButtonTitle: String {
        let repairs = selected.filter { needsKey[$0] != nil }.count
        let fresh = selected.count - repairs
        switch (fresh, repairs) {
        case (_, 0): return "导入 \(fresh) 台"
        case (0, _): return "补齐 \(repairs) 台的私钥"
        default: return "导入 \(fresh) 台,补齐 \(repairs) 台"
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
        needsKey = [:]
        for entry in entries where entry.identityFile != nil {
            if let host = existingHost(for: entry), (hosts.secret(for: host.id) ?? "").isEmpty {
                needsKey[entry.id] = host.id
            }
        }
        selected = Set(entries.filter { !isAlreadyImported($0) || needsKey[$0.id] != nil }.map(\.id))
    }

    private func importSelected() {
        var failures: [String] = []
        for entry in entries where selected.contains(entry.id) {
            // 补齐:沿用原来的主机记录(工作区、任务都挂在它的 id 上),只补凭据。
            var host = needsKey[entry.id].flatMap { hosts.host(id: $0) }
                ?? SSHHost(name: entry.alias, hostname: entry.hostname, port: entry.port, username: entry.user)
            var secret: String?
            if let identity = entry.identityFile {
                host.authMethod = .privateKey
                if readsIdentityFiles {
                    switch IdentityFileLoader.load(path: identity) {
                    case .success(let text): secret = text
                    case .failure(let failure): failures.append("\(entry.alias):\(failure.reason)")
                    }
                }
            }
            if !hosts.upsert(host, secret: secret) {
                failures.append("\(entry.alias):私钥写入钥匙串失败")
            }
        }
        if failures.isEmpty {
            dismiss()
        } else {
            // 重新计算状态:成功的那些不再显示「缺私钥」,失败的留着可以改完重试。
            load()
            resultMessage = "主机已导入,但以下私钥没有保存,请处理后重试或在编辑页手动选择:\n"
                + failures.joined(separator: "\n")
        }
    }
}
