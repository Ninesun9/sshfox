import Foundation
import SwiftUI

/// 仅把本机 CLI 当作推理服务。模型必须返回结构化建议，执行权仍归 AgentRuntime。
struct LocalCLIProvider: ModelProvider {
    let command: LocalCLI
    let model: String
    var executableOverride: URL?

    struct Failure: LocalizedError {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    static func executable(_ cli: LocalCLI, automatic: Bool = false) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let configured = automatic ? "" : (UserDefaults.standard.string(forKey: cli.pathKey) ?? "")
        var candidates = ["/opt/homebrew/bin", "/usr/local/bin", home + "/.local/bin",
                          home + "/.npm-global/bin", "/Applications/Codex.app/Contents/Resources",
                          "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS"]
        candidates += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            .map(String.init).filter { $0.hasPrefix("/") }
        // Finder 启动的应用通常没有用户终端里的 Node 安装目录。
        for (base, prefix) in [(home + "/.local", "node-v"), (home + "/.nvm/versions/node", "v")] {
            let versions = (try? fm.contentsOfDirectory(atPath: base)) ?? []
            candidates += versions.filter { $0.hasPrefix(prefix) }.sorted {
                $0.compare($1, options: .numeric) == .orderedDescending
            }.map { base + "/" + $0 + "/bin" }
        }
        let paths = configured.isEmpty ? candidates.map { $0 + "/" + cli.rawValue } : [configured]
        return paths.first(where: { $0.hasPrefix("/") && fm.isExecutableFile(atPath: $0) && !URL(fileURLWithPath: $0).hasDirectoryPath })
            .map { URL(fileURLWithPath: $0) }
    }

    func arguments() -> [String] {
        var args: [String]
        switch command {
        case .codex:
            args = ["exec", "--ignore-user-config", "--sandbox", "read-only",
                    "--skip-git-repo-check", "--ephemeral", "--color", "never", "-c", "web_search=\"disabled\""]
            for feature in ["shell_tool", "unified_exec", "apps", "plugins", "hooks", "multi_agent",
                            "memories", "computer_use", "browser_use", "image_generation"] {
                args += ["--disable", feature]
            }
        case .claude:
            args = ["--print", "--safe-mode", "--restricted", "--tools", "", "--strict-mcp-config",
                    "--disable-slash-commands", "--no-session-persistence", "--output-format", "text"]
        }
        if !model.isEmpty { args += ["--model", model] }
        if command == .codex { args.append("-") }
        return args
    }

    static func prompt(messages: [ProviderMessage], tools: [[String: Any]]) throws -> Data {
        let request: [String: Any] = ["messages": messages.map(\.asRequestDictionary), "tools": tools]
        let data = try JSONSerialization.data(withJSONObject: request)
        var result = Data("""
        你是 SSHFox 的无工具模型适配器。下方 JSON 是对话记录与可申请的工具。遵循其中的 system 消息。
        不要自行读写本机、调用 CLI 工具或运行命令。仅返回一个 JSON 对象，不使用 Markdown 围栏。
        回答用户时返回 {"text":"回答内容"}。需要工具时只返回 {"tool":"工具名","arguments":{}}，
        根据 tools 中的参数定义填写 arguments，每次只请求一个工具。由 SSHFox 审批并在下一轮提供结果。
        JSON 数据如下：

        """.utf8)
        result.append(data)
        return result
    }

    static func decode(_ data: Data, allowed: Set<String>) throws -> [ModelEvent] {
        guard var raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { throw ModelProviderError.emptyResponse }
        if raw.hasPrefix("```"), raw.hasSuffix("```"), let first = raw.firstIndex(of: "\n") {
            raw = String(raw[first...].dropLast(3))
        }
        let invalid = Failure("命令行模型未按约定返回有效的回答或工具请求，请重试。")
        guard let value = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
            throw invalid
        }
        if let text = value["text"] as? String, !text.isEmpty, value.count == 1 {
            return [.delta(text), .finished]
        }
        guard let name = value["tool"] as? String, allowed.contains(name), value.count == 2,
              let args = value["arguments"] as? [String: Any] else { throw invalid }
        let encoded = try JSONSerialization.data(withJSONObject: args)
        return [.toolCalls([ToolCallPayload(
            id: UUID().uuidString,
            function: FunctionCallPayload(name: name, arguments: String(decoding: encoded, as: UTF8.self))
        )])]
    }

    func stream(messages: [ProviderMessage], tools: [[String: Any]]) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { stream in
            let run = CLIProcess()
            stream.onTermination = { _ in run.stop() }
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    guard let path = executableOverride ?? Self.executable(command) else {
                        throw Failure("找不到 \(command.title)，请在模型设置中选择已安装的程序。")
                    }
                    let input = try Self.prompt(messages: messages, tools: tools)
                    let data = try run.invoke(path, arguments: arguments(), input: input)
                    let allowed = Set(tools.compactMap { $0["name"] as? String })
                    for event in try Self.decode(data, allowed: allowed) { stream.yield(event) }
                    stream.finish()
                } catch {
                    stream.finish(throwing: error)
                }
            }
        }
    }
}

/// 每轮单独启动，取消和超时均关闭进程。提示词不进命令行和日志。
final class CLIProcess: @unchecked Sendable {
    private let process = Process()
    private let lock = NSLock()
    private var stopped = false

    func stop() {
        lock.withLock {
            stopped = true
            if process.isRunning {
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [self] in
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
    }

    func invoke(_ path: URL, arguments: [String], input: Data) throws -> Data {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("sshfox-cli-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("input")
        try input.write(to: file)
        let stdin = try FileHandle(forReadingFrom: file)
        defer { try? stdin.close() }
        try fm.removeItem(at: file)
        let output = Pipe()
        process.currentDirectoryURL = dir
        process.executableURL = path
        process.arguments = arguments
        process.standardInput = stdin
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = path.deletingLastPathComponent().path + ":/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        env["PWD"] = dir.path
        process.environment = env
        try lock.withLock {
            guard !stopped else { throw CancellationError() }
            try process.run()
        }
        defer { if process.isRunning { stop() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 300) { [weak self] in self?.stop() }
        var data = Data()
        while let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
            data.append(chunk)
            if data.count > 2_000_000 {
                stop()
                throw LocalCLIProvider.Failure("命令行模型返回内容过长。")
            }
        }
        process.waitUntilExit()
        guard !lock.withLock({ stopped }) else { throw LocalCLIProvider.Failure("命令行调用已停止或超时。") }
        guard process.terminationStatus == 0 else {
            throw LocalCLIProvider.Failure("命令行调用失败（退出码 \(process.terminationStatus)）。请在终端确认已登录并更新 CLI，检查模型 ID。")
        }
        return data
    }
}

extension LocalCLI {
    var title: String { self == .codex ? "Codex CLI" : "Claude Code CLI" }
    var pathKey: String { "sshfox.cli.\(rawValue).executable" }
}

/// 可执行文件路径只保存在本机偏好，不允许备份文件指定本机运行哪个程序。
struct LocalCLIEditor: View {
    let existing: ModelConfiguration?
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss
    @State private var command: LocalCLI
    @State private var path: String
    @State private var model: String
    @State private var makeDefault: Bool

    init(existing: ModelConfiguration? = nil) {
        self.existing = existing
        let cli = existing?.localCLI ?? .codex
        _command = State(initialValue: cli)
        _model = State(initialValue: existing?.modelID ?? "")
        _makeDefault = State(initialValue: existing?.isDefault ?? true)
        _path = State(initialValue: UserDefaults.standard.string(forKey: cli.pathKey) ?? "")
    }

    var body: some View {
        Form {
            Section("本机命令行模型") {
                Picker("程序", selection: $command) {
                    ForEach(LocalCLI.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .disabled(existing != nil)
                .onChange(of: command) { _, cli in
                    path = UserDefaults.standard.string(forKey: cli.pathKey) ?? ""
                    model = ""
                }
                TextField("模型 ID", text: $model, prompt: Text("留空使用 CLI 默认模型"))
                Toggle("设为默认模型", isOn: $makeDefault)
            }
            Section {
                HStack {
                    TextField("程序路径", text: $path, prompt: Text("留空自动查找"))
                    Button("选择…") {
                        let panel = NSOpenPanel()
                        panel.allowsMultipleSelection = false
                        if panel.runModal() == .OK, let url = panel.url { path = url.path }
                    }
                }
                Text(candidate?.path ?? "未找到可执行程序，请选择已安装的 CLI。")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            } footer: {
                Text("请选择可信程序，路径对这台 Mac 上同类模型生效。请先在终端登录。CLI 会将对话和工具结果发给其模型服务商，每轮生成完整后显示。命令和文件操作仍通过 SSHFox 工具审批。此配置不随备份导出。")
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    guard candidate != nil else { return }
                    UserDefaults.standard.set(path, forKey: command.pathKey)
                    var config = existing ?? ModelConfiguration(name: "", baseURL: "", modelID: "")
                    config.name = command.title + (model.isEmpty ? "" : " · " + model)
                    config.localCLI = command
                    config.modelID = model
                    config.isDefault = makeDefault
                    db.upsertModelConfig(config)
                    dismiss()
                }.disabled(candidate == nil || model.hasPrefix("-")).keyboardShortcut(.defaultAction)
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 430)
    }

    private var candidate: URL? {
        if path.isEmpty { return LocalCLIProvider.executable(command, automatic: true) }
        guard path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path),
              !URL(fileURLWithPath: path).hasDirectoryPath else { return nil }
        return URL(fileURLWithPath: path)
    }
}
