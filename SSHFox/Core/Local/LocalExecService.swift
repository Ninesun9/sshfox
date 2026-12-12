#if os(macOS)
import Foundation
import Darwin

/// 「本机」的执行与文件通道:`SSHService` + `RemoteFileService` 的本地实现,AI 任务在这台 Mac 上跑。
///
/// 只实现协议、不改上层:工具层拼的仍是同一套 shell 命令,`PathGuard` 的 `realpath` 校验、写保护、
/// 审批、`RemoteProbe` 采集都原样生效。和 SSH 版的区别只在「命令怎么送出去」。
///
/// 几个刻意的选择:
/// - **用户的登录 shell `-l -c`**:从访达 / Dock 启动的 App 环境里 PATH 很短,不读 `.zprofile`
///   就找不到 Homebrew 装的 git、node。非 POSIX 系的 shell(fish 等)换成 `/bin/zsh`——
///   工具拼的命令是 POSIX 语法(子 shell `( )`,硬约束 8f)。
/// - **独立进程组**:超时 / 取消时给整组发 SIGHUP,和 SSH 连接断开时远端收到的信号一致——
///   `nohup` 起的后台 Job 照样活下来(硬约束 8c),普通命令随之结束。
/// - **进程退出后只等管道 2 秒**:后台进程如果没重定向输出会一直攥着管道,不能让工具调用跟着挂住。
/// - **信号处置还原成默认**:App 进程忽略 SIGPIPE(网络库的惯例),不还原的话子进程也跟着忽略,
///   `yes | head` 这类命令的行为就和终端里不一样了。
///
/// 这里不碰 Citadel,硬约束 1 说的「只有两个文件能 import Citadel」不受影响。
final class LocalExecService: SSHService, RemoteFileService, @unchecked Sendable {
    /// 与 `CitadelSSHService` 相同的截断上限,模型在两种主机上看到的输出规模一致。
    static let maxOutputBytes = 200_000
    /// 读管道时最多攒这么多,再多的读出来就丢(仍要读,否则写端会阻塞)。
    static let captureLimit = 4_000_000
    static let drainGrace: TimeInterval = 2

    // MARK: - 命令

    func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult {
        let run = try LocalCommandRun(
            executable: Self.loginShell(),
            arguments: ["-l", "-c", Self.wrap(command: command, cwd: cwd)],
            environment: Self.environment(),
            directory: NSHomeDirectory()
        )
        let outcome = await withTaskCancellationHandler {
            await run.finish(timeout: timeout)
        } onCancel: {
            run.terminate()
        }
        if Task.isCancelled || outcome.cancelled { throw CancellationError() }
        if outcome.timedOut { throw SSHServiceError.commandTimedOut(command) }
        var output = String(decoding: outcome.output, as: UTF8.self)
        if output.hasSuffix("\n") { output.removeLast() }
        if output.utf8.count > Self.maxOutputBytes {
            output = String(output.prefix(Self.maxOutputBytes / 2)) + "\n…[输出过长,已截断]"
        }
        return CommandResult(output: output, exitCode: outcome.exitCode)
    }

    func runTerminal(
        inputs: AsyncStream<TerminalInput>,
        onOutput: @escaping @Sendable (Data) async -> Void
    ) async throws {
        // Mac 的本机终端是 `LocalShellSession`(SwiftTerm 的 PTY),不走这里。
        throw SSHServiceError.connectionFailed("本机终端请在终端窗格里打开。")
    }

    func disconnect() async {}

    /// 与 `CitadelSSHService.wrap` 同形:命令放子 shell,`exit` 退不掉外层(硬约束 8f)。
    /// 本地直接拿得到退出码,不需要退出标记。
    static func wrap(command: String, cwd: String?) -> String {
        if let cwd, !cwd.isEmpty {
            return "cd \(shellQuoted(cwd)) && (\n\(command)\n) 2>&1"
        }
        return "(\n\(command)\n) 2>&1"
    }

    static let posixShells: Set<String> = ["zsh", "bash", "sh", "ksh", "dash"]

    static func loginShell() -> String {
        if let entry = getpwuid(getuid()), let raw = entry.pointee.pw_shell {
            let path = String(cString: raw)
            let name = (path as NSString).lastPathComponent
            if posixShells.contains(name), FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return "/bin/zsh"
    }

    /// 继承 App 环境(保留 `SSH_AUTH_SOCK`,git 走 ssh 才认得钥匙串里的 agent),
    /// 去掉调试器注入的变量;不设 TERM——和 SSH exec 一样是非终端环境,工具不会输出颜色码。
    static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("DYLD_") || key.hasPrefix("__XCODE")
            || key.hasPrefix("XPC_") || key.hasPrefix("OS_ACTIVITY") || key == "NSUnbufferedIO"
            || key == "TERM" || key == "TERM_PROGRAM" || key == "COLORTERM" {
            env.removeValue(forKey: key)
        }
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        return env
    }

    // MARK: - 文件

    func realPath(_ path: String) async throws -> String {
        let expanded = Self.expandTilde(path)
        guard let resolved = Darwin.realpath(expanded, nil) else {
            throw Self.fileError(errno, path: path)
        }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func listDirectory(_ path: String) async throws -> [RemoteFileEntry] {
        let dir = Self.expandTilde(path)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: dir)
        } catch {
            throw Self.fileError(Self.posixCode(of: error), path: path)
        }
        return names.compactMap { name in
            let full = RemoteFileEntry.join(dir, name)
            var info = stat()
            guard lstat(full, &info) == 0 else { return nil }
            return Self.entry(name: name, path: full, info: info)
        }
    }

    func itemKind(_ path: String) async throws -> RemoteFileEntry.Kind {
        var info = stat()
        guard stat(Self.expandTilde(path), &info) == 0 else { throw Self.fileError(errno, path: path) }
        return RemoteFileEntry.kind(fromPermissions: UInt32(info.st_mode))
    }

    func exists(_ path: String) async throws -> Bool {
        var info = stat()
        if lstat(Self.expandTilde(path), &info) == 0 { return true }
        if errno == ENOENT || errno == ENOTDIR { return false }
        throw Self.fileError(errno, path: path)
    }

    func download(
        _ remotePath: String, to localURL: URL,
        progress: @escaping @Sendable (UInt64) -> Void
    ) async throws {
        let source = Self.expandTilde(remotePath)
        let input = open(source, O_RDONLY)
        guard input >= 0 else { throw Self.fileError(errno, path: remotePath) }
        defer { close(input) }
        let output = open(localURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard output >= 0 else { throw Self.fileError(errno, path: localURL.path) }
        defer { close(output) }
        do {
            try Self.copy(from: input, to: output, progress: progress)
        } catch {
            // 半截的文件比没有更糟——用户可能当它是完整的去打开(SFTP 版同样会删)。
            unlink(localURL.path)
            throw error
        }
    }

    func upload(
        from localURL: URL, to remotePath: String, overwrite: Bool,
        progress: @escaping @Sendable (UInt64) -> Void
    ) async throws {
        let target = Self.expandTilde(remotePath)
        let input = open(localURL.path, O_RDONLY)
        guard input >= 0 else { throw Self.fileError(errno, path: localURL.path) }
        defer { close(input) }

        var info = stat()
        let targetExists = lstat(target, &info) == 0
        if targetExists, !overwrite { throw RemoteFileError.alreadyExists(remotePath) }

        // 新文件先写到同目录的临时名、传完再发布:工作区里的附件随时可能被
        // AI 读,不能让它读到一个传了一半的文件(硬约束 6c)。
        // 覆盖已有文件则原地截断写入——改名会丢掉原文件的权限与属主(同硬约束 8 的理由)。
        let staging = targetExists ? target : Self.stagingPath(for: target)
        let flags = targetExists ? (O_WRONLY | O_TRUNC) : (O_WRONLY | O_CREAT | O_EXCL)
        let output = open(staging, flags, 0o666)
        guard output >= 0 else { throw Self.fileError(errno, path: targetExists ? remotePath : staging) }
        defer { close(output) }
        do {
            try Self.copy(from: input, to: output, progress: progress)
        } catch {
            if !targetExists { unlink(staging) }
            throw error
        }
        guard !targetExists else { return }
        // 用 link(2) 而不是 rename(2) 发布:link 不会覆盖已存在的目标,
        // 检查与发布之间有人建了同名文件就如实报「已存在」,不会静默顶掉别人的文件。
        if Darwin.link(staging, target) != 0 {
            let code = errno
            unlink(staging)
            throw Self.fileError(code, path: remotePath)
        }
        unlink(staging)
    }

    /// 上传新文件时的临时名(与 SFTP 版同形:同目录、以 `.` 开头、带 `sshfox-part`)。
    static func stagingPath(for target: String) -> String {
        let dir = (target as NSString).deletingLastPathComponent
        let name = (target as NSString).lastPathComponent
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        return (dir.isEmpty ? "" : dir + "/") + ".\(name).sshfox-part-\(nonce)"
    }

    func createDirectory(_ path: String, permissions: UInt32?) async throws {
        guard mkdir(Self.expandTilde(path), mode_t(permissions ?? 0o777)) == 0 else {
            throw Self.fileError(errno, path: path)
        }
    }

    func remove(_ path: String, isDirectory: Bool) async throws {
        let target = Self.expandTilde(path)
        // 目录只删空的(rmdir),不做递归删除——同 SFTP 版。
        let status = isDirectory ? rmdir(target) : unlink(target)
        guard status == 0 else { throw Self.fileError(errno, path: path) }
    }

    func rename(_ path: String, to newPath: String) async throws {
        let target = Self.expandTilde(newPath)
        // rename(2) 会静默覆盖已有目标;SFTP 版遇到同名会失败,这里保持一致。
        var info = stat()
        if lstat(target, &info) == 0 { throw RemoteFileError.alreadyExists(newPath) }
        guard Darwin.rename(Self.expandTilde(path), target) == 0 else {
            throw Self.fileError(errno, path: path)
        }
    }

    // MARK: - 工具

    static func expandTilde(_ path: String) -> String {
        if path == "~" { return NSHomeDirectory() }
        if path.hasPrefix("~/") { return NSHomeDirectory() + String(path.dropFirst(1)) }
        return path
    }

    private static func entry(name: String, path: String, info: stat) -> RemoteFileEntry {
        let mode = UInt32(info.st_mode)
        let seconds = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
        return RemoteFileEntry(
            name: name, path: path,
            kind: RemoteFileEntry.kind(fromPermissions: mode),
            size: UInt64(info.st_size),
            modifiedAt: Date(timeIntervalSince1970: seconds),
            permissions: mode
        )
    }

    private static func copy(
        from input: Int32, to output: Int32, progress: @Sendable (UInt64) -> Void
    ) throws {
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var total: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { read(input, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw RemoteFileError.operationFailed(String(cString: strerror(errno)))
            }
            if count == 0 { break }
            var written = 0
            while written < count {
                let n = buffer.withUnsafeBytes { write(output, $0.baseAddress! + written, count - written) }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw RemoteFileError.operationFailed(String(cString: strerror(errno)))
                }
                written += n
            }
            total += UInt64(count)
            progress(total)
        }
    }

    private static func posixCode(of error: Error) -> Int32 {
        let ns = error as NSError
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return Int32(underlying.code)
        }
        switch ns.code {
        case NSFileReadNoSuchFileError: return ENOENT
        case NSFileReadNoPermissionError: return EACCES
        default: return EIO
        }
    }

    static func fileError(_ code: Int32, path: String) -> RemoteFileError {
        switch code {
        case ENOENT, ENOTDIR: return .notFound(path)
        case EACCES, EPERM: return .permissionDenied(path)
        case EEXIST: return .alreadyExists(path)
        case ENOTEMPTY: return .operationFailed("目录不是空的:\(path)")
        default: return .operationFailed(String(cString: strerror(code)))
        }
    }
}

// MARK: - 一次命令执行

/// 用 `posix_spawn` 起一个子进程:独立进程组、stdin 接 /dev/null、stdout/stderr 进同一根管道。
///
/// 不用 Foundation 的 `Process`:它不让设进程组,超时只能杀到 shell 本身,
/// 管道里的 `sleep 1000` 之类会成孤儿接着跑。
final class LocalCommandRun: @unchecked Sendable {
    struct Outcome {
        var output: Data
        var exitCode: Int
        var timedOut: Bool
        var cancelled: Bool
    }

    private let pid: pid_t
    private let readFD: Int32
    private let lock = NSLock()
    private var exited = false
    private var timedOut = false
    private var cancelled = false
    private var stopReading = false

    init(executable: String, arguments: [String], environment: [String: String], directory: String) throws {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw SSHServiceError.connectionFailed("无法创建管道。") }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, fds[1], 1)
        posix_spawn_file_actions_adddup2(&actions, fds[1], 2)
        posix_spawn_file_actions_addchdir_np(&actions, directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // CLOEXEC_DEFAULT:除了上面明确安排的 0/1/2,App 的其它文件描述符(网络连接、数据库)都不漏给子进程。
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var all = sigset_t()
        sigfillset(&all)
        posix_spawnattr_setsigdefault(&attributes, &all)
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigmask(&attributes, &none)

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var child: pid_t = 0
        let status = posix_spawn(&child, executable, &actions, &attributes, argv, envp)
        close(fds[1])
        guard status == 0 else {
            close(fds[0])
            throw SSHServiceError.connectionFailed("无法启动 \(executable):\(String(cString: strerror(status)))")
        }
        pid = child
        readFD = fds[0]
    }

    /// 等进程结束、读完输出。超时则按 SSH 断线的方式结束整个进程组。
    func finish(timeout: TimeInterval) async -> Outcome {
        await withCheckedContinuation { continuation in
            let output = OutputBuffer()
            let readerDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                readLoop(into: output)
                readerDone.signal()
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [self] in
                let shouldKill = lock.withLock { () -> Bool in
                    guard !exited else { return false }
                    timedOut = true
                    return true
                }
                if shouldKill { hangUp() }
            }
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var status: Int32 = 0
                while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
                lock.withLock { exited = true }
                if readerDone.wait(timeout: .now() + LocalExecService.drainGrace) == .timedOut {
                    lock.withLock { stopReading = true }
                    readerDone.wait()
                }
                close(readFD)
                let (didTimeOut, didCancel) = lock.withLock { (timedOut, cancelled) }
                continuation.resume(returning: Outcome(
                    output: output.data,
                    exitCode: Self.exitCode(status),
                    timedOut: didTimeOut,
                    cancelled: didCancel
                ))
            }
        }
    }

    func terminate() {
        let shouldKill = lock.withLock { () -> Bool in
            guard !exited else { return false }
            cancelled = true
            return true
        }
        if shouldKill { hangUp() }
    }

    /// 整组 SIGHUP(同断线),1 秒后还没退出就对 shell 本身 SIGKILL。
    private func hangUp() {
        kill(-pid, SIGHUP)
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [self] in
            if !lock.withLock({ exited }) { kill(pid, SIGKILL) }
        }
    }

    /// 用 poll 带超时地读,好在「进程已退出但管道还被后台进程攥着」时能按标志位停下来。
    ///
    /// 停止标志每轮开头都看一次:后台进程**持续**往管道里写时 poll 永远不会超时,
    /// 只在超时分支里看标志的话 readLoop 会一直读到写端闭嘴为止——工具调用就跟着挂住了。
    private func readLoop(into output: OutputBuffer) {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if lock.withLock({ stopReading }) { return }
            var descriptor = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 200)
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            if ready == 0 { continue }
            let count = buffer.withUnsafeMutableBytes { read(readFD, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return
            }
            if count == 0 { return }
            output.append(buffer, count: count)
        }
    }

    /// waitpid 的状态字:正常退出取退出码,被信号结束按 shell 惯例记作 128 + 信号。
    static func exitCode(_ status: Int32) -> Int {
        let signal = status & 0x7f
        if signal == 0 { return Int((status >> 8) & 0xff) }
        return 128 + Int(signal)
    }
}

private final class OutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()

    func append(_ bytes: [UInt8], count: Int) {
        lock.withLock {
            let room = LocalExecService.captureLimit - storage.count
            guard room > 0 else { return }
            storage.append(contentsOf: bytes.prefix(min(count, room)))
        }
    }

    var data: Data { lock.withLock { storage } }
}
#endif
