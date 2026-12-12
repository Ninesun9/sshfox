import SwiftUI

struct HostEditView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss

    @State private var jumpHostID: UUID?
    @State private var name: String
    @State private var hostname: String
    @State private var port: String
    @State private var username: String
    @State private var authMethod: AuthMethodKind
    @State private var secret: String = ""
    @State private var syncTasks: Bool
    @State private var allowPlaintext = false
    @State private var sharedFolderPath: String?
    @State private var testState: TestState = .idle
    @State private var saveError: String?
    /// 新主机「测试连接」时采到的公钥,连同当时的地址一起暂存。
    ///
    /// 新主机保存之前不在数据库里,`AppDatabase.recordHostKeys` 会直接丢掉采到的 key,
    /// 测试连接因此永远显示「主机指纹未记录」。这里先攒着,保存时一并写入;
    /// 记下地址是为了测完又改了地址时不把别人的指纹带过去。
    @State private var draftHostKeys: (endpoint: String, keys: [HostKeyUtil.ParsedKey])?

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
        _jumpHostID = State(initialValue: host?.jumpHostID)
        _name = State(initialValue: host?.name ?? "")
        _hostname = State(initialValue: host?.hostname ?? "")
        _port = State(initialValue: host.map { String($0.port) } ?? "22")
        _username = State(initialValue: host?.username ?? "")
        _authMethod = State(initialValue: host?.authMethod ?? .password)
        _syncTasks = State(initialValue: host?.syncsTasksToServer ?? false)
        _sharedFolderPath = State(initialValue: host?.sharedFolderPath)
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

            JumpHostSection(selection: $jumpHostID, hostID: existingHost?.id ?? draftID, hosts: db.hosts)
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
                            ? "粘贴私钥内容(不是 .pub 文件)"
                            : "私钥(留空保持不变)",
                        text: $secret, axis: .vertical
                    )
                    .lineLimit(4...8)
                    .font(.system(.caption, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    // 粘完立刻告诉用户我们认出了什么,不用等到连接失败才发现粘错了东西。
                    if !secret.isEmpty {
                        privateKeyHint
                    }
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
                        .foregroundStyle(Color.caution)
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
                            .foregroundStyle(Color.caution)
                        Button("知道了") {
                            db.dismissHostKeyWarning(hostID: hostID)
                        }
                    }
                } header: {
                    Text("主机身份(Host Key)")
                } footer: {
                    Text("首次连接时记录服务器公钥,此后每次强校验。只有在你确认服务器重装过系统时才应重置。")
                }
            }

            Section {
                Toggle(isOn: $syncTasks) {
                    Label("同步普通快照（明文）", systemImage: "arrow.triangle.2.circlepath")
                }.disabled(!allowPlaintext)
            } footer: {
                if allowPlaintext {
                    Text("完整对话、源码和命令输出会以明文写入服务器的 ~/.sshfox/tasks/，管理员和备份服务可能读到。")
                } else {
                    Text("已配对或暂时无法确认配对状态，明文同步已关闭。请在「跨设备接续」中管理配对。")
                }
            }

            CacheFolderSettingsSection(stored: $sharedFolderPath)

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
                Text("凭据只存在本机 Keychain。")
            }

            if let saveError {
                Section {
                    Label(saveError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .onAppear {
            allowPlaintext = canSyncPlaintext()
            if !allowPlaintext { syncTasks = false }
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

    /// 即时反馈粘进来的是什么密钥。
    ///
    /// 这条提示的价值全在"粘错了"的那一刻:`~/.ssh` 里最容易顺手复制的就是 `.pub`,
    /// 而没有这条提示的话,用户要一路点到「测试连接」失败才知道拿错了文件。
    @ViewBuilder
    private var privateKeyHint: some View {
        let outcome = Self.inspect(secret)
        Label(outcome.message, systemImage: outcome.isRecognized ? "checkmark.seal" : "exclamationmark.triangle")
            .font(.caption)
            .foregroundStyle(outcome.isRecognized ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.caution))
    }

    private static func inspect(_ text: String) -> (message: String, isRecognized: Bool) {
        do {
            switch try OpenSSHKeyInspector.format(of: text) {
            case .openSSH(let type): return ("识别为 \(type.displayName) 私钥", true)
            case .pkcs1RSA: return ("识别为 RSA 私钥(PEM 格式)", true)
            case .pkcs8: return ("识别为 PKCS#8 私钥", true)
            }
        } catch let error as OpenSSHKeyInspector.InspectError {
            return (error.localizedDescription, false)
        } catch {
            return ("这段内容无法识别为私钥。", false)
        }
    }

    private var isValid: Bool {
        !name.isEmpty && !hostname.isEmpty && !username.isEmpty && Int(port) != nil
            && (existingHost != nil || !secret.isEmpty)
    }

    private func canSyncPlaintext() -> Bool {
        guard let existingHost else { return true }
        let live = db.host(id: existingHost.id) ?? existingHost
        do { return try ControlPair.load(host: live, keychain: appState.keychain) == nil }
        catch { return false }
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
        let previousHostname = host.hostname
        let previousPort = host.port
        host.jumpHostID = jumpHostID
        host.name = name
        host.hostname = hostname
        host.port = Int(port) ?? 22
        host.username = username
        host.authMethod = authMethod
        host.syncTasksToServer = syncTasks && canSyncPlaintext()
        host.sharedFolderPath = sharedFolderPath

        // 换了地址或端口,就不能假定还是同一台机器。沿用旧指纹的话,下次连接必然校验失败,
        // 提示又是「主机身份可能已变化,可重置指纹」——那是在教用户见到警告就点重置。
        if !previousHostname.isEmpty,
           previousHostname != host.hostname || previousPort != host.port {
            Self.clearHostKeys(&host)
        }
        if !host.hasTrustedHostKey,
           let draftHostKeys, draftHostKeys.endpoint == Self.endpoint(of: host) {
            host.hostPublicKeys = draftHostKeys.keys.map(\.normalizedLine)
            host.hostKeyFingerprints = draftHostKeys.keys.map { "\($0.keyType) \($0.fingerprint)" }
            host.hostPublicKey = draftHostKeys.keys.first?.normalizedLine
            host.hostKeyFingerprint = draftHostKeys.keys.first?.fingerprint
        }
        return host
    }

    private static func endpoint(of host: SSHHost) -> String {
        "\(host.hostname):\(host.port)"
    }

    private static func clearHostKeys(_ host: inout SSHHost) {
        host.hostPublicKeys = nil
        host.hostKeyFingerprints = nil
        host.hostPublicKey = nil
        host.hostKeyFingerprint = nil
    }

    private func save() {
        saveError = nil
        if let problem = CacheFolderSettingsSection.problem(in: sharedFolderPath) {
            saveError = problem
            return
        }
        let host = buildHost()
        do { _ = try SSHRoute.gateways(for: host, hosts: db.hosts) }
        catch { saveError = error.localizedDescription; return }
        // 只比较影响连接的字段(不含指纹/时间戳),避免「仅更新展示信息」也误杀会话。
        let connectionChanged = existingHost.map {
            $0.hostname != host.hostname
                || $0.port != host.port
                || $0.username != host.username
                || $0.authMethod != host.authMethod || $0.jumpHostID != host.jumpHostID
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
        let draftKeys = $draftHostKeys
        let endpoint = Self.endpoint(of: host)
        let service = CitadelSSHService(
            host: host,
            secret: effectiveSecret,
            jumpResolver: appState.sshSessions.jumpResolver,
            onHostKeyCaptured: { hostID, keys in
                Task { @MainActor in
                    db.recordHostKeys(hostID: hostID, keys: keys)
                    draftKeys.wrappedValue = (endpoint, keys)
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
                // 重新组装一次:新主机采到的公钥此刻已经进了 `draftHostKeys`。
                var updated = buildHost()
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
