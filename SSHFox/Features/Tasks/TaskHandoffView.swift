import SwiftUI

/// 同一个接续入口。配对后关闭旧的明文同步，远程控制仅在进入面板后刷新。
struct TaskHandoffView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss
    let hostID: UUID
    var currentTaskID: UUID?
    @State private var records: [RemoteTaskStore.Meta]?
    @State private var busy = false
    @State private var notice: String?
    @State private var pending: RemoteTaskStore.Meta?

    @State private var pairing: PairState = .loading
    @State private var showingControl = false

    private enum PairState {
        case loading, unpaired, paired, failed(String)
    }

    private var host: SSHHost? { db.host(id: hostID) }

    var body: some View {
        Group {
            if showingControl, let host {
                RemoteControlView(host: host, currentTaskID: currentTaskID, back: {
                    showingControl = false
                    reloadPair()
                }, didTakeOver: { dismiss() })
            } else {
                handoff
            }
        }
        .onAppear { reloadPair() }
    }

    private var handoff: some View {
        VStack(spacing: 0) {
            HStack {
                Text("跨设备接续").font(.headline)
                Spacer()
                Button("完成") { dismiss() }.disabled(busy)
            }.padding()
            List {
                if let host {
                    if case .paired = pairing {
                        Section {
                            Button {
                                showingControl = true
                            } label: {
                                Label("远程控制与接管", systemImage: "laptopcomputer.and.iphone")
                                    .font(.headline)
                            }.listRowButton()
                            Text("查看执行进度、处理审批、追加指令或停止任务。执行设备离线后，可以从已保存的检查点接管。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    ControlPairSection(host: host, onChange: { reloadPair() })
                    switch pairing {
                    case .loading:
                        ProgressView()
                    case .failed(let reason):
                        Section("配对状态不可用") {
                            Text(reason).foregroundStyle(.red)
                            Text("为避免明文上传，普通快照同步已暂停。").font(.caption)
                            Button("重新检查") { reloadPair() }
                        }
                    case .paired:
                        Section("旧版快照") {
                            Text("已关闭普通明文同步。服务器 ~/.sshfox/tasks 中以前上传的快照仍会保留，解除配对不会自动重新开启同步。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    case .unpaired:
                        legacySnapshots(host)
                    }
                } else {
                    Text("服务器已删除。")
                }
            }
            .disabled(busy)
        }
        .interactiveDismissDisabled(busy)
        .confirmationDialog("接续服务器上的对话？", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible, presenting: pending) { meta in
            Button("确认接续") {
                perform {
                    let ssh = try await service()
                    let record = try await RemoteTaskStore.pull(taskID: meta.id, ssh: ssh)
                    guard record.meta == meta else {
                        throw RemoteTaskStore.StoreError.conflict("快照已更新，请刷新后重新确认。")
                    }
                    let root = try await PathGuard(workspaceRoot: record.workspacePath).resolveCanonical(".", ssh: ssh)
                    guard root.hasPrefix("/"), root != "/", !PathGuard.isWriteProtected(root, root: "/"),
                          try await ssh.run("test -d " + shellQuoted(root), cwd: nil, timeout: 15).succeeded else {
                        throw RemoteTaskStore.StoreError.malformed("工作区不存在、受保护或指向根目录。")
                    }
                    try appState.runs.acceptSnapshot(record, hostID: hostID)
                    dismiss()
                    if currentTaskID != record.taskID { appState.openTask(record.taskID) }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { meta in
            Text("工作区 \(meta.workspacePath)\n只接收可信设备的对话。将保留两端新增的消息，在本机暂停等待你发送下一条消息。不会自动启用远端 Skills。")
        }
    }

    private func reloadPair() {
        guard let host else { return }
        records = nil
        pending = nil
        notice = nil
        do {
            if try ControlPair.load(host: host, keychain: appState.keychain) != nil {
                pairing = .paired
                if var live = db.host(id: hostID), live.syncsTasksToServer {
                    live.syncTasksToServer = false
                    db.upsertHost(live)
                }
            } else {
                pairing = .unpaired
            }
        } catch {
            pairing = .failed(error.localizedDescription)
        }
    }

    @ViewBuilder private func legacySnapshots(_ host: SSHHost) -> some View {
        Section("普通快照（明文）") {
            Toggle("在「\(host.name)」同步任务", isOn: Binding(
                get: { host.syncsTasksToServer },
                set: { enabled in
                    guard var live = self.host else { return }
                    live.syncTasksToServer = enabled
                    db.upsertHost(live)
                    if !enabled { records = nil; notice = nil }
                }
            ))
            Text("开启后，这台服务器上的任务在每轮结束时将对话、源码和工具输出写入该账号的 ~/.sshfox/tasks。关闭不会删除已有快照。")
                .font(.caption).foregroundStyle(.secondary)
            Text("两端使用同一 SSH 账号。先在原设备结束当前轮并上传，再在另一端拉取。只能接续对话，不能转移运行中的进程或待批操作。")
                .font(.caption).foregroundStyle(.secondary)
        }
        if host.syncsTasksToServer {
            Section {
                if let id = currentTaskID {
                    Button("立即上传当前任务") {
                        perform {
                            try await appState.runs.uploadSnapshot(taskID: id, hostID: hostID)
                            notice = "已上传，请在另一台设备刷新服务器任务。"
                            records = nil
                        }
                    }
                }
                Button {
                    perform {
                        let ssh = try await service()
                        records = try await RemoteTaskStore.list(ssh: ssh)
                    }
                } label: {
                    Label(records == nil ? "查看服务器任务" : "刷新服务器任务", systemImage: "arrow.clockwise")
                }
                if busy { ProgressView().controlSize(.small) }
                if let notice { Text(notice).font(.callout).textSelection(.enabled) }
            }
            if let records {
                Section("服务器快照") {
                    if records.isEmpty { Text("还没有同步的任务。").foregroundStyle(.secondary) }
                    ForEach(records) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.displayTitle).font(.headline).lineLimit(2)
                            Text(item.workspacePath).font(.caption.monospaced()).textSelection(.enabled)
                            Text("\(item.deviceLabel) · \(item.messageCount) 条消息 · \(item.updatedAt.formatted())")
                                .foregroundStyle(.secondary).font(.caption)
                            Button(db.tasks.contains { $0.id == item.id } ? "核对并合并…" : "拉取并接续…") {
                                pending = item
                            }.buttonStyle(.bordered)
                        }.padding(.vertical, 4)
                    }
                }
            }
        }
    }

    private func service() async throws -> SSHService {
        guard let host, host.syncsTasksToServer, try ControlPair.load(host: host, keychain: appState.keychain) == nil,
              let secret = appState.hostSecret(for: host) else {
            throw RemoteTaskStore.StoreError.conflict("请先开启同步并保存服务器凭据。")
        }
        return await appState.sshSessions.service(for: host, secret: secret)
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        notice = nil
        Task { @MainActor in
            defer { busy = false }
            do { try await action() }
            catch { notice = error.localizedDescription }
        }
    }
}
