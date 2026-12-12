import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum HostEditorTarget: Identifiable {
    case new
    case existing(UUID)

    var id: String {
        switch self {
        case .new: return "new"
        case .existing(let id): return id.uuidString
        }
    }
}

/// 新增 / 编辑服务器。凭据只进钥匙串,不进 hosts.json。
struct HostEditorView: View {
    @EnvironmentObject private var hosts: HostStore
    @Environment(\.dismiss) private var dismiss

    let target: HostEditorTarget

    @State private var draft = SSHHost(name: "", hostname: "", username: NSUserName())
    @State private var portText = "22"
    /// 密码或私钥正文。编辑已有主机时初始为空,留空表示不修改。
    @State private var secret = ""
    @State private var hasStoredSecret = false
    @State private var errorMessage: String?
    @State private var confirmsReset = false

    private var isNew: Bool {
        if case .new = target { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    TextField("名称", text: $draft.name, prompt: Text("例如 Mac mini"))
                    TextField("主机", text: $draft.hostname, prompt: Text("域名或 IP"))
                    TextField("端口", text: $portText)
                    TextField("用户名", text: $draft.username)
                }

                JumpHostSection(selection: $draft.jumpHostID, hostID: draft.id, hosts: hosts.hosts)
                Section("认证") {
                    Picker("方式", selection: $draft.authMethod) {
                        ForEach(AuthMethodKind.allCases) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)

                    switch draft.authMethod {
                    case .password:
                        SecureField(
                            "密码", text: $secret,
                            prompt: Text(hasStoredSecret ? "已保存,留空则不修改" : "")
                        )
                    case .privateKey:
                        VStack(alignment: .leading, spacing: 6) {
                            TextEditor(text: $secret)
                                .font(.system(.caption, design: .monospaced))
                                .frame(minHeight: 90)
                                .overlay(alignment: .topLeading) {
                                    if secret.isEmpty {
                                        Text(hasStoredSecret
                                             ? "已保存私钥,留空则不修改"
                                             : "粘贴 OpenSSH 私钥,或从文件读取")
                                            .font(.caption)
                                            .foregroundStyle(.tertiary)
                                            .padding(6)
                                            .allowsHitTesting(false)
                                    }
                                }
                            HStack {
                                Button("从文件读取…", action: chooseKeyFile)
                                Spacer()
                                Text("支持 Ed25519 / ECDSA / RSA,类型自动识别;暂不支持带口令的私钥。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                // 草稿在 onAppear 才从数据库读进来;按 id 重建这一节,让它的本地状态跟着刷新。
                CacheFolderSettingsSection(stored: $draft.sharedFolderPath)
                    .id(draft.id)

                if !isNew {
                    Section("服务器指纹") {
                        if draft.displayFingerprints.isEmpty {
                            Text("尚未记录。下次连接时会记录服务器公钥,此后每次连接都会校验。")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(draft.displayFingerprints, id: \.self) { fingerprint in
                                Text(fingerprint)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                            }
                            Button("重置指纹…", role: .destructive) { confirmsReset = true }
                        }
                    }
                }
            }
            .formStyle(.grouped)

            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
            }

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "添加" : "保存", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.hostname.trimmingCharacters(in: .whitespaces).isEmpty
                              || draft.username.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .padding(20)
        }
        .frame(width: 520)
        .onAppear(perform: load)
        .confirmationDialog("重置这台服务器的指纹?", isPresented: $confirmsReset) {
            Button("重置", role: .destructive) {
                if case .existing(let id) = target {
                    hosts.resetHostKey(hostID: id)
                    if let fresh = hosts.host(id: id) { draft = fresh }
                }
            }
        } message: {
            Text("只在你确认服务器确实重装或更换了密钥时才这样做。重置后下一次连接会无条件信任对方并重新记录——如果此时连到的是冒充者,你不会得到任何提示。")
        }
    }

    private func load() {
        guard case .existing(let id) = target, let host = hosts.host(id: id) else { return }
        draft = host
        portText = String(host.port)
        hasStoredSecret = !(hosts.secret(for: id) ?? "").isEmpty
    }

    private func chooseKeyFile() {
        let panel = NSOpenPanel()
        panel.title = "选择私钥文件"
        panel.showsHiddenFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ssh", isDirectory: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let text = try String(contentsOf: url, encoding: .utf8)
            guard text.contains("PRIVATE KEY") else {
                errorMessage = "这个文件看起来不是私钥(公钥是 .pub 结尾的那个,要选不带 .pub 的)。"
                return
            }
            secret = text
            errorMessage = nil
        } catch {
            errorMessage = "读取失败:\(error.localizedDescription)"
        }
    }

    private func save() {
        guard let port = Int(portText.trimmingCharacters(in: .whitespaces)), (1...65535).contains(port) else {
            errorMessage = "端口必须是 1–65535 之间的数字。"
            return
        }
        var host = draft
        host.port = port
        host.hostname = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        host.username = host.username.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.name.trimmingCharacters(in: .whitespaces).isEmpty { host.name = host.hostname }

        if let problem = CacheFolderSettingsSection.problem(in: host.sharedFolderPath) {
            errorMessage = problem
            return
        }

        do { _ = try SSHRoute.gateways(for: host, hosts: hosts.hosts) }
        catch { errorMessage = error.localizedDescription; return }
        if isNew && secret.isEmpty {
            errorMessage = "请填写\(host.authMethod.displayName)。"
            return
        }

        // 编辑时没动凭据框:传 nil,保留钥匙串里的旧值。
        let newSecret: String? = secret.isEmpty ? nil : secret
        if !hosts.upsert(host, secret: newSecret) {
            errorMessage = "凭据写入钥匙串失败,请重试。"
            return
        }
        dismiss()
    }
}
