import SwiftUI
import UniformTypeIdentifiers

/// 加密备份的导出与导入。iPhone 设置页与 Mac 设置窗口共用。
///
/// 口令只在这一页的内存里用一下,**不保存**:存在本机就失去了意义——
/// 备份要防的正是「备份文件落到别人手里」,而能拿到备份的人往往也能拿到这台设备的其他东西。
struct BackupView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase

    // 导出
    @State private var includeSecrets = true
    @State private var exportPassword = ""
    @State private var exportConfirm = ""
    @State private var exporting = false
    @State private var exportedFile: URL?
    @State private var movingExport = false
    @State private var exportMessage: String?

    // 导入
    @State private var pickingImport = false
    @State private var importFileName: String?
    @State private var importData: Data?
    @State private var importPassword = ""
    @State private var decrypting = false
    @State private var decoded: BackupPayload?
    @State private var importMessage: String?
    @State private var confirmingImport = false

    var body: some View {
        Form {
            exportSection
            importSection
        }
        .formStyle(.grouped)
        .navigationTitle("备份与恢复")
        .inlineNavigationTitle()
        .keyboardDismissBar()
        .fileMover(isPresented: $movingExport, file: exportedFile) { result in
            switch result {
            case .success:
                exportMessage = "备份已保存。"
                exportedFile = nil
            case .failure(let error):
                exportMessage = "保存失败:\(error.localizedDescription)"
            }
        }
        .fileImporter(
            isPresented: $pickingImport,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            loadImportFile(result)
        }
        .confirmationDialog(
            "导入这份备份?",
            isPresented: $confirmingImport,
            titleVisibility: .visible
        ) {
            Button("导入") { applyImport() }
            Button("取消", role: .cancel) {}
        } message: {
            if let decoded {
                let preview = BackupArchive.preview(decoded, against: db)
                Text(preview.hostsOverwritten > 0
                     ? "其中 \(preview.hostsOverwritten) 台服务器本机已有,会被备份里的版本覆盖。本机其余数据保持不变。"
                     : "备份里的内容会合并进本机,本机已有的数据保持不变。")
            }
        }
        .onDisappear {
            // 未保存的导出文件在临时目录,离开页面就清掉。
            if let exportedFile { try? FileManager.default.removeItem(at: exportedFile) }
        }
    }

    // MARK: - 导出

    private var exportProblem: String? {
        if exportPassword.isEmpty { return nil }
        if exportPassword.count < BackupCrypto.minimumPasswordLength {
            return "口令至少 \(BackupCrypto.minimumPasswordLength) 位。"
        }
        if !exportConfirm.isEmpty, exportConfirm != exportPassword { return "两次输入的口令不一致。" }
        return nil
    }

    private var canExport: Bool {
        exportPassword.count >= BackupCrypto.minimumPasswordLength
            && exportPassword == exportConfirm
            && !exporting
    }

    private var exportSection: some View {
        Section {
            Toggle("包含服务器密码、私钥与 API Key", isOn: $includeSecrets)
            SecureField("设置备份口令", text: $exportPassword)
            SecureField("再输一次", text: $exportConfirm)
            if let exportProblem {
                Text(exportProblem).font(.caption).foregroundStyle(Color.caution)
            }
            Button {
                Task { await runExport() }
            } label: {
                if exporting {
                    HStack { ProgressView(); Text("正在加密…") }
                } else {
                    Label("生成加密备份", systemImage: "lock.doc")
                }
            }
            .disabled(!canExport)

            if let exportedFile {
                LabeledContent("备份文件") {
                    Text(exportedFile.lastPathComponent)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Button {
                    movingExport = true
                } label: {
                    Label("存储到…", systemImage: "folder")
                }
                ShareLink(item: exportedFile) {
                    Label("分享(AirDrop 等)", systemImage: "square.and.arrow.up")
                }
            }
            if let exportMessage {
                Text(exportMessage).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("导出")
        } footer: {
            Text("包含:\(db.hosts.count) 台服务器(含指纹)、\(db.workspaces.count) 个工作区、\(db.modelConfigs.count) 个模型配置、\(db.localSkills.count) 个本机 Skill。不含任务与对话记录。\n\n备份用你设的口令加密(AES-256-GCM)。**口令不会保存在任何地方,忘了就无法恢复。** 备份文件可能被转发或存进网盘,它的安全完全取决于口令强度,请用一个足够长、没在别处用过的口令。")
        }
    }

    private func runExport() async {
        exporting = true
        exportMessage = nil
        defer { exporting = false }
        let payload = BackupArchive.makePayload(from: appState, includeSecrets: includeSecrets)
        let password = exportPassword
        do {
            // PBKDF2 要算半秒左右,放到后台,不卡界面。
            let data = try await Task.detached(priority: .userInitiated) {
                try BackupArchive.seal(payload, password: password)
            }.value
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("sshfox-backup-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(BackupArchive.suggestedFilename())
            try data.write(to: url, options: .atomic)
            if let previous = exportedFile { try? FileManager.default.removeItem(at: previous) }
            exportedFile = url
            exportPassword = ""
            exportConfirm = ""
            exportMessage = payload.includesSecrets
                ? "已生成。文件里有凭据,请只存放在你信任的地方。"
                : "已生成(不含凭据,导入后需要重新填写密码与 API Key)。"
        } catch {
            exportMessage = error.localizedDescription
        }
    }

    // MARK: - 导入

    private var importSection: some View {
        Section {
            Button {
                pickingImport = true
            } label: {
                Label(importFileName ?? "选择备份文件…", systemImage: "doc.badge.arrow.up")
            }
            if importData != nil, decoded == nil {
                SecureField("备份口令", text: $importPassword)
                Button {
                    Task { await runDecrypt() }
                } label: {
                    if decrypting {
                        HStack { ProgressView(); Text("正在解密…") }
                    } else {
                        Label("解密", systemImage: "lock.open")
                    }
                }
                .disabled(importPassword.isEmpty || decrypting)
            }
            if let decoded {
                let preview = BackupArchive.preview(decoded, against: db)
                LabeledContent("备份时间") {
                    Text(preview.createdAt.formatted(date: .abbreviated, time: .shortened))
                }
                LabeledContent("服务器", value: "\(preview.hostCount) 台")
                LabeledContent("工作区", value: "\(preview.workspaceCount) 个")
                LabeledContent("模型配置", value: "\(preview.modelCount) 个")
                LabeledContent("本机 Skills", value: "\(preview.skillCount) 个")
                LabeledContent(
                    "凭据",
                    value: decoded.includesSecrets
                        ? "\(preview.hostSecretCount) 份服务器凭据、\(preview.modelKeyCount) 个 API Key"
                        : "不含"
                )
                Button {
                    confirmingImport = true
                } label: {
                    Label("导入到本机", systemImage: "square.and.arrow.down.on.square")
                }
            }
            if let importMessage {
                Text(importMessage).font(.caption).foregroundStyle(.secondary)
            }
        } header: {
            Text("导入")
        } footer: {
            Text("按条目合并:本机已有、备份里没有的数据保持不变;同一条记录的连接地址或身份变更时，需要备份提供对应凭据，否则保留本机配置。导入的服务器沿用备份里记录的指纹,下次连接照常校验主机身份。")
        }
    }

    private func loadImportFile(_ result: Result<[URL], Error>) {
        decoded = nil
        importData = nil
        importPassword = ""
        importMessage = nil
        switch result {
        case .failure(let error):
            importMessage = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                guard size <= BackupCrypto.maxFileBytes else { throw BackupCrypto.Failure.fileTooLarge }
                let data = try Data(contentsOf: url)
                _ = try BackupCrypto.envelope(of: data)
                importData = data
                importFileName = url.lastPathComponent
            } catch {
                importFileName = nil
                importMessage = error.localizedDescription
            }
        }
    }

    private func runDecrypt() async {
        guard let data = importData else { return }
        decrypting = true
        importMessage = nil
        defer { decrypting = false }
        let password = importPassword
        do {
            decoded = try await Task.detached(priority: .userInitiated) {
                try BackupArchive.open(data, password: password)
            }.value
            importPassword = ""
        } catch {
            importMessage = error.localizedDescription
        }
    }

    private func applyImport() {
        guard let decoded else { return }
        let failures = BackupArchive.apply(decoded, to: appState)
        let preview = BackupArchive.preview(decoded, against: db)
        importMessage = failures == 0
            ? "已导入 \(preview.hostCount) 台服务器、\(preview.modelCount) 个模型配置、\(preview.skillCount) 个 Skill。"
            : "因缺少匹配的凭据或钥匙串写入失败，跳过了 \(failures) 个服务器或模型配置及相关工作区。其余内容已合并。"
        self.decoded = nil
        importData = nil
        importFileName = nil
    }
}
