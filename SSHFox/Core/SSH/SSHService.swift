import Foundation

struct CommandResult: Sendable {
    let output: String
    let exitCode: Int
    var succeeded: Bool { exitCode == 0 }
}

enum TerminalInput: Sendable {
    case data(Data)
    case resize(columns: Int, rows: Int)
}

enum SSHServiceError: LocalizedError {
    case notConnected
    case authenticationFailed(String)
    case connectionFailed(String)
    case invalidCommandResponse(String)
    case commandTimedOut(String)
    case invalidPrivateKey(String)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "尚未连接到远程主机。"
        case .authenticationFailed(let detail):
            return "SSH 认证失败:\(detail)"
        case .connectionFailed(let detail):
            return "无法连接远程主机:\(detail)"
        case .invalidCommandResponse(let detail):
            return "SSH 命令响应不完整:\(detail)"
        case .commandTimedOut(let cmd):
            return "命令执行超时:\(cmd.prefix(80))"
        case .invalidPrivateKey(let detail):
            return "私钥无法解析:\(detail)"
        }
    }
}

/// SSH 抽象。UI 与工具层只依赖这个协议,Citadel 相关代码全部隔离在 CitadelSSHService。
protocol SSHService: AnyObject, Sendable {
    /// 在远程主机执行命令,stdout/stderr 合并返回,并带真实退出码。
    /// - Parameters:
    ///   - command: 原始命令
    ///   - cwd: 工作目录(可空)
    ///   - timeout: 客户端侧超时秒数
    func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult
    /// 启动一个持续的交互式 PTY shell，直到输入流结束或连接断开。
    func runTerminal(
        inputs: AsyncStream<TerminalInput>,
        onOutput: @escaping @Sendable (Data) async -> Void
    ) async throws
    func disconnect() async
}

extension SSHService {
    func run(_ command: String, cwd: String? = nil) async throws -> CommandResult {
        try await run(command, cwd: cwd, timeout: 60)
    }
}

/// Shell 单引号安全转义。
func shellQuoted(_ s: String) -> String {
    "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
