import Foundation

struct CommandResult: Sendable {
    let output: String
    let exitCode: Int
    var succeeded: Bool { exitCode == 0 }

    /// 本机与 SSH 命令共用显示规则。传输层各自限制接收量。
    static let maxOutputBytes = 200_000

    static func captured(_ text: String, exitCode: Int) -> CommandResult {
        var output = text
        if output.hasSuffix("\n") { output.removeLast() }
        if output.utf8.count > maxOutputBytes {
            let notice = "\n…[输出过长,已截断]"
            var remaining = maxOutputBytes - notice.utf8.count
            // 保留原有字符数上限，同时按完整字符扣减 UTF-8 字节预算。
            let prefix = output.prefix(maxOutputBytes / 2).prefix { character in
                remaining -= character.utf8.count
                return remaining >= 0
            }
            output = String(prefix) + notice
        }
        return CommandResult(output: output, exitCode: exitCode)
    }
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

/// 命令执行与超时的赛跑结果。
enum ExecRace<T> {
    /// 执行侧先完成(它抛出的错误由调用方继续分类)。
    case value(T)
    /// 超时先到。`value` 是执行侧被解除阻塞后可能带回来的东西:半截输出,
    /// 也可能是刚好跑完的完整输出。
    case timedOut(T?)
}

/// 让一条命令与「超时」赛跑。
///
/// `onTimeout` 负责解除执行侧的阻塞(SSH 上是关闭底层连接——`executeCommand` 不保证响应
/// `Task.cancel()`)。它一旦被调用,结果**必须**是 `.timedOut`:执行侧被解除阻塞后很可能
/// 抢先返回半截输出,谁先被任务组排到不能决定报什么错。
enum ExecTimeoutRace {
    static func run<T: Sendable>(
        timeout: TimeInterval,
        exec: @escaping @Sendable () async throws -> T,
        onTimeout: @escaping @Sendable () async -> Void
    ) async throws -> ExecRace<T> {
        let fired = TimeoutFlag()
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await exec() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                // 先置位、再解除执行侧的阻塞:执行侧被解除阻塞后很可能抢先返回半截输出,
                // 标志必须在那之前就为真,否则「谁先被任务组排到」就会决定报什么错。
                fired.set()
                await onTimeout()
                throw SSHServiceError.commandTimedOut("")
            }
            do {
                guard let first = try await group.next() else {
                    throw SSHServiceError.connectionFailed("命令执行任务意外结束")
                }
                group.cancelAll()
                return fired.value ? .timedOut(first) : .value(first)
            } catch {
                group.cancelAll()
                // 超时任务抛的 commandTimedOut、执行侧被关连接后抛的传输错误,
                // 只要超时已经触发,一律按超时处理——不能把超时伪装成「连接中断」。
                if fired.value { return .timedOut(nil) }
                throw error
            }
        }
    }
}

/// 超时是否已经触发。两个子任务共享,谁读到都必须是同一个答案。
private final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func set() { lock.withLock { fired = true } }
    var value: Bool { lock.withLock { fired } }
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

// MARK: - 文件管理(SFTP)

/// 远端目录里的一项。
struct RemoteFileEntry: Identifiable, Hashable, Sendable {
    enum Kind: Sendable {
        case directory
        case file
        case symlink
        case other
    }

    var id: String { path }
    let name: String
    /// 绝对路径(父目录已经 realpath 过)。
    let path: String
    let kind: Kind
    let size: UInt64?
    let modifiedAt: Date?
    /// POSIX 权限位(含文件类型位)。
    let permissions: UInt32?

    var isDirectory: Bool { kind == .directory }
    var isHidden: Bool { name.hasPrefix(".") }

    /// 从 POSIX mode 的类型位推断。SFTP v3 的 readdir 返回的是 lstat 结果,
    /// 符号链接会被如实标成链接,而不是它指向的东西。
    static func kind(fromPermissions mode: UInt32?) -> Kind {
        guard let mode else { return .other }
        switch mode & 0o170000 {
        case 0o040000: return .directory
        case 0o100000: return .file
        case 0o120000: return .symlink
        default: return .other
        }
    }

    /// 目录在前,然后按名字的自然顺序(`file2` 排在 `file10` 前面)。
    static func sorted(_ entries: [RemoteFileEntry]) -> [RemoteFileEntry] {
        entries.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// 拼接子路径。父路径是 `/` 时不能变成 `//x`。
    static func join(_ parent: String, _ name: String) -> String {
        parent.hasSuffix("/") ? parent + name : parent + "/" + name
    }
}

/// 文件操作失败。分清「连接好的、服务器拒绝了这次操作」与「连接断了」:
/// 前者只需要给用户看原因,后者要丢连接、下次重建(同 `ExecFailure` 的思路)。
enum RemoteFileError: LocalizedError {
    case notFound(String)
    case permissionDenied(String)
    case alreadyExists(String)
    case operationFailed(String)
    case connectionLost(String)

    var errorDescription: String? {
        switch self {
        case .notFound(let path): return "找不到:\(path)"
        case .permissionDenied(let path): return "没有权限:\(path)"
        case .alreadyExists(let path): return "已存在同名项目:\(path)"
        case .operationFailed(let detail): return "操作失败:\(detail)"
        case .connectionLost(let detail): return "文件连接已断开,请重试。\(detail)"
        }
    }
}

/// 文件管理用的接口。和 `SSHService` 分开,是为了不让每个 `SSHService` 的实现
/// (包括测试替身)都得补一套 SFTP;目前只有 `CitadelSSHService` 同时实现两者。
///
/// 路径都是远端路径;以 `~/` 开头的由实现负责展开。
protocol RemoteFileService: AnyObject, Sendable {
    /// 解析成绝对路径(展开 `~`、去掉 `..`、解开符号链接)。
    func realPath(_ path: String) async throws -> String
    /// 列出目录。返回的 entries 不含 `.` 与 `..`,未排序。
    func listDirectory(_ path: String) async throws -> [RemoteFileEntry]
    /// 跟随符号链接查询类型。点到一个链接时才用,列目录时不逐个查。
    func itemKind(_ path: String) async throws -> RemoteFileEntry.Kind
    func exists(_ path: String) async throws -> Bool
    /// 下载到本地文件。`progress` 参数是已传输字节数。
    func download(
        _ remotePath: String, to localURL: URL,
        progress: @escaping @Sendable (UInt64) -> Void
    ) async throws
    /// 上传本地文件。目标已存在且 `overwrite` 为假时抛 `alreadyExists`。
    func upload(
        from localURL: URL, to remotePath: String, overwrite: Bool,
        progress: @escaping @Sendable (UInt64) -> Void
    ) async throws
    /// 建一层目录。`permissions` 为 nil 时按服务器 umask。
    func createDirectory(_ path: String, permissions: UInt32?) async throws
    /// 删除文件或**空**目录。不做递归删除:手机上一指误触删掉一棵目录树,代价太大。
    func remove(_ path: String, isDirectory: Bool) async throws
    func rename(_ path: String, to newPath: String) async throws
}

extension RemoteFileService {
    func createDirectory(_ path: String) async throws {
        try await createDirectory(path, permissions: nil)
    }
}

/// 仅文件管理页面使用，普通附件和中转仍走一次性传输。
protocol BrowserFileService: RemoteFileService {
    func resumeDownload(_ path: String, to url: URL, checkpoint: FileCheckpoint,
                        progress: @escaping @Sendable (UInt64) -> Void) async throws
    func resumeUpload(from url: URL, to path: String, checkpoint: FileCheckpoint,
                      progress: @escaping @Sendable (UInt64) -> Void) async throws
    func readEditableFile(_ path: String) async throws -> Data
    func saveEditableFile(_ path: String, original: Data, replacement: Data) async throws
}

/// 断点只活在当前传输行里。重试沿用同一份，删除行或关闭面板后清理临时文件。
final class FileCheckpoint: @unchecked Sendable {
    struct Version: Equatable, Sendable {
        let size: UInt64
        let modified: Date?
    }

    let nonce = UUID().uuidString
    private let lock = NSLock()
    private var source: Version?
    private var cleanup: (@Sendable () -> Void)?
    private var offset: UInt64 = 0

    func resumeOffset(for version: Version) throws -> UInt64 {
        try lock.withLock {
            if let source, source != version || (offset > 0 && version.modified == nil) {
                throw RemoteFileError.operationFailed("源文件已变化或无法核实修改时间，请移除传输后重新开始。")
            }
            source = version
            return offset
        }
    }

    var hasPartialFile: Bool { lock.withLock { cleanup != nil } }

    func registerCleanup(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { cleanup = action }
    }
    func advance(_ bytes: UInt64) { lock.withLock { offset = bytes } }
    func finish() { lock.withLock { cleanup = nil } }
    deinit { cleanup?() }
}

enum EditableFile {
    static let limit = 1024 * 1024
    static func decode(_ data: Data) throws -> String {
        guard data.count <= limit else {
            throw RemoteFileError.operationFailed("编辑器只支持 1 MB 以内的文本文件。")
        }
        // Foundation 的 String(data:encoding:) 会吞掉 UTF-8 BOM。先解码，再按原字节验证无损。
        let text = String(decoding: data, as: UTF8.self)
        guard !data.contains(0), data.elementsEqual(text.utf8) else {
            throw RemoteFileError.operationFailed("无法编辑二进制文件或非 UTF-8 文本。")
        }
        return text
    }
}
