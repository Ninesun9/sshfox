import Foundation
import Citadel
import NIOCore
import NIOSSH
import Crypto

/// Citadel(SwiftNIO SSH)实现。
///
/// ⚠️ 依赖 API 风险点(见 README_DEV):本文件是全工程唯一 import Citadel/NIOSSH 的地方,
/// 若版本导致签名不匹配,只需要修这一个文件。
///
/// Host Key 策略(TOFU):
/// - 首次连接(无已存公钥):接受连接,随后读取远端 /etc/ssh/ssh_host_*.pub,
///   记录**全部**公钥与 SHA256 指纹,通过回调写回数据库并在 UI 展示。
///   之所以全部记录:握手用哪种算法由双方协商决定,只信任一把会在协商出
///   另一种算法时误报"主机身份已变化"。
/// - 之后每次连接:用已存的全部公钥构建 trustedKeys 在传输层强校验,不匹配即拒绝连接。
///
/// 退出码策略:命令尾部追加 `__SSHFOX_EXIT_<nonce>:<code>__` 标记,从合并输出解析。
/// nonce 每次执行随机生成,避免命令自身输出恰好包含标记时解析出错误的退出码。
///
/// 连接策略:exec(工具调用)与 PTY(交互式终端)使用**两条独立连接**。
/// 命令超时需要关闭底层连接才能真正解除 NIO 阻塞,如果共用一条连接,
/// 一次工具超时就会把用户正开着的终端一起掐断。
///
/// 断线策略:命令执行抛出连接类错误时,自动丢弃失效的 client,
/// 下一次调用会重新建立连接(不自动重试当前命令,避免非幂等命令重复执行)。
final class CitadelSSHService: SSHService, @unchecked Sendable {
    let host: SSHHost
    private let secret: String
    private let onHostKeyCaptured: ((UUID, [HostKeyUtil.ParsedKey]) -> Void)?
    /// TOFU 首次连接后若读不到任何 host key,通知上层展示警告(否则会永久 acceptAnything)。
    private let onHostKeyCaptureFailed: ((UUID, String) -> Void)?

    /// 工具调用用的连接。
    private var execClient: SSHClient?
    /// 交互式终端用的连接,与 execClient 完全独立。
    private var terminalClient: SSHClient?
    /// 正在建立中的连接。并发调用共享同一个 Task,避免建出两条连接、泄漏其中一条。
    private var execConnectTask: Task<SSHClient, Error>?
    private var terminalConnectTask: Task<SSHClient, Error>?
    private let lock = NSLock()

    private static let exitMarkerPrefix = "__SSHFOX_EXIT_"
    private static let maxOutputBytes = 200_000

    init(
        host: SSHHost,
        secret: String,
        onHostKeyCaptured: ((UUID, [HostKeyUtil.ParsedKey]) -> Void)? = nil,
        onHostKeyCaptureFailed: ((UUID, String) -> Void)? = nil
    ) {
        self.host = host
        self.secret = secret
        self.onHostKeyCaptured = onHostKeyCaptured
        self.onHostKeyCaptureFailed = onHostKeyCaptureFailed
    }

    // MARK: - 连接建立

    private enum ChannelKind {
        case exec
        case terminal
    }

    /// 取得(必要时建立)指定用途的连接。
    ///
    /// ⚠️ 这里**不能**写成「读锁拿到 nil → await connect → 写锁存回」:
    /// 读锁和写锁之间隔着一个 await,两个并发调用会各自建一条 TCP/SSH 连接,
    /// 后者覆盖前者,先建的那条永远不会 close()——服务器上留一个悬空会话,
    /// 还会触发两次 TOFU 捕获。工具调用与 `ServerMonitorView` 的定时轮询
    /// 共用 exec 连接,冷启动那一刻就会撞上。
    ///
    /// 正确做法是把「正在连接」本身作为共享状态:第一个调用者创建 Task 并存进
    /// `*ConnectTask`,后来者直接 await 同一个 Task。
    private func connectedClient(for kind: ChannelKind) async throws -> SSHClient {
        enum Acquisition {
            case ready(SSHClient)
            case pending(Task<SSHClient, Error>)
        }

        let acquisition: Acquisition = lock.withLock {
            if let existing = clientLocked(kind) { return .ready(existing) }
            if let inflight = connectTaskLocked(kind) { return .pending(inflight) }
            let task = Task { try await self.establishClient(for: kind) }
            setConnectTaskLocked(task, for: kind)
            return .pending(task)
        }

        switch acquisition {
        case .ready(let client):
            return client
        case .pending(let task):
            // 失败会一并抛给所有等待者;`establishClient` 已在 defer 里清掉 in-flight,
            // 所以下一次调用会重新发起连接,不会被一次失败永久卡住。
            return try await task.value
        }
    }

    // MARK: 连接状态存取(全部要求已持有 lock)

    private func clientLocked(_ kind: ChannelKind) -> SSHClient? {
        kind == .exec ? execClient : terminalClient
    }

    private func setClientLocked(_ client: SSHClient?, for kind: ChannelKind) {
        switch kind {
        case .exec: execClient = client
        case .terminal: terminalClient = client
        }
    }

    private func connectTaskLocked(_ kind: ChannelKind) -> Task<SSHClient, Error>? {
        kind == .exec ? execConnectTask : terminalConnectTask
    }

    private func setConnectTaskLocked(_ task: Task<SSHClient, Error>?, for kind: ChannelKind) {
        switch kind {
        case .exec: execConnectTask = task
        case .terminal: terminalConnectTask = task
        }
    }

    private func establishClient(for kind: ChannelKind) async throws -> SSHClient {
        // 无论成功失败都要清掉 in-flight 标记。成功路径上客户端已经先写入
        // `*Client`,后来者会在第一个分支就命中,不会看到中间态。
        defer { lock.withLock { setConnectTaskLocked(nil, for: kind) } }

        let auth: SSHAuthenticationMethod
        switch host.authMethod {
        case .password:
            auth = .passwordBased(username: host.username, password: secret)
        case .ed25519Key:
            do {
                let key = try Curve25519.Signing.PrivateKey(sshEd25519: Data(secret.utf8))
                auth = .ed25519(username: host.username, privateKey: key)
            } catch {
                throw SSHServiceError.invalidPrivateKey(String(describing: error))
            }
        }

        // Host Key 校验:有已存公钥则强校验,否则 TOFU 首次接受并捕获。
        let storedKeys = host.trustedPublicKeys
        var enforcing = false
        let validator: SSHHostKeyValidator
        if !storedKeys.isEmpty {
            // NIOSSH 当前不内置 ssh-rsa。旧版本可能已经把服务器的 RSA key
            // 与 Ed25519/ECDSA 一起存下；不能因一把不支持的 key 放弃其余可信 key。
            let trusted = Self.parsableTrustedHostKeys(storedKeys)
            guard !trusted.isEmpty else {
                throw SSHServiceError.connectionFailed(
                    "已保存的 Host Key 中没有当前版本可校验的公钥。"
                    + "为避免静默关闭主机身份校验,连接已拒绝;"
                    + "请确认服务器身份后在主机设置中重置指纹。"
                )
            }
            validator = .trustedKeys(Set(trusted))
            enforcing = true
        } else {
            validator = .acceptAnything()
        }

        do {
            let newClient = try await SSHClient.connect(
                host: host.hostname,
                port: host.port,
                authenticationMethod: auth,
                hostKeyValidator: validator,
                reconnect: .never
            )
            // 连接期间收到 disconnect():这条连接已经没有归属了,直接关掉,
            // 否则它会在 disconnect 之后被写回 `*Client`,变成一条谁也管不到的活连接。
            if Task.isCancelled {
                try? await newClient.close()
                throw CancellationError()
            }
            lock.withLock { setClientLocked(newClient, for: kind) }

            if !enforcing {
                await captureHostKeys(client: newClient)
            }
            return newClient
        } catch let error as SSHServiceError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if enforcing {
                throw SSHServiceError.connectionFailed(
                    "连接被拒绝。如果服务器最近重装过系统,主机身份(Host Key)可能已变化;"
                    + "确认无误后可在主机设置里重置指纹。原始错误:\(String(describing: error))"
                )
            }
            throw SSHServiceError.connectionFailed(String(describing: error))
        }
    }

    /// 只返回当前 NIOSSH 版本真正能用于握手校验的 key。
    /// 至少保留一把才安全；无法解析的旧算法不能拖垮其它有效 key。
    private static func parsableTrustedHostKeys(_ lines: [String]) -> [NIOSSHPublicKey] {
        lines.compactMap { try? NIOSSHPublicKey(openSSHPublicKey: $0) }
    }

    /// 纯逻辑测试入口，避免测试目标直接 import NIOSSH。
    static func parsableTrustedHostKeyCount(_ lines: [String]) -> Int {
        parsableTrustedHostKeys(lines).count
    }

    /// TOFU 首次连接后捕获远端**全部**主机公钥。
    private func captureHostKeys(client: SSHClient) async {
        // 通配 + 常见固定路径:部分发行版只有其中几种算法。
        let cmd = "sh -c 'cat /etc/ssh/ssh_host_*.pub 2>/dev/null;"
            + " cat /etc/ssh/ssh_host_ed25519_key.pub"
            + " /etc/ssh/ssh_host_ecdsa_key.pub"
            + " /etc/ssh/ssh_host_rsa_key.pub 2>/dev/null'"
        let raw: String
        do {
            raw = try await rawExec(client: client, command: cmd)
        } catch {
            onHostKeyCaptureFailed?(
                host.id,
                "已连接,但读取主机公钥失败(\(error.localizedDescription))。"
                    + "主机身份校验尚未启用,存在中间人风险。请确认服务器可读取 /etc/ssh/ssh_host_*.pub。"
            )
            return
        }
        let keys = HostKeyUtil.parseAll(raw)
        // 服务器通常还会暴露 ssh-rsa，但当前 NIOSSH 无法用它做握手校验。
        // 新数据只保存能实际校验的类型；旧数据在连接阶段也会兼容过滤。
        let supportedKeys = keys.filter {
            Self.parsableTrustedHostKeyCount([$0.normalizedLine]) == 1
        }
        guard !supportedKeys.isEmpty else {
            onHostKeyCaptureFailed?(
                host.id,
                "已连接,但未能从 /etc/ssh/ssh_host_*.pub 读到当前版本可校验的主机公钥。"
                    + "主机身份校验尚未启用,下次连接仍会接受任意主机密钥。"
                    + "常见原因:权限不足、非标准 sshd 路径、或容器内未挂载 host key。"
            )
            return
        }
        onHostKeyCaptured?(host.id, supportedKeys)
    }

    private func rawExec(client: SSHClient, command: String) async throws -> String {
        let buffer = try await client.executeCommand(command)
        var buf = buffer
        return buf.readString(length: buf.readableBytes) ?? ""
    }

    /// 丢弃指定用途的连接(下次调用会自动重建)。只影响该用途,不波及另一条连接。
    /// 当前是否持有任何一条已建立的连接。
    ///
    /// 只反映本 App 内存里的状态,不做探活——服务器列表页要靠它渲染状态点,
    /// 而那一页的原则是一个网络请求都不发。网络中断后这里可能仍返回 true,
    /// 直到下一次命令失败触发 `dropClient`。文案因此用「已连接」而不是「在线」。
    var hasLiveConnection: Bool {
        lock.withLock { execClient != nil || terminalClient != nil }
    }

    private func dropClient(_ kind: ChannelKind, ifIdentityMatches client: SSHClient?) {
        lock.withLock {
            if client == nil || clientLocked(kind) === client {
                setClientLocked(nil, for: kind)
            }
        }
    }

    // MARK: - 命令执行

    func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult {
        let client = try await connectedClient(for: .exec)

        // 每次执行使用随机 nonce,命令输出里即使含有 "__SSHFOX_EXIT_" 字样也不会被误解析。
        let nonce = Self.makeNonce()
        let marker = Self.exitMarkerPrefix + nonce + ":"

        var wrapped = ""
        if let cwd, !cwd.isEmpty {
            wrapped += "cd \(shellQuoted(cwd)) && "
        }
        wrapped = "{ \(wrapped)\(command) ; } 2>&1; printf '\n\(marker)%d__' \"$?\""

        do {
            let raw = try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask {
                    try await self.rawExec(client: client, command: wrapped)
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    // executeCommand 不保证响应 Swift Task.cancel()。先关闭底层连接,
                    // 让正在等待的 NIO 操作实际解除阻塞,再报告超时。
                    // 这里关闭的是 exec 专用连接,不会影响用户正开着的交互式终端。
                    try? await client.close()
                    self.dropClient(.exec, ifIdentityMatches: client)
                    throw SSHServiceError.commandTimedOut(command)
                }
                guard let first = try await group.next() else {
                    throw SSHServiceError.connectionFailed("命令执行任务意外结束")
                }
                group.cancelAll()
                return first
            }
            return try Self.parse(raw: raw, marker: marker)
        } catch let error as SSHServiceError {
            throw error
        } catch {
            // 连接可能已失效:丢弃 exec client,下次调用自动重连。
            dropClient(.exec, ifIdentityMatches: client)
            throw SSHServiceError.connectionFailed(
                "连接中断,会话已重置,请重试。原始错误:\(String(describing: error))"
            )
        }
    }

    // MARK: - 交互式终端

    func runTerminal(
        inputs: AsyncStream<TerminalInput>,
        onOutput: @escaping @Sendable (Data) async -> Void
    ) async throws {
        let client = try await connectedClient(for: .terminal)
        do {
            try await client.withPTY(
                .init(
                    wantReply: true,
                    term: "xterm-256color",
                    terminalCharacterWidth: 80,
                    terminalRowHeight: 24,
                    terminalPixelWidth: 0,
                    terminalPixelHeight: 0,
                    terminalModes: .init([.ECHO: 1])
                )
            ) { inbound, outbound in
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        for try await item in inbound {
                            switch item {
                            case .stdout(var buffer), .stderr(var buffer):
                                guard let bytes = buffer.readBytes(length: buffer.readableBytes) else {
                                    continue
                                }
                                await onOutput(Data(bytes))
                            }
                        }
                    }
                    group.addTask {
                        for await input in inputs {
                            try Task.checkCancellation()
                            switch input {
                            case .data(let data):
                                try await outbound.write(ByteBuffer(bytes: data))
                            case .resize(let columns, let rows):
                                guard columns > 0, rows > 0 else { continue }
                                try await outbound.changeSize(
                                    cols: columns, rows: rows, pixelWidth: 0, pixelHeight: 0
                                )
                            }
                        }
                    }
                    guard let _ = try await group.next() else { return }
                    group.cancelAll()
                }
            }
            dropClient(.terminal, ifIdentityMatches: client)
        } catch is CancellationError {
            dropClient(.terminal, ifIdentityMatches: client)
            throw CancellationError()
        } catch {
            dropClient(.terminal, ifIdentityMatches: client)
            throw SSHServiceError.connectionFailed(
                "交互式终端连接已断开:\(String(describing: error))"
            )
        }
    }

    // MARK: - 输出解析

    private static func makeNonce() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))
    }

    /// 从合并输出尾部解析退出码。marker 带本次执行的随机 nonce。
    static func parse(raw: String, marker: String) throws -> CommandResult {
        var output = raw
        guard let markerRange = output.range(of: marker, options: .backwards) else {
            throw SSHServiceError.invalidCommandResponse(
                "未收到退出状态，连接可能在命令完成前中断。"
            )
        }
        let tail = output[markerRange.upperBound...]
        let digits = tail.prefix { $0.isNumber }
        guard !digits.isEmpty, let exitCode = Int(digits) else {
            throw SSHServiceError.invalidCommandResponse("退出状态格式无效。")
        }
        output = String(output[..<markerRange.lowerBound])
        if output.hasSuffix("\n") { output.removeLast() }
        if output.utf8.count > maxOutputBytes {
            let prefix = String(output.prefix(maxOutputBytes / 2))
            output = prefix + "\n…[输出过长,已截断]"
        }
        return CommandResult(output: output, exitCode: exitCode)
    }

    func disconnect() async {
        // 正在建立中的连接也要取消,否则它会在 disconnect 之后把新 client 写回来。
        // `establishClient` 在写回前检查 Task.isCancelled,那里会负责 close()。
        let (exec, terminal, execTask, terminalTask) = lock.withLock {
            let snapshot = (execClient, terminalClient, execConnectTask, terminalConnectTask)
            execClient = nil
            terminalClient = nil
            execConnectTask = nil
            terminalConnectTask = nil
            return snapshot
        }
        execTask?.cancel()
        terminalTask?.cancel()
        try? await exec?.close()
        try? await terminal?.close()
    }
}

/// 按主机复用 SSH 连接;主机配置(含已信任公钥)或凭据变化时自动重建会话。
actor SSHSessionManager {
    private var services: [UUID: CitadelSSHService] = [:]
    /// 与 services 同步的凭据快照。secret 不在 SSHHost 里,必须单独比较,
    /// 否则用户改密码后仍会复用持有旧 secret 的连接。
    private var secrets: [UUID: String] = [:]
    private var hostKeyHandler: ((UUID, [HostKeyUtil.ParsedKey]) -> Void)?
    private var hostKeyFailureHandler: ((UUID, String) -> Void)?

    func setHostKeyHandler(_ handler: @escaping (UUID, [HostKeyUtil.ParsedKey]) -> Void) {
        hostKeyHandler = handler
    }

    func setHostKeyFailureHandler(_ handler: @escaping (UUID, String) -> Void) {
        hostKeyFailureHandler = handler
    }

    func service(for host: SSHHost, secret: String) -> SSHService {
        if let existing = services[host.id],
           existing.host == host,
           secrets[host.id] == secret {
            return existing
        }
        if let stale = services.removeValue(forKey: host.id) {
            secrets.removeValue(forKey: host.id)
            Task { await stale.disconnect() }
        }
        let failureHandler = hostKeyFailureHandler
        let service = CitadelSSHService(
            host: host,
            secret: secret,
            onHostKeyCaptured: hostKeyHandler,
            onHostKeyCaptureFailed: failureHandler
        )
        services[host.id] = service
        secrets[host.id] = secret
        return service
    }

    /// 当前持有活跃连接的主机。纯内存查询,不发任何网络请求。
    func connectedHostIDs() -> Set<UUID> {
        var result: Set<UUID> = []
        for (id, service) in services where service.hasLiveConnection {
            result.insert(id)
        }
        return result
    }

    func dropSession(hostID: UUID) async {
        secrets.removeValue(forKey: hostID)
        if let service = services.removeValue(forKey: hostID) {
            await service.disconnect()
        }
    }
}
