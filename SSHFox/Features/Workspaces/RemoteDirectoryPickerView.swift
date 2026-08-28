import SwiftUI

/// 通过 SSH 浏览远程目录并选定工作区根目录。
struct RemoteDirectoryPickerView: View {
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss

    let host: SSHHost
    /// 建好之后除了写库,调用方还想接着做点什么(比如立刻开一个任务)时传入;
    /// 默认 nil,单纯管理工作区的场景(服务器详情页的「添加工作区」)不需要关心这件事。
    var onCreated: ((Workspace) -> Void)? = nil

    @State private var currentPath: String = ""
    @State private var entries: [String] = []
    @State private var loading = false
    @State private var errorMessage: String?

    var body: some View {
        List {
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
                    .font(.caption)
            }

            Section {
                Text(currentPath.isEmpty ? "…" : currentPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if currentPath == "/" {
                    // 整个根目录当工作区,等于沙盒形同虚设,而且 PathGuard 也无法
                    // 在这上面建立有意义的边界。这里直接挡住,比事后报错友好。
                    Label("不能把整个根目录作为工作区,请进入具体的项目目录。", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(Color.caution)
                }
            } header: {
                Text("当前目录")
            }

            Section {
                if currentPath != "/" {
                    Button {
                        navigate(to: parentPath(of: currentPath))
                    } label: {
                        Label("上一级", systemImage: "arrow.turn.left.up")
                    }
                }
                if loading {
                    HStack { ProgressView(); Text("读取中…").foregroundStyle(.secondary) }
                }
                ForEach(entries.filter { $0.hasSuffix("/") }, id: \.self) { dir in
                    Button {
                        let name = String(dir.dropLast())
                        navigate(to: currentPath == "/" ? "/\(name)" : "\(currentPath)/\(name)")
                    } label: {
                        Label(String(dir.dropLast()), systemImage: "folder")
                    }
                }
            } header: {
                Text("子目录")
            }
        }
        .navigationTitle("选择项目目录")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("选用此目录") { Task { await confirm() } }
                    .disabled(!canConfirm)
            }
        }
        .task { await start() }
    }

    private var canConfirm: Bool {
        !currentPath.isEmpty && !loading && currentPath != "/"
    }

    private func parentPath(of path: String) -> String {
        let components = path.split(separator: "/")
        if components.count <= 1 { return "/" }
        return "/" + components.dropLast().joined(separator: "/")
    }

    private func sshService() async -> SSHService? {
        guard let secret = appState.hostSecret(for: host) else {
            errorMessage = "找不到该主机的凭据,请到设置里重新保存。"
            return nil
        }
        return await appState.sshSessions.service(for: host, secret: secret)
    }

    private func start() async {
        guard let ssh = await sshService() else { return }
        loading = true
        defer { loading = false }
        do {
            let home = try await ssh.run("echo $HOME", cwd: nil, timeout: 15)
            let path = home.output.trimmingCharacters(in: .whitespacesAndNewlines)
            await load(path: path.isEmpty ? "/" : path, ssh: ssh)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func navigate(to path: String) {
        Task {
            guard let ssh = await sshService() else { return }
            await load(path: path, ssh: ssh)
        }
    }

    private func load(path: String, ssh: SSHService) async {
        loading = true
        defer { loading = false }
        do {
            let result = try await ssh.run("ls -1Ap \(shellQuoted(path)) | head -300", cwd: nil, timeout: 20)
            guard result.succeeded else {
                errorMessage = "无法读取目录:\(result.output.prefix(120))"
                return
            }
            errorMessage = nil
            currentPath = path
            entries = result.output
                .split(separator: "\n")
                .map(String.init)
                .filter { !$0.isEmpty }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func confirm() async {
        guard let ssh = await sshService() else { return }
        var gitRoot: String?
        if let result = try? await ssh.run(
            "git -C \(shellQuoted(currentPath)) rev-parse --show-toplevel", cwd: nil, timeout: 15
        ), result.succeeded {
            let root = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            if !root.isEmpty { gitRoot = root }
        }
        let name = currentPath.split(separator: "/").last.map(String.init) ?? currentPath
        let workspace = Workspace(
            hostID: host.id, name: name, remotePath: currentPath, gitRoot: gitRoot
        )
        db.upsertWorkspace(workspace)
        onCreated?(workspace)
        dismiss()
    }
}
