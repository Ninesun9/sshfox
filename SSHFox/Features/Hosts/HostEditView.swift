import SwiftUI

struct HostEditView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss

    @State private var name: String
    @State private var hostname: String
    @State private var port: String
    @State private var username: String
    @State private var authMethod: AuthMethodKind
    @State private var secret: String = ""
    @State private var syncTasks: Bool
    @State private var testState: TestState = .idle
    @State private var saveError: String?

    private let existingHost: SSHHost?
    /// 新建主机时先固定一个 id。
    ///
    /// 原先 `buildHost()` 每次调用都 `SSHHost(...)` 生成新 UUID,于是「测试连接」
    /// 用的 id 和「保存」用的 id 不是同一个——TOFU 采集到的公钥写进了一个
    /// 数据库里并不存在的 id,直接被丢掉,新主机的测试连接永远显示
    /// 「连接成功,但主机指纹未记录」。
    private let draftID = UUID()

    enum TestState: Equatable {
        case idle, testing
        case success(String)
        case failure(String)
    }

    init(host: SSHHost?) {
        self.existingHost = host
        _name = State(initialValue: host?.name ?? "")
        _hostname = State(initialValue: host?.hostname ?? "")
        _port = State(initialValue: host.map { String($0.port) } ?? "22")
        _username = State(initialValue: host?.username ?? "")
        _authMethod = State(initialValue: host?.authMethod ?? .password)
        _syncTasks = State(initialValue: host?.syncsTasksToServer ?? false)
    }

    var body: some View {
        Form {
            Section("基本信息") {
                TextField("名称(例如 Home Mac mini)", text: $name)
                TextField("主机地址", text: $hostname)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("端口", text: $port)
                    .keyboardType(.numberPad)
                TextField("用户名", text: $username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            Section("认证方式") {
                Picker("方式", selection: $authMethod) {
                    ForEach(AuthMethodKind.allCases) { kind in
                        Text(kind.displayName).tag(kind)
                    }
                }
                .pickerStyle(.segmented)

                if authMethod == .password {
                    SecureField(existingHost == nil ? "密码" : "密码(留空保持不变)", text: $secret)
                } else {
                    TextField(
                        existingHost == nil
                            ? "粘贴 OpenSSH 格式 ed25519 私钥"
                            : "私钥(留空保持不变)",
                        text: $secret, axis: .vertical
                    )
                    .lineLimit(4...8)
                    .font(.system(.caption, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                }
            }

            if let hostID = existingHost?.id, let stored = db.host(id: hostID) {
                Section {
                    if stored.displayFingerprints.isEmpty {
                        Label(
                            "尚未记录主机指纹。首次成功连接后会自动采集;若一直为空,主机身份校验未启用。",
                            systemImage: "exclamationmark.shield"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                    } else {
                        ForEach(stored.displayFingerprints, id: \.self) { fingerprint in
                            Text(fingerprint)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        Button("重置指纹(下次连接重新信任)", role: .destructive) {
                            appState.resetHostKey(hostID: hostID)
                        }
                    }

                    if let warning = db.hostKeyWarnings[hostID] {
                        Text(warning)
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Button("知道了") {
                            db.dismissHostKeyWarning(hostID: hostID)
                        }
                    }
                } header: {
                    Text("主机身份(Host Key)")
                } footer: {
                    Text("首次连接时记录服务器提供的全部主机公钥,此后每次连接都会强校验;都不匹配才会拒绝连接。只有在你确认服务器重装过系统时才应重置。")
                }
            }

            Section {
                Toggle(isOn: $syncTasks) {
                    Label("同步任务上下文到这台服务器", systemImage: "arrow.triangle.2.circlepath")
                }
            } footer: {
                Text("开启后,任务的完整对话会写到这台服务器的 ~/.sshfox/tasks/(目录权限 700)。换一台设备连同一台服务器,就能接着之前的任务继续。\n\n对话正文里有源码片段和命令输出。自己独占的机器上无妨;和别人共用的机器上,root 与备份都能读到——请自行判断。")
            }

            Section {
                Button {
                    Task { await testConnection() }
                } label: {
                    switch testState {
                    case .idle:
                        Text("测试连接")
                    case .testing:
                        HStack { ProgressView(); Text("正在连接…") }
                    case .success(let info):
                        Label(info, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .failure(let message):
                        Label(message, systemImage: "xmark.circle.fill")
                            .foregroundStyle(.red)
                            .font(.caption)
                    }
                }
                .disabled(testState == .testing || !isValid)
            } footer: {
                Text("凭据只保存在本机 Keychain,不经过任何第三方服务器。")
            }

            if let saveError {
                Section {
                    Label(saveError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .keyboardDismissBar()
        .navigationTitle(existingHost == nil ? "添加主机" : "编辑主机")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }.disabled(!isValid)
            }
        }
    }

    private var isValid: Bool {
        !name.isEmpty && !hostname.isEmpty && !username.isEmpty && Int(port) != nil
            && (existingHost != nil || !secret.isEmpty)
    }

    private func buildHost() -> SSHHost {
        // 优先以数据库里的最新记录为底(含测试连接刚写入的 host key),避免保存时覆盖指纹。
        var host: SSHHost
        if let existing = existingHost {
            host = db.host(id: existing.id) ?? existing
        } else {
            // 已经测试过连接的话,数据库里可能已有这个 draftID 的记录(含采集到的公钥)。
            host = db.host(id: draftID) ?? SSHHost(id: draftID, name: "", hostname: "", username: "")
        }
        host.name = name
        host.hostname = hostname
        host.port = Int(port) ?? 22
        host.username = username
        host.authMethod = authMethod
        host.syncTasksToServer = syncTasks
        return host
    }

    private func save() {
        saveError = nil
        let host = buildHost()
        // 只比较影响连接的字段(不含指纹/时间戳),避免「仅更新展示信息」也误杀会话。
        let connectionChanged = existingHost.map {
            $0.hostname != host.hostname
                || $0.port != host.port
                || $0.username != host.username
                || $0.authMethod != host.authMethod
        } ?? true
        db.upsertHost(host)
        if !secret.isEmpty {
            // setHostSecret 内部会 dropSession。
            guard appState.setHostSecret(secret, for: host) else {
                // 主机记录已经写进去了,但凭据没进 Keychain。此时直接 dismiss
                // 会让用户以为一切正常,下次连接才发现「缺少凭据」。
                saveError = "凭据没能写入 Keychain,主机信息已保存但密码/私钥没有。"
                    + "请重试;若持续失败,检查设备存储空间或重启 App。"
                return
            }
        } else if connectionChanged {
            // 地址/用户名/认证方式变更后旧连接不可再用。
            appState.invalidateSSHSession(hostID: host.id)
        }
        dismiss()
    }

    private func testConnection() async {
        testState = .testing
        let host = buildHost()
        let effectiveSecret = secret.isEmpty ? (appState.hostSecret(for: host) ?? "") : secret
        let db = self.db
        let service = CitadelSSHService(
            host: host,
            secret: effectiveSecret,
            onHostKeyCaptured: { hostID, keys in
                Task { @MainActor in
                    db.recordHostKeys(hostID: hostID, keys: keys)
                }
            },
            onHostKeyCaptureFailed: { hostID, message in
                Task { @MainActor in
                    db.noteHostKeyCaptureFailure(hostID: hostID, message: message)
                }
            }
        )
        do {
            let result = try await service.run("uname -a || sw_vers", cwd: nil, timeout: 15)
            await service.disconnect()
            // 测试连接用的是临时 service,不走 SessionManager;结束后仍丢弃正式会话,
            // 避免之后复用到「测试前」缓存的旧凭据会话。
            await appState.sshSessions.dropSession(hostID: host.id)
            if result.succeeded {
                var updated = host
                updated.lastConnectedAt = Date()
                // 保留测试连接过程中可能写入的 host key 字段。
                if let stored = db.host(id: host.id) {
                    updated.hostPublicKeys = stored.hostPublicKeys
                    updated.hostKeyFingerprints = stored.hostKeyFingerprints
                    updated.hostPublicKey = stored.hostPublicKey
                    updated.hostKeyFingerprint = stored.hostKeyFingerprint
                }
                if existingHost != nil || db.host(id: host.id) != nil {
                    db.upsertHost(updated)
                }
                if db.hostKeyWarnings[host.id] != nil || updated.displayFingerprints.isEmpty {
                    testState = .success("连接成功,但主机指纹未记录(身份校验未启用)")
                } else {
                    testState = .success("连接成功")
                }
            } else {
                testState = .failure("命令执行异常:\(result.output.prefix(120))")
            }
        } catch {
            await service.disconnect()
            await appState.sshSessions.dropSession(hostID: host.id)
            testState = .failure(error.localizedDescription)
        }
    }
}
