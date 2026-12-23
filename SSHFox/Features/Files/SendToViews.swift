import SwiftUI

/// 右键菜单里的「发送到…」:每台服务器一个子菜单,落点可选缓存文件夹 / 家目录 / 任意目录。
/// 文件页与 Mac 右侧面板共用。选「选择目录…」时由调用方弹 `SendDirectoryPicker`。
struct SendToMenu: View {
    @ObservedObject var model: FileBrowserModel
    let entry: RemoteFileEntry
    @Binding var choosing: PendingSendChoice?

    var body: some View {
        Menu {
            let targets = model.sendTargets
            if entry.kind == .file, entry.size != nil {
                Button { model.exchange = .store(entry) } label: {
                    Label("自动选存储…", systemImage: "externaldrive")
                }
                Divider()
            }
            if targets.isEmpty {
                Text("还没有别的服务器")
            }
            ForEach(targets) { target in
                Menu(target.name) {
                    Button("缓存文件夹") { model.send(entry, to: target, destination: .cacheFolder) }
                    Button("家目录") { model.send(entry, to: target, destination: .home) }
                    Button("选择目录…") { choosing = PendingSendChoice(entry: entry, target: target) }
                }
            }
        } label: {
            Label("发送到另一台服务器", systemImage: "paperplane")
        }
    }
}

/// 「发送到另一台服务器 → 选择目录…」弹出的目录选择器:浏览对方服务器,只列目录,
/// 「发送到这里」把当前目录交回给调用方。
///
/// 只在弹出时才连对方的文件服务;用的是对方主机自己的 `FileBrowserModel`,凭据与连接规则同文件页。
struct SendDirectoryPicker: View {
    let fileName: String
    let onPick: (String) -> Void
    @StateObject private var model: FileBrowserModel
    @Environment(\.dismiss) private var dismiss

    init(host: SSHHost, appState: AppState, fileName: String, onPick: @escaping (String) -> Void) {
        self.fileName = fileName
        self.onPick = onPick
        _model = StateObject(wrappedValue: FileBrowserModel(host: host, appState: appState))
    }

    var body: some View {
        NavigationStack {
            List {
                if let error = model.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.caution)
                }
                Section {
                    Text(model.path ?? "…")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if model.path != nil, model.path != "/" {
                        Button {
                            Task { await model.goUp() }
                        } label: {
                            Label("上一级", systemImage: "arrow.turn.left.up")
                        }
                        .listRowButton()
                    }
                }
                Section {
                    let folders = model.visibleEntries.filter(\.isDirectory)
                    if model.isLoading && folders.isEmpty {
                        ProgressView()
                    } else if folders.isEmpty {
                        Text("这里没有子目录").foregroundStyle(.secondary)
                    }
                    ForEach(folders) { entry in
                        Button {
                            Task { await model.open(entry.path) }
                        } label: {
                            Label(entry.name, systemImage: "folder.fill")
                        }
                        .listRowButton()
                    }
                }
            }
            .navigationTitle("发送「\(fileName)」到 \(model.host.name)")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送到这里") {
                        if let path = model.path {
                            onPick(path)
                            dismiss()
                        }
                    }
                    .disabled(model.path == nil)
                }
            }
            .task { await model.start(.home) }
        }
        .macSheetFrame()
    }
}

/// 弹目录选择器需要的那点状态:发哪个文件、发到哪台。
struct PendingSendChoice: Identifiable {
    let id = UUID()
    let entry: RemoteFileEntry
    let target: SSHHost
}
