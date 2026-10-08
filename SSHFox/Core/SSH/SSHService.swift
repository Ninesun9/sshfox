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

// MARK: - 命令失败的分类

/// 一条命令执行失败之后该怎么处置。
///
/// ## 为什么需要它
///
/// 曾经 `CitadelSSHService.run()` 的 catch-all 把所有非 `SSHServiceError` 一律当成
/// "连接中断",**并且丢掉当前连接**。但落进那里的至少有四类错误,其中三类**连接是好的**:
///
/// | 错误 | 连接状态 |
/// |---|---|
/// | 取消(用户切屏、退出页面、超时分支) | 好的 |
/// | 命令跑完了但非零退出(常见于生成的命令有 shell 语法错误) | 好的 |
/// | 输出超过底层库上限 | 好的 |
/// | 真正的传输故障 | 死了 |
///
/// 把前三类当连接故障有两个后果,都在真实使用里咬过人:
///
/// 1. **给模型的信息是假的**——告诉它"连接中断,请重试",它就会重试,白烧 token
/// 2. **摧毁一条健康的连接**——下一条命令必须重连,会话抖动,失败级联
///
/// 实测过的一次级联:命令超时 → 一条正常退出码 2 的命令被报成连接中断 → 连接被丢 →
/// 重连后又断在命令中途 → 28 分钟后整个任务死掉。
enum ExecFailure: Equatable {
    /// 取消。原样往上抛,不要包装成故障。
    case cancelled
    /// 命令确实执行了,以这个码退出。
    case commandExited(Int)
    /// 输出超过单次上限。
    case outputTooLarge
    /// 真正的传输层故障。
    case transport(String)

    /// 是否该丢弃当前连接。**只有真正的传输故障需要。**
    var shouldDropConnection: Bool {
        if case .transport = self { return true }
        return false
    }
}

/// 让"带退出码的命令失败"可被识别。
///
/// 用协议而不是直接匹配 Citadel 的具体类型,是为了让分类逻辑能在**不 import Citadel**
/// 的情况下单测——测试里自己造一个符合本协议的类型就行。
protocol CommandExitReporting {
    var reportedExitCode: Int { get }
}

/// 同上,标记"输出过大"。
protocol OutputTooLargeReporting {}

enum ExecFailureClassifier {
    /// 纯函数。Citadel 专属类型的映射由 `CitadelSSHService` 在调用前补上。
    static func classify(_ error: Error) -> ExecFailure {
        if error is CancellationError { return .cancelled }
        if let exit = error as? CommandExitReporting {
            return .commandExited(exit.reportedExitCode)
        }
        if error is OutputTooLargeReporting { return .outputTooLarge }
        return .transport(String(describing: error))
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
