import SwiftUI
import Foundation

/// 无界面的标准输入输出服务。只读本机快照，不创建 AppState，不连接 SSH。
struct StatusMCP {
    static let grantsFile = "mcp-access.json"
    let directory: URL
    private var initialized = false

    init(directory: URL) { self.directory = directory }

    static func serve() {
        var server = StatusMCP(directory: JSONStore.baseDirectory)
        while let line = readLine() {
            autoreleasepool {
                if let result = server.reply(to: Data(line.utf8)),
                   let encoded = try? JSONSerialization.data(withJSONObject: result) {
                    FileHandle.standardOutput.write(encoded + Data([10]))
                }
            }
        }
    }

    /// 每个工具请求现读授权文件，关闭后已启动的客户端立即失去读取权限。
    func grants() -> Set<UUID> {
        (try? load(Self.grantsFile, default: Set<UUID>())) ?? []
    }

    private func load<T: Decodable>(_ name: String, default fallback: T) throws -> T {
        let file = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return fallback }
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: file))
    }

    private static let tools = [
        "list_task_status": "读取已授权主机上的任务编号、最后保存的状态和时间。数据可能过期。",
        "list_run_snapshots": "读取已授权主机的最后采集时间、后台任务状态、tmux 数量与外部智能体状态推测。不会刷新服务器。"
    ]

    mutating func reply(to data: Data) -> [String: Any]? {
        var id: Any = NSNull()
        func error(_ code: Int, _ message: String) -> [String: Any] {
            ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
        }
        func result(_ payload: [String: Any]) -> [String: Any] {
            ["jsonrpc": "2.0", "id": id, "result": payload]
        }
        guard data.count <= 65536 else { return error(-32600, "请求过大") }
        guard let parsed = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        else { return error(-32700, "JSON 无法解析") }
        guard let request = parsed as? [String: Any], request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String else { return error(-32600, "请求格式不正确") }
        guard let requestID = request["id"] else { return nil }
        guard requestID is Int || requestID is String else { return error(-32600, "请求编号无效") }
        id = requestID
        let params = request["params"] as? [String: Any] ?? [:]
        if method == "ping" { return result([:]) }
        if method == "initialize" {
            let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
            guard let requested = params["protocolVersion"] as? String else {
                return error(-32602, "缺少协议版本")
            }
            initialized = true
            return result([
                "protocolVersion": versions.contains(requested) ? requested : versions[0],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "sshfox-status", "version": "1.0"]
            ])
        }
        guard initialized else { return error(-32002, "请先初始化") }
        switch method {
        case "tools/list":
            let tools: [[String: Any]] = Self.tools.keys.sorted().map { key in
                ["name": key, "description": Self.tools[key]!,
                 "inputSchema": ["type": "object", "properties": [:], "additionalProperties": false] as [String: Any],
                 "annotations": ["readOnlyHint": true, "openWorldHint": false]]
            }
            return result(["tools": tools])
        case "tools/call":
            guard let name = params["name"] as? String, Self.tools[name] != nil,
                  params["arguments"] == nil || (params["arguments"] as? [String: Any])?.isEmpty == true
            else { return error(-32602, "工具或参数无效") }
            do {
                let rows = try snapshot(tasks: name == "list_task_status")
                let json = try JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys])
                return result(["content": [["type": "text", "text": String(decoding: json, as: UTF8.self)]]])
            } catch {
                return result(["isError": true, "content": [["type": "text", "text": "无法读取状态，请在 SSHFox 检查本机数据。"]]])
            }
        default:
            return error(-32601, "不支持此方法")
        }
    }

    /// 只用明确列出的字段构造输出。主机名、任务标题、屏幕文本和命令均不向外提供。
    private func snapshot(tasks: Bool) throws -> [[String: Any]] {
        let granted = grants()
        guard !granted.isEmpty else { return [] }
        let hosts = try load("hosts.json", default: [SSHHost]())
        let visible = granted.intersection(Set(hosts.map(\.id)).union([SSHHost.localID]))
        let dates = ISO8601DateFormatter()
        if tasks {
            let workspaces = try load("workspaces.json", default: [Workspace]())
            var locations: [UUID: UUID] = [:]
            for ws in workspaces where visible.contains(ws.hostID) { locations[ws.id] = ws.hostID }
            let records = try load("tasks.json", default: [TaskRecord]())
            return records.compactMap { task in
                guard let host = locations[task.workspaceID] else { return nil }
                return ["hostID": host.uuidString, "taskID": task.id.uuidString,
                        "status": task.status.rawValue, "updatedAt": dates.string(from: task.updatedAt)]
            }
        }
        let records = try load("probes.json", default: [HostProbeRecord]())
        return records.filter { visible.contains($0.hostID) }.map { record in
            let state = record.snapshot
            return ["hostID": record.hostID.uuidString, "checkedAt": dates.string(from: state.checkedAt),
                    "complete": state.complete, "tmuxAvailable": state.tmuxAvailable,
                    "sessions": state.sessions.count, "jobs": state.jobs.map { $0.state.rawValue },
                    "agents": state.agents.map { ["kind": $0.kind.rawValue, "estimatedState": $0.state.rawValue] }]
        }
    }
}

struct StatusMCPSettings: View {
    @EnvironmentObject private var db: AppDatabase
    @State private var granted = Set<UUID>()
    @State private var failure: String?
    @State private var copied = false

    var body: some View {
        Form {
            Section {
                ForEach(db.agentHosts) { host in
                    Toggle(host.name, isOn: Binding(
                        get: { granted.contains(host.id) },
                        set: { on in
                            var next = granted.intersection(Set(db.agentHosts.map(\.id)))
                            if on { next.insert(host.id) } else { next.remove(host.id) }
                            save(next)
                        }
                    ))
                }
                if !granted.isEmpty {
                    Button("撤销全部授权", role: .destructive) { save([]) }
                }
                if let failure { Text(failure).foregroundStyle(.red) }
            } header: {
                Text("允许本机 MCP 客户端查询状态")
            } footer: {
                Text("默认不共享。授权对所有能启动此程序的本机客户端生效。只返回编号、任务状态与上次采集的运行概览，不提供主机名、标题、命令、终端内容或凭据。外部模型可能收到这些状态。")
            }
            Section {
                Text(configuration).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Button(copied ? "已复制" : "复制 MCP 配置") {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(configuration, forType: .string)
                }
            } header: {
                Text("标准输入输出连接")
            } footer: {
                Text("将该条目合并进客户端的 MCP 配置。查询使用本机最后保存的数据，即使 SSHFox 已退出也不会连接服务器。")
            }
        }
        .formStyle(.grouped)
        .onAppear { granted = StatusMCP(directory: JSONStore.baseDirectory).grants() }
    }

    private var configuration: String {
        let spec: [String: Any] = ["command": Bundle.main.executablePath ?? "", "args": ["--sshfox-mcp"]]
        let json = try? JSONSerialization.data(withJSONObject: ["mcpServers": ["sshfox": spec]],
                                               options: [.prettyPrinted, .withoutEscapingSlashes])
        return String(decoding: json ?? Data(), as: UTF8.self)
    }

    private func save(_ ids: Set<UUID>) {
        do {
            let url = JSONStore.baseDirectory.appendingPathComponent(StatusMCP.grantsFile)
            try JSONEncoder().encode(ids).write(to: url, options: .atomic)
            granted = ids
            failure = nil
        } catch {
            failure = "未能保存授权，原设置仍然有效。"
        }
    }
}
