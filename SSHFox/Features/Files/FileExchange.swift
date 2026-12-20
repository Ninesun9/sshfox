import SwiftUI

enum FileExchange: Identifiable {
    case collect(String)
    case store(RemoteFileEntry)

    var id: String {
        switch self {
        case .collect(let path): return "collect:" + path
        case .store(let entry): return "store:" + entry.path
        }
    }

    static func peers(of host: SSHHost, among hosts: [SSHHost]) -> [SSHHost] {
        CacheFolder.sendTargets(from: hosts, excluding: host.id).filter {
            $0.hostname.lowercased() != host.hostname.lowercased() || $0.port != host.port ||
            $0.jumpHostID != host.jumpHostID || $0.isLocal != host.isLocal
        }
    }

    static func eligible(_ profile: ResourceProfile, bytes: UInt64, now: Date) -> Bool {
        guard profile.excluded != true, (profile.daysLeft(now: now) ?? 1) > 0 else { return false }
        return profile.trafficGiB.map { Double($0) >= Double(bytes) / 1073741824 } ?? true
    }

    static func visible(_ entries: [RemoteFileEntry], query: String) -> [RemoteFileEntry] {
        RemoteFileEntry.sorted(entries.filter {
            $0.kind == .file && !$0.isHidden && !$0.name.contains("/") &&
            (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query))
        })
    }

    // 缓存目录可能尚未创建。仅查看最近已存在的父目录，不在探测时创建目录。
    static func probe(_ cache: String) -> String {
        let quoted = cache.hasPrefix("~/") ? #""$HOME"/"# + shellQuoted(String(cache.dropFirst(2))) : shellQuoted(cache)
        return """
        (
        export LC_ALL=C
        folder=\(quoted)
        while [ ! -d "$folder" ]; do
          [ -n "$folder" ] && [ "$folder" != "/" ] && [ ! -e "$folder" ] && [ ! -L "$folder" ] || exit 1
          folder=${folder%/*}
          [ -n "$folder" ] || folder=/
        done
        df -Pk "$folder" | awk 'NR==2 {print "SSHFoxFree|" $4}'
        )
        """
    }

    static func freeBytes(_ output: String) -> UInt64? {
        guard let line = output.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("SSHFoxFree|") }),
              let blocks = UInt64(line.dropFirst("SSHFoxFree|".count)), blocks <= UInt64.max / 1024 else { return nil }
        return blocks * 1024
    }
}

private struct PeerResult: Identifiable {
    let host: SSHHost
    var files: [RemoteFileEntry] = []
    var free: UInt64?
    var issue: String?
    var id: UUID { host.id }
}

struct FileExchangeSheet: View {
    @ObservedObject var model: FileBrowserModel
    let action: FileExchange
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss
    @State private var results: [PeerResult] = []
    @State private var query = ""
    @State private var loading = true
    @State private var generation = 0

    var body: some View {
        NavigationStack {
            List {
                switch action {
                case .collect(let path):
                    Section {
                        TextField("搜索文件或服务器", text: $query)
                        Text("取回到「\(model.host.name)」\(path)").font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(results) { result in
                        let matches = FileExchange.visible(result.files, query: result.host.name.localizedCaseInsensitiveContains(query) ? "" : query)
                        if !matches.isEmpty || query.isEmpty {
                            Section(result.host.name) {
                                if let issue = result.issue { Text(issue).foregroundStyle(.secondary) }
                                else if matches.isEmpty { Text("没有可取回的文件").foregroundStyle(.secondary) }
                                ForEach(matches) { file in
                                    HStack {
                                        VStack(alignment: .leading) {
                                            Text(file.name)
                                            if let size = file.size { Text(RemotePath.formatBytes(size)).font(.caption).foregroundStyle(.secondary) }
                                        }
                                        Spacer()
                                        Button("取回") {
                                            model.collect(file, from: result.host, into: path)
                                            dismiss()
                                        }.buttonStyle(.bordered)
                                    }
                                }
                            }
                        }
                    }
                    if !loading && !query.isEmpty && !results.contains(where: {
                        !FileExchange.visible($0.files, query: $0.host.name.localizedCaseInsensitiveContains(query) ? "" : query).isEmpty
                    }) { Text("没有匹配的文件") }
                case .store(let entry):
                    Section("自动选存储") {
                        Text(entry.name).font(.headline)
                        if let size = entry.size { Text(RemotePath.formatBytes(size)) }
                        if !loading {
                            if let best = results.filter({ $0.free != nil }).max(by: { ($0.free ?? 0) < ($1.free ?? 0) }),
                               let free = best.free {
                                Label(best.host.name, systemImage: "externaldrive.fill").font(.headline)
                                Text(best.host.cacheFolder)
                                Text("可用空间最多 · " + RemotePath.formatBytes(free))
                                if let note = db.resources[best.id]?.renewal(now: Date()) { Text(note) }
                                if db.resources[best.id]?.trafficGiB == nil { Text("目标剩余流量未知").foregroundStyle(.secondary) }
                                Button("发送到「\(best.host.name)」") {
                                    model.store(entry, on: best.host)
                                    dismiss()
                                }.buttonStyle(.borderedProminent)
                            } else { Text("没有合适的目标，请检查下方原因。") }
                        }
                    }
                    let skipped = results.filter { $0.issue != nil }
                    if !skipped.isEmpty {
                        Section("已跳过") {
                            ForEach(skipped) { LabeledContent($0.host.name, value: $0.issue ?? "") }
                        }
                    }
                }
                if loading { ProgressView("正在检查其他主机…") }
                else if results.isEmpty { Text("还没有其他可用主机") }
                Text("仅处理单个普通文件。经当前设备临时中转，需留出一个文件的空间。保留原件，同名自动改名。").font(.caption).foregroundStyle(.secondary)
            }
            .navigationTitle("跨服务器文件")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("刷新") { generation += 1 }.disabled(loading) }
            }
            .task(id: generation) { await load() }
        }.macSheetFrame()
    }

    @MainActor private func load() async {
        loading = true
        results = []
        #if os(macOS)
        let candidates: [SSHHost]
        switch action {
        case .collect: candidates = db.agentHosts
        case .store: candidates = [.local] + db.fleetHosts
        }
        #else
        let candidates = db.agentHosts
        #endif
        let peers = FileExchange.peers(of: model.host, among: candidates)
        await withTaskGroup(of: PeerResult.self) { group in
            for (index, host) in peers.enumerated() {
                if index >= 3, let result = await group.next() { results.append(result) }
                guard !Task.isCancelled else { return }
                group.addTask { await inspect(host) }
            }
            for await result in group { results.append(result) }
        }
        results.sort { $0.host.name.localizedStandardCompare($1.host.name) == .orderedAscending }
        loading = false
    }

    @MainActor private func inspect(_ host: SSHHost) async -> PeerResult {
        guard !Task.isCancelled, let live = db.host(id: host.id), SSHSessionManager.sameEndpoint(live, host),
              live.cacheFolder == host.cacheFolder else { return PeerResult(host: host, issue: "配置已变更") }
        if case .store(let entry) = action {
            guard let bytes = entry.size, FileExchange.eligible(db.resources[host.id] ?? ResourceProfile(), bytes: bytes, now: Date())
            else { return PeerResult(host: host, issue: "已排除、到期或流量不足") }
        }
        guard let secret = app.hostSecret(for: live) else { return PeerResult(host: host, issue: "缺少凭据") }
        switch action {
        case .collect:
            let service = await app.sshSessions.fileService(for: live, secret: secret)
            do {
                let files = try await service.listDirectory(live.cacheFolder)
                return PeerResult(host: live, files: FileExchange.visible(files, query: ""))
            } catch RemoteFileError.notFound { return PeerResult(host: live, issue: "尚无缓存目录") }
            catch { return PeerResult(host: live, issue: "读取失败，请检查连接和权限") }
        case .store(let entry):
            let lane = UUID()
            let service = await app.sshSessions.agentService(for: live, secret: secret, taskID: lane)
            let result = try? await service.run(FileExchange.probe(live.cacheFolder), cwd: nil, timeout: 15)
            await app.sshSessions.releaseAgentService(taskID: lane)
            guard let result, result.succeeded, let free = FileExchange.freeBytes(result.output) else {
                return PeerResult(host: live, issue: "无法核实缓存盘容量")
            }
            guard let size = entry.size, free > size else { return PeerResult(host: live, issue: "空间不足") }
            return PeerResult(host: live, free: free)
        }
    }
}
