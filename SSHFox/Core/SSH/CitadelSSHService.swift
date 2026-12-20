import Foundation
import Citadel
import NIOCore
import NIOPosix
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
final class CitadelSSHService: SSHService, RemoteFileService, @unchecked Sendable {
    let host: SSHHost
    private let secret: String
    private let jumpResolver: SSHRoute.Resolver?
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
    /// 文件管理(SFTP)用的连接,第三条,同样独立。
    ///
    /// 不复用 exec:命令超时要 `close()` exec 连接才能解除 NIO 阻塞(见类型注释),
    /// 跑在上面的上传/下载会被一起掐断。传一个 200MB 的日志可能要几分钟,
    /// 不能因为 AI 那边某条命令超时就前功尽弃。
    private var filesClient: SSHClient?
    private var filesConnectTask: Task<SSHClient, Error>?
    private var sftp: SFTPClient?
    private var sftpOpenTask: Task<SFTPClient, Error>?
    /// 当前 SFTP 会话上列过几次目录、有几个传输在进行。见 `recycleSFTPIfNeeded`。
    private var sftpListingCount = 0
    private var activeTransfers = 0
    /// 本 service 自己在 TOFU 时采到的公钥。
    ///
    /// `host` 是构造时的快照,采到指纹后不会跟着变。不记在这里的话,同一个 service
    /// 断线重连时又会 `acceptAnything`,再用一条未校验的连接重新采一遍、覆盖已存的指纹。
    private var capturedTrustedKeys: [String] = []
    private let lock = NSLock()

    private static let exitMarkerPrefix = "__SSHFOX_EXIT_"
    /// 模型能看到的输出上限(超出的部分截断)。
    static let maxOutputBytes = 200_000
    /// 单次命令响应体的上限。
    ///
    /// 整条输出是先全量进内存、之后才截断的(`parse` 只留 `maxOutputBytes`),
    /// 不给上限的话,一条 `cat 大日志` / `find /` 级别的命令就能把手机内存撑爆。
    /// 上限要远大于截断阈值,这样「输出偏大」仍然只是被截断,超过它才直接失败并提示缩小范围。
    static let maxExecResponseBytes = 8_000_000

    init(
        host: SSHHost,
        secret: String,
        jumpResolver: SSHRoute.Resolver? = nil,
        onHostKeyCaptured: ((UUID, [HostKeyUtil.ParsedKey]) -> Void)? = nil,
        onHostKeyCaptureFailed: ((UUID, String) -> Void)? = nil
    ) {
        self.host = host
        self.secret = secret
        self.jumpResolver = jumpResolver
        self.onHostKeyCaptured = onHostKeyCaptured
        self.onHostKeyCaptureFailed = onHostKeyCaptureFailed
    }

    // MARK: - 连接建立

    private enum ChannelKind {
        case exec
        case terminal
        case files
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
        switch kind {
        case .exec: return execClient
        case .terminal: return terminalClient
        case .files: return filesClient
        }
    }

    private func setClientLocked(_ client: SSHClient?, for kind: ChannelKind) {
        switch kind {
        case .exec: execClient = client
        case .terminal: terminalClient = client
        case .files: filesClient = client
        }
    }

    private func connectTaskLocked(_ kind: ChannelKind) -> Task<SSHClient, Error>? {
        switch kind {
        case .exec: return execConnectTask
        case .terminal: return terminalConnectTask
        case .files: return filesConnectTask
        }
    }

    private func setConnectTaskLocked(_ task: Task<SSHClient, Error>?, for kind: ChannelKind) {
        switch kind {
        case .exec: execConnectTask = task
        case .terminal: terminalConnectTask = task
        case .files: filesConnectTask = task
        }
    }

    private static func authentication(_ host: SSHHost, _ secret: String) throws -> SSHAuthenticationMethod {
        switch host.authMethod {
        case .password:
            return .passwordBased(username: host.username, password: secret)
        case .privateKey:
            // 密钥类型由内容决定,不由用户在 UI 上选——`~/.ssh` 里躺着什么用户自己往往也说不清。
            // 支持的类型与各自走哪条路见 `PrivateKeyAuthentication`。
            return try PrivateKeyAuthentication.method(username: host.username, privateKeyText: secret)
        }
    }

    /// 路线上的每台跳板都使用自己的已保存密钥。末端首次连接仍走原有的 TOFU。
    private func connectRoute(auth: SSHAuthenticationMethod, validator: SSHHostKeyValidator) async throws -> SSHClient {
        var clients: [SSHClient] = []
        do {
            if host.jumpHostID != nil {
                guard let jumpResolver else { throw SSHServiceError.connectionFailed("无法解析跳板机。") }
                let hops = try await jumpResolver(host)
                guard !hops.isEmpty else { throw SSHServiceError.connectionFailed("跳板路线为空。") }
                for hop in hops {
                    try Task.checkCancellation()
                    let keys = Self.parsableTrustedHostKeys(hop.host.trustedPublicKeys)
                    guard !keys.isEmpty else { throw SSHServiceError.connectionFailed("无法校验跳板机「\(hop.host.name)」的公钥。") }
                    let method = try Self.authentication(hop.host, hop.secret)
                    let settings = SSHClientSettings(host: hop.host.hostname, port: hop.host.port,
                        authenticationMethod: { method }, hostKeyValidator: .trustedKeys(Set(keys)))
                    do {
                        let gateway = try await Self.connect(settings, via: clients.last)
                        clients.append(gateway)
                    } catch {
                        throw SSHServiceError.connectionFailed("跳板机「\(hop.host.name)」连接失败，请核对地址、凭据和指纹。")
                    }
                }
            }
            try Task.checkCancellation()
            let settings = SSHClientSettings(host: host.hostname, port: host.port,
                authenticationMethod: { auth }, hostKeyValidator: validator)
            let target = try await Self.connect(settings, via: clients.last)
            if !clients.isEmpty {
                let parents = clients
                target.onDisconnect {
                    Task { for client in parents.reversed() { try? await client.close() } }
                }
            }
            return target
        } catch {
            for client in clients.reversed() { try? await client.close() }
            throw error
        }
    }

    private static func connect(_ settings: SSHClientSettings, via gateway: SSHClient?) async throws -> SSHClient {
        guard let gateway else { return try await SSHClient.connect(to: settings) }
        // Citadel 的 jump 等待内层握手，不受普通 TCP 建连超时约束。
        let timeout = Task {
            try await Task.sleep(for: .seconds(30))
            try? await gateway.close()
        }
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler {
            try await gateway.jump(to: settings)
        } onCancel: {
            Task { try? await gateway.close() }
        }
    }

    private func establishClient(for kind: ChannelKind) async throws -> SSHClient {
        // 无论成功失败都要清掉 in-flight 标记。成功路径上客户端已经先写入
        // `*Client`,后来者会在第一个分支就命中,不会看到中间态。
        defer { lock.withLock { setConnectTaskLocked(nil, for: kind) } }

        let auth = try Self.authentication(host, secret)

        // Host Key 校验:有已存公钥则强校验,否则 TOFU 首次接受并捕获。
        let storedKeys = host.hasTrustedHostKey
            ? host.trustedPublicKeys
            : lock.withLock { capturedTrustedKeys }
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
            let newClient = try await connectRoute(auth: auth, validator: validator)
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
            // ⚠️ 认证失败必须先于 host key 分支判断。
            //
            // 这两种失败在 `enforcing` 为真时长得一模一样(都是 connect 抛错),但给用户的
            // 指引截然相反:密钥不对该去检查 authorized_keys,而"主机身份变了"会引导用户去
            // **重置指纹**——一旦照做,TOFU 这道安全边界就被用户自己拆掉了。
            // 所以宁可在这里多判一次,也不能把认证失败说成身份变化。
            if let hint = authenticationHint(for: error) {
                throw SSHServiceError.authenticationFailed(hint)
            }
            if enforcing {
                throw SSHServiceError.connectionFailed(
                    "连接被拒绝。如果服务器最近重装过系统,主机身份(Host Key)可能已变化;"
                    + "确认无误后可在主机设置里重置指纹。原始错误:\(String(describing: error))"
                )
            }
            throw SSHServiceError.connectionFailed(String(describing: error))
        }
    }

    /// 认证类失败 → 一句能直接照做的提示;不是认证问题则返回 nil。
    ///
    /// ⚠️ 必须匹配 `SSHClientError` 的**具体 case**,不要退回成比对错误描述字符串。
    /// 早先的版本写的是 `String(describing: error).contains("allAuthentication…")`,
    /// Citadel 改一次文案它就静默失效——而失效的后果不只是文案变差:
    /// 判断不出认证失败,就会落进下面的 host key 分支,把「密钥不对」说成
    /// 「主机身份可能已变化,可在主机设置里重置指纹」。用户照做就等于自己拆掉 TOFU。
    private func authenticationHint(for error: Error) -> String? {
        guard let clientError = error as? SSHClientError else { return nil }
        switch clientError {
        case .allAuthenticationOptionsFailed:
            // 凭据本身被拒。按当前用的方式给指引。
            switch host.authMethod {
            case .password:
                return "服务器拒绝了密码。确认用户名(当前是 \(host.username))和密码都没错,"
                    + "并且服务器允许密码登录(sshd_config 里的 PasswordAuthentication)。"
            case .privateKey:
                return "服务器拒绝了这把私钥。确认对应的公钥已经写进远端的 "
                    + "~/.ssh/authorized_keys,且用户名(当前是 \(host.username))对得上。"
            }

        case .unsupportedPasswordAuthentication:
            // 这条很常见:云厂商的镜像默认就把密码登录关掉了。
            // 以前它会落进笼统分支,用户只看到"连接被拒绝",根本想不到是服务器不收密码。
            return "服务器不接受密码登录(sshd_config 里 PasswordAuthentication 为 no)。"
                + "请改用私钥登录。"

        case .unsupportedPrivateKeyAuthentication:
            return "服务器不接受公钥登录。请改用密码,"
                + "或让服务器管理员开启 PubkeyAuthentication。"

        case .unsupportedHostBasedAuthentication, .channelCreationFailed:
            // 不是认证问题,交给下游分类。
            return nil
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
        lock.withLock { capturedTrustedKeys = supportedKeys.map(\.normalizedLine) }
        onHostKeyCaptured?(host.id, supportedKeys)
    }

    private func rawExec(client: SSHClient, command: String) async throws -> String {
        let buffer = try await client.executeCommand(command, maxResponseSize: Self.maxExecResponseBytes)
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
        lock.withLock { execClient != nil || terminalClient != nil || filesClient != nil }
    }

    private func dropClient(_ kind: ChannelKind, ifIdentityMatches client: SSHClient?) {
        let dropped: SSHClient? = lock.withLock {
            guard client == nil || clientLocked(kind) === client else { return nil }
            let old = clientLocked(kind)
            setClientLocked(nil, for: kind)
            return old
        }
        // 结束 PTY 时底层 SSH 可能仍然存活，显式关闭才能一并释放跳板连接。
        if let dropped { Task { try? await dropped.close() } }
    }

    // MARK: - 命令执行

    func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult {
        let client = try await connectedClient(for: .exec)

        // 每次执行使用随机 nonce,命令输出里即使含有 "__SSHFOX_EXIT_" 字样也不会被误解析。
        let nonce = Self.makeNonce()
        let marker = Self.exitMarkerPrefix + nonce + ":"

        let wrapped = Self.wrap(command: command, cwd: cwd, marker: marker)

        do {
            let race = try await ExecTimeoutRace.run(
                timeout: timeout,
                exec: { try await self.rawExec(client: client, command: wrapped) },
                onTimeout: {
                    // executeCommand 不保证响应 Swift Task.cancel()。先关闭底层连接,
                    // 让正在等待的 NIO 操作实际解除阻塞,再报告超时。
                    // 这里关闭的是 exec 专用连接,不会影响用户正开着的交互式终端。
                    try? await client.close()
                    self.dropClient(.exec, ifIdentityMatches: client)
                }
            )
            return try Self.settle(race, marker: marker, command: command)
        } catch let error as SSHServiceError {
            throw error
        } catch {
            // ⚠️ 不要退回成"一律当连接故障并丢连接"。理由与实测到的失败级联见 `ExecFailure`。
            switch Self.execFailure(for: error) {
            case .cancelled:
                // 取消不是故障:用户切屏或退出页面而已,连接是好的。
                // 既不丢连接,也不能告诉模型"连接中断"——那会让它无意义地重试。
                throw CancellationError()

            case .commandExited(let code):
                // 命令确实跑了,只是以非零码退出(典型原因:生成的命令有 shell 语法错误,
                // 远端 shell 在 printf 出退出标记之前就死了,所以拿不到输出)。
                // 命令里的 `exit` 已由 `wrap` 的子 shell 兜住,不会再走到这里。
                // 如实把退出码交给模型,让它自己判断下一步,不要伪装成连接问题。
                return CommandResult(
                    output: "命令未正常结束(退出码 \(code)),没有取到输出。"
                        + "常见原因是命令本身有 shell 语法错误。",
                    exitCode: code
                )

            case .outputTooLarge:
                // 同样不是连接问题。给出可执行的下一步,而不是"请重试"——
                // 原样重试只会再撞一次同样的上限。
                throw SSHServiceError.invalidCommandResponse(
                    "命令输出超过单次上限。请缩小范围(加 head / tail / grep),"
                    + "或先重定向到文件再分段读取。"
                )

            case .transport(let detail):
                // 只有这一类才真的该丢连接。
                dropClient(.exec, ifIdentityMatches: client)
                throw SSHServiceError.connectionFailed(
                    "连接中断,会话已重置,请重试。原始错误:\(detail)"
                )
            }
        }
    }

    /// 把 Citadel 专属错误映射进 `ExecFailure`,其余交给纯函数分类器。
    ///
    /// `CitadelError` 是个多 case 的 enum,不能整体 conform 到 `OutputTooLargeReporting`
    /// (那会让它的每个 case 都被当成输出过大),所以这一个 case 在这里单独匹配。
    private static func execFailure(for error: Error) -> ExecFailure {
        if case CitadelError.commandOutputTooLarge = error { return .outputTooLarge }
        return ExecFailureClassifier.classify(error)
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

    /// 给命令套上 cwd 与退出码标记(纯字符串,便于单测;shell 测试第 1 组守住真 shell 上的行为)。
    ///
    /// ⚠️ 命令前后必须是**换行**,不能写成同一行的 `{ cmd ; }`。模型很常生成的三种写法
    /// 在同一行形态下都会语法错误、连退出标记都打不出来:
    /// - `ls / # list`:`#` 把 `; }` 和 printf 一起注释掉
    /// - `sleep 1 &`:`& ;` 语法错误
    /// - `echo hi;`:`; ;` 语法错误
    ///
    /// cwd 用 `cd X && ( … )` 包住整条命令,而不是只接在第一条前面:
    /// 原来的 `cd X && cmd1; cmd2` 在 cd 失败时,cmd2 会在家目录里照跑。
    ///
    /// ⚠️ 命令必须放进子 shell `( )`,不能用花括号 `{ }`。花括号在当前 shell 里执行,
    /// 命令里的 `exit`(`make || exit 1`、脚本式的 `exit 0`)会把整个 shell 退掉,
    /// 退出标记打不出来;Citadel 随即按非零退出码抛 `CommandFailed`,
    /// **已经产生的输出整段丢失**,模型只拿到一句「没有取到输出」。
    /// 与 `JobTools` 的 `( )` 是同一个坑(硬约束 8c)。shell 测试第 1 组守着这一条。
    static func wrap(command: String, cwd: String?, marker: String) -> String {
        let body: String
        if let cwd, !cwd.isEmpty {
            body = "{ cd \(shellQuoted(cwd)) && (\n\(command)\n); }"
        } else {
            body = "(\n\(command)\n)"
        }
        return "\(body) 2>&1; printf '\n\(marker)%d__' \"$?\""
    }

    // MARK: - 输出解析

    /// 把「执行 vs 超时」的赛跑结果落成 `CommandResult`。
    ///
    /// 超时必须报超时:伪装成「未收到退出状态」或「连接中断」会让模型无意义地重试一条
    /// 注定超时的命令,还会丢掉一条其实只该重建的连接(硬约束 5c)。
    static func settle(_ race: ExecRace<String>, marker: String, command: String) throws -> CommandResult {
        switch race {
        case .value(let raw):
            return try parse(raw: raw, marker: marker)
        case .timedOut(let raw):
            // 超时那一刻命令其实已经跑完(输出里带着退出标记):如实返回,不要报假超时。
            if let raw, let parsed = try? parse(raw: raw, marker: marker) { return parsed }
            throw SSHServiceError.commandTimedOut(command)
        }
    }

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
        let (files, filesTask, sftpSession, sftpTask) = lock.withLock {
            let snapshot = (filesClient, filesConnectTask, sftp, sftpOpenTask)
            filesClient = nil
            filesConnectTask = nil
            sftp = nil
            sftpOpenTask = nil
            sftpListingCount = 0
            return snapshot
        }
        execTask?.cancel()
        terminalTask?.cancel()
        filesTask?.cancel()
        sftpTask?.cancel()
        try? await exec?.close()
        try? await terminal?.close()
        try? await sftpSession?.close()
        try? await files?.close()
    }

    // MARK: - 文件管理(SFTP)

    /// 每个 SFTP 会话最多列多少次目录就换一个新会话。
    ///
    /// Citadel 0.12 的 `listDirectory` 打开目录句柄后**从不关闭**,服务器上的
    /// sftp-server 进程每列一次就多占一个文件描述符;文件页每几秒刷新一次的话,
    /// 一小时就能撞上 `ulimit -n`(常见 1024),之后整个 SFTP 会话报错。
    /// 关掉 SFTP 通道会让 sftp-server 进程退出、句柄全部释放,而重开一个通道
    /// 只是在现有 SSH 连接上多一次往返。Citadel 修好之后可以删掉这套计数。
    private static let listingsPerSFTPSession = 64

    private func sftpClient() async throws -> SFTPClient {
        enum Acquisition {
            case ready(SFTPClient)
            case pending(Task<SFTPClient, Error>)
        }
        let acquisition: Acquisition = lock.withLock {
            if let existing = sftp, existing.isActive { return .ready(existing) }
            sftp = nil
            if let inflight = sftpOpenTask { return .pending(inflight) }
            let task = Task { try await self.openSFTPSession() }
            sftpOpenTask = task
            return .pending(task)
        }
        switch acquisition {
        case .ready(let client): return client
        case .pending(let task): return try await task.value
        }
    }

    private func openSFTPSession() async throws -> SFTPClient {
        defer { lock.withLock { sftpOpenTask = nil } }
        let client = try await connectedClient(for: .files)
        do {
            let session = try await client.openSFTP()
            if Task.isCancelled {
                try? await session.close()
                throw CancellationError()
            }
            lock.withLock {
                sftp = session
                sftpListingCount = 0
            }
            return session
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // SSH 连接是好的,只是开不出 SFTP 通道——最常见的原因是服务器没配 sftp 子系统。
            throw RemoteFileError.operationFailed(
                "无法打开 SFTP 会话。服务器可能没有启用 SFTP"
                + "(sshd_config 里的 Subsystem sftp)。原始错误:\(String(describing: error))"
            )
        }
    }

    /// 列目录次数到上限、且没有传输在进行时,关掉当前 SFTP 会话,下次用时重开。
    private func recycleSFTPIfNeeded() {
        let stale: SFTPClient? = lock.withLock {
            guard sftpListingCount >= Self.listingsPerSFTPSession, activeTransfers == 0 else {
                return nil
            }
            let old = sftp
            sftp = nil
            sftpListingCount = 0
            return old
        }
        if let stale { Task { try? await stale.close() } }
    }

    /// 传输层故障:丢掉 SFTP 会话与它底下的连接。
    private func dropFiles(_ session: SFTPClient) {
        let client: SSHClient? = lock.withLock {
            guard sftp === session else { return nil }
            sftp = nil
            let old = filesClient
            filesClient = nil
            return old
        }
        Task {
            try? await session.close()
            try? await client?.close()
        }
    }

    /// 服务器明确拒绝的操作 → `RemoteFileError`;其余返回 nil,当传输故障处理。
    private static func fileError(_ error: Error, path: String) -> RemoteFileError? {
        let status: SFTPMessage.Status
        if let direct = error as? SFTPMessage.Status {
            status = direct
        } else if case SFTPError.errorStatus(let wrapped) = error {
            status = wrapped
        } else {
            return nil
        }
        switch status.errorCode {
        case .noSuchFile: return .notFound(path)
        case .permissionDenied: return .permissionDenied(path)
        case .noConnection, .connectionLost: return nil
        default:
            let message = status.message.trimmingCharacters(in: .whitespacesAndNewlines)
            return .operationFailed(message.isEmpty ? status.errorCode.debugDescription : message)
        }
    }

    private func withSFTP<T>(
        _ path: String, _ body: (SFTPClient) async throws -> T
    ) async throws -> T {
        let session = try await sftpClient()
        do {
            return try await body(session)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as RemoteFileError {
            throw error
        } catch {
            if let mapped = Self.fileError(error, path: path) { throw mapped }
            dropFiles(session)
            throw RemoteFileError.connectionLost(String(describing: error))
        }
    }

    private static func sftpPath(_ path: String) -> String {
        let converted = CacheFolder.sftpPath(path)
        return converted.isEmpty ? "." : converted
    }

    func realPath(_ path: String) async throws -> String {
        try await withSFTP(path) { try await $0.getRealPath(atPath: Self.sftpPath(path)) }
    }

    func listDirectory(_ path: String) async throws -> [RemoteFileEntry] {
        recycleSFTPIfNeeded()
        let entries = try await withSFTP(path) { session -> [RemoteFileEntry] in
            let directory = try await session.getRealPath(atPath: Self.sftpPath(path))
            let names = try await session.listDirectory(atPath: directory)
            return names.flatMap(\.components)
                .filter { $0.filename != "." && $0.filename != ".." }
                .map { component in
                    let attributes = component.attributes
                    return RemoteFileEntry(
                        name: component.filename,
                        path: RemoteFileEntry.join(directory, component.filename),
                        kind: RemoteFileEntry.kind(fromPermissions: attributes.permissions),
                        size: attributes.size,
                        modifiedAt: attributes.accessModificationTime?.modificationTime,
                        permissions: attributes.permissions
                    )
                }
        }
        lock.withLock { sftpListingCount += 1 }
        return entries
    }

    func itemKind(_ path: String) async throws -> RemoteFileEntry.Kind {
        try await withSFTP(path) { session in
            // stat 跟随符号链接,正好是「点进一个链接」时想知道的。
            let attributes = try await session.getAttributes(at: Self.sftpPath(path))
            return RemoteFileEntry.kind(fromPermissions: attributes.permissions)
        }
    }

    func exists(_ path: String) async throws -> Bool {
        do {
            _ = try await itemKind(path)
            return true
        } catch RemoteFileError.notFound {
            return false
        }
    }

    /// 单次读写的块大小。OpenSSH 新版 sftp-server 一次最多回 256KB,老版本 64KB;
    /// 回得少也没关系,按实际收到的字节数推进偏移。
    private static let transferChunk = 256 * 1024

    private func beginTransfer() { lock.withLock { activeTransfers += 1 } }
    private func endTransfer() { lock.withLock { activeTransfers -= 1 } }

    func download(
        _ remotePath: String, to localURL: URL,
        progress: @escaping @Sendable (UInt64) -> Void
    ) async throws {
        let fm = FileManager.default
        try? fm.removeItem(at: localURL)
        guard fm.createFile(atPath: localURL.path, contents: nil) else {
            throw RemoteFileError.operationFailed("无法在本机创建临时文件。")
        }
        beginTransfer()
        defer { endTransfer() }
        do {
            let output = try FileHandle(forWritingTo: localURL)
            defer { try? output.close() }
            try await withSFTP(remotePath) { session in
                try await session.withFile(filePath: Self.sftpPath(remotePath), flags: .read) { file in
                    var offset: UInt64 = 0
                    while true {
                        try Task.checkCancellation()
                        var chunk = try await file.read(from: offset, length: UInt32(Self.transferChunk))
                        guard chunk.readableBytes > 0,
                              let bytes = chunk.readBytes(length: chunk.readableBytes)
                        else { break }
                        try output.write(contentsOf: bytes)
                        offset += UInt64(bytes.count)
                        progress(offset)
                    }
                }
            }
        } catch {
            // 半截的文件比没有更糟——用户可能当它是完整的去打开。
            try? fm.removeItem(at: localURL)
            throw error
        }
    }

    func upload(
        from localURL: URL, to remotePath: String, overwrite: Bool,
        progress: @escaping @Sendable (UInt64) -> Void
    ) async throws {
        let target = Self.sftpPath(remotePath)
        let targetExists = try await exists(remotePath)
        if targetExists, !overwrite { throw RemoteFileError.alreadyExists(remotePath) }

        // 新文件先写到同目录下的临时名、传完再改名:工作区里的附件随时可能被
        // AI 读,不能让它读到一个传了一半的文件。
        // 覆盖已有文件则直接截断写入——改名会丢掉原文件的权限与属主(同硬约束 8 的理由)。
        let parent = (target as NSString).deletingLastPathComponent
        let name = (target as NSString).lastPathComponent
        let staging = targetExists
            ? target
            : (parent.isEmpty ? "" : parent + "/") + ".\(name).sshfox-part-\(Self.makeNonce())"
        let flags: SFTPOpenFileFlags = targetExists ? [.write, .truncate] : [.write, .create, .forceCreate]

        let input = try FileHandle(forReadingFrom: localURL)
        defer { try? input.close() }
        beginTransfer()
        defer { endTransfer() }

        do {
            try await withSFTP(remotePath) { session in
                try await session.withFile(filePath: staging, flags: flags) { file in
                    var offset: UInt64 = 0
                    while true {
                        try Task.checkCancellation()
                        guard let data = try input.read(upToCount: Self.transferChunk), !data.isEmpty else {
                            break
                        }
                        try await file.write(ByteBuffer(bytes: data), at: offset)
                        offset += UInt64(data.count)
                        progress(offset)
                    }
                }
                if staging != target {
                    try await session.rename(at: staging, to: target)
                }
            }
        } catch {
            if staging != target {
                // 尽力清理临时文件;连接断了就清不掉,它以 `.` 开头、名字里带 sshfox-part,不会被误认。
                try? await withSFTP(staging) { try await $0.remove(at: staging) }
            }
            throw error
        }
    }

    func createDirectory(_ path: String, permissions: UInt32?) async throws {
        var attributes = SFTPFileAttributes.none
        attributes.permissions = permissions
        try await withSFTP(path) {
            try await $0.createDirectory(atPath: Self.sftpPath(path), attributes: attributes)
        }
    }

    func remove(_ path: String, isDirectory: Bool) async throws {
        try await withSFTP(path) { session in
            if isDirectory {
                try await session.rmdir(at: Self.sftpPath(path))
            } else {
                try await session.remove(at: Self.sftpPath(path))
            }
        }
    }

    func rename(_ path: String, to newPath: String) async throws {
        if try await exists(newPath) { throw RemoteFileError.alreadyExists(newPath) }
        try await withSFTP(path) {
            try await $0.rename(at: Self.sftpPath(path), to: Self.sftpPath(newPath))
        }
    }
}

/// 按主机复用 SSH 连接;主机配置(含已信任公钥)或凭据变化时自动重建会话。
actor SSHSessionManager {
    nonisolated let jumpResolver: SSHRoute.Resolver?

    init(jumpResolver: SSHRoute.Resolver? = nil) {
        self.jumpResolver = jumpResolver
    }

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

    #if os(macOS)
    /// 「本机」(`SSHHost.local`)的执行与文件通道。无状态、不建连接,全 App 共用一个;
    /// 每条命令各是一个进程,任务之间的超时互不牵连(5e 担心的问题在本机不存在)。
    private let localService = LocalExecService()
    #endif

    func service(for host: SSHHost, secret: String) -> SSHService {
        #if os(macOS)
        if host.isLocal { return localService }
        #endif
        if let existing = services[host.id],
           Self.sameEndpoint(existing.host, host),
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
            jumpResolver: jumpResolver,
            onHostKeyCaptured: hostKeyHandler,
            onHostKeyCaptureFailed: failureHandler
        )
        services[host.id] = service
        secrets[host.id] = secret
        return service
    }

    /// 两份主机记录是否指向同一个连接端点。
    ///
    /// ⚠️ 不能用 `SSHHost` 的整体相等。它是合成的 Hashable,指纹和 `lastConnectedAt`
    /// 都参与比较,而首次连接采到指纹后数据库里的记录就变了:手里拿着旧快照的调用方
    /// (指标轮询每 2 秒一次)和拿着新记录的调用方(终端)会来回互相顶掉对方的会话,
    /// 表现为新主机的终端打开几秒就断。
    ///
    /// 指纹变化不需要在这里识别:重置指纹走 `dropSession`,
    /// TOFU 采到的指纹由 service 自己记住(`capturedTrustedKeys`)。
    static func sameEndpoint(_ a: SSHHost, _ b: SSHHost) -> Bool {
        a.hostname == b.hostname
            && a.port == b.port
            && a.username == b.username
            && a.authMethod == b.authMethod
            && a.jumpHostID == b.jumpHostID
    }

    /// 当前持有活跃连接的主机。纯内存查询,不发任何网络请求。
    func connectedHostIDs() -> Set<UUID> {
        var result: Set<UUID> = []
        #if os(macOS)
        result.insert(SSHHost.localID)
        #endif
        for (id, service) in services where service.hasLiveConnection {
            result.insert(id)
        }
        for lane in agentLanes.values where lane.service.hasLiveConnection {
            result.insert(lane.service.host.id)
        }
        return result
    }

    /// 当前是否还缓存着这台主机的会话(按主机共享的那条,或任一任务专属通道)。
    /// 纯内存查询:用来断言「删主机 / 改凭据之后旧连接确实被丢弃」。
    func hasSession(hostID: UUID) -> Bool {
        services[hostID] != nil || agentLanes.values.contains { $0.service.host.id == hostID }
    }

    // MARK: - 任务专属通道

    /// 每个 AI 任务一条自己的 exec 通道(独立的 service),键是 taskID。
    ///
    /// 为什么不和按主机共享的那条合用:命令超时必须 `close()` exec 连接才能解除 NIO 阻塞
    /// (硬约束 6)。任务能并行之后,A 的一条命令超时会把同主机上 B 正在跑的命令一起掐断,
    /// B 拿到传输错误再丢一次连接——硬约束 5c 记录过的那种级联。各走各的连接就没有这个问题。
    /// 见 docs/CONTROL_PLANE.md §2。
    private struct AgentLane {
        let service: CitadelSSHService
        let secret: String
    }
    private var agentLanes: [UUID: AgentLane] = [:]

    func agentService(for host: SSHHost, secret: String, taskID: UUID) -> SSHService {
        #if os(macOS)
        if host.isLocal { return localService }
        #endif
        if let lane = agentLanes[taskID],
           lane.service.host.id == host.id,
           Self.sameEndpoint(lane.service.host, host),
           lane.secret == secret {
            return lane.service
        }
        if let stale = agentLanes.removeValue(forKey: taskID) {
            Task { await stale.service.disconnect() }
        }
        let service = CitadelSSHService(
            host: host,
            secret: secret,
            jumpResolver: jumpResolver,
            onHostKeyCaptured: hostKeyHandler,
            onHostKeyCaptureFailed: hostKeyFailureHandler
        )
        agentLanes[taskID] = AgentLane(service: service, secret: secret)
        return service
    }

    /// 任务控制器回收时调用,关掉它的专属连接。
    func releaseAgentService(taskID: UUID) async {
        if let lane = agentLanes.removeValue(forKey: taskID) {
            await lane.service.disconnect()
        }
    }

    /// 文件管理用的服务。与 AI / 终端共用同一个按主机缓存的 service(同样的凭据比对与失效规则),
    /// 但内部走自己的第三条连接。
    func fileService(for host: SSHHost, secret: String) -> RemoteFileService {
        #if os(macOS)
        if host.isLocal { return localService }
        #endif
        // `service(for:)` 只会造出 CitadelSSHService,这里的强转不会失败。
        return service(for: host, secret: secret) as! CitadelSSHService
    }

    /// 凭据 / 指纹变更后调用(硬约束 4b)。任务专属通道同样持有旧 secret,一并断开并移出;
    /// 任务控制器在下一次 send 前发现凭据变了会重建 runtime,经 `agentService` 拿到新通道
    /// (见 `TaskChatViewModel.send`)。
    func dropSession(hostID: UUID) async {
        secrets.removeValue(forKey: hostID)
        if let service = services.removeValue(forKey: hostID) {
            await service.disconnect()
        }
        let stale = agentLanes.filter { $0.value.service.host.id == hostID }
        for (taskID, lane) in stale {
            agentLanes.removeValue(forKey: taskID)
            await lane.service.disconnect()
        }
    }
}

// MARK: - Citadel 错误类型的协议实现

/// 让 `ExecFailureClassifier` 认得出"命令以非零码退出"。
///
/// 放在这个文件是因为它是全工程唯一允许 import Citadel 的两处之一;
/// 协议本身定义在 `SSHService.swift`,那边不依赖 Citadel,所以分类逻辑可以单测。
extension SSHClient.CommandFailed: CommandExitReporting {
    var reportedExitCode: Int { exitCode }
}

// MARK: - 文件面板的断点续传及文本编辑

extension CitadelSSHService: BrowserFileService {
    private static func version(_ attrs: SFTPFileAttributes) throws -> FileCheckpoint.Version {
        guard let size = attrs.size, RemoteFileEntry.kind(fromPermissions: attrs.permissions) == .file else {
            throw RemoteFileError.operationFailed("无法取得普通文件大小。")
        }
        return .init(size: size, modified: attrs.accessModificationTime?.modificationTime)
    }

    private static func localVersion(_ url: URL) throws -> FileCheckpoint.Version {
        let info = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = info[.size] as? NSNumber, info[.type] as? FileAttributeType == .typeRegular else {
            throw RemoteFileError.operationFailed("请选择本机普通文件。")
        }
        return .init(size: size.uint64Value, modified: info[.modificationDate] as? Date)
    }

    /// SFTP v3 的修改时间只有秒精度，再核实文件开头和断点前的数据。
    /// 检查后本机文件指针停在续传处，每次续传最多多读 32 KB。
    private static func checkBoundary(_ remote: SFTPFile, local: FileHandle, offset: UInt64) async throws {
        let window: UInt64 = 16 * 1024
        let spans = offset <= window * 2 ? [0..<offset] : [0..<window, (offset - window)..<offset]
        for span in spans {
            try local.seek(toOffset: span.lowerBound)
            var position = span.lowerBound
            while position < span.upperBound {
                try Task.checkCancellation()
                var block = try await remote.read(from: position, length: UInt32(span.upperBound - position))
                guard block.readableBytes > 0, let bytes = block.readBytes(length: block.readableBytes),
                      try local.read(upToCount: bytes.count) == Data(bytes) else {
                    throw RemoteFileError.operationFailed("断点数据已变化，请移除传输后重新开始。")
                }
                position += UInt64(bytes.count)
            }
        }
    }

    func resumeDownload(_ path: String, to url: URL, checkpoint: FileCheckpoint,
                        progress: @escaping @Sendable (UInt64) -> Void) async throws {
        beginTransfer()
        defer { endTransfer() }
        let part = url.deletingLastPathComponent().appendingPathComponent(".sshfox-part-" + checkpoint.nonce)
        try await withSFTP(path) { session in
            try await session.withFile(filePath: Self.sftpPath(path), flags: .read) { file in
                let version = try Self.version(await file.readAttributes())
                var offset = try checkpoint.resumeOffset(for: version)
                if offset == 0 {
                    try Data().write(to: part, options: .atomic)
                    checkpoint.registerCleanup { try? FileManager.default.removeItem(at: part) }
                }
                let output = try FileHandle(forUpdating: part)
                defer { try? output.close() }
                guard try output.seekToEnd() == offset else {
                    throw RemoteFileError.operationFailed("本机临时文件大小不符，请重新下载。")
                }
                try await Self.checkBoundary(file, local: output, offset: offset)
                progress(offset)
                while offset < version.size {
                    try Task.checkCancellation()
                    var chunk = try await file.read(from: offset, length: UInt32(Self.transferChunk))
                    guard chunk.readableBytes > 0, let bytes = chunk.readBytes(length: chunk.readableBytes) else {
                        throw RemoteFileError.operationFailed("下载提前结束，源文件可能已经改变。")
                    }
                    try output.write(contentsOf: bytes)
                    offset += UInt64(bytes.count)
                    checkpoint.advance(offset)
                    progress(offset)
                }
                guard offset == version.size, try Self.version(await file.readAttributes()) == version else {
                    throw RemoteFileError.operationFailed("下载期间文件发生变化，请重新下载。")
                }
            }
        }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: part, to: url)
        checkpoint.finish()
    }

    func resumeUpload(from url: URL, to path: String, checkpoint: FileCheckpoint,
                      progress: @escaping @Sendable (UInt64) -> Void) async throws {
        let version = try Self.localVersion(url)
        let start = try checkpoint.resumeOffset(for: version)
        let target = Self.sftpPath(path)
        let parent = (target as NSString).deletingLastPathComponent
        let part = (parent.isEmpty ? "" : parent + "/") + ".sshfox-part-" + checkpoint.nonce
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        beginTransfer()
        defer { endTransfer() }
        if try await exists(path) { throw RemoteFileError.alreadyExists(path) }
        let present = try await exists(part)
        if present {
            guard checkpoint.hasPartialFile else { throw RemoteFileError.alreadyExists(part) }
            let actual = try await realPath(part)
            let expected = RemoteFileEntry.join(try await realPath(parent.isEmpty ? "." : parent), (part as NSString).lastPathComponent)
            guard actual == expected else { throw RemoteFileError.operationFailed("临时文件路径已改变。") }
        } else if start != 0 {
            throw RemoteFileError.operationFailed("远端断点已不存在，请重新上传。")
        }

        try await withSFTP(path) { session in
            let flags: SFTPOpenFileFlags = present ? [.read, .write] : [.read, .write, .create, .forceCreate]
            var attrs = SFTPFileAttributes.none
            attrs.permissions = 0o600
            try await session.withFile(filePath: part, flags: flags, attributes: attrs) { file in
                // 只用当前会话尽力清理。面板销毁时绝不能拿改密前的旧凭据重新建立连接。
                checkpoint.registerCleanup {
                    if session.isActive { Task { try? await session.remove(at: part) } }
                }
                let received = try Self.version(await file.readAttributes()).size
                // 断线可能发生在服务器已写完一块、客户端还没收到确认之间。
                guard received >= start, received <= version.size, received - start <= UInt64(Self.transferChunk) else {
                    throw RemoteFileError.operationFailed("远端断点大小不符，请重新上传。")
                }
                try await Self.checkBoundary(file, local: input, offset: start)
                var offset = start
                progress(offset)
                while offset < version.size {
                    try Task.checkCancellation()
                    guard let bytes = try input.read(upToCount: Self.transferChunk), !bytes.isEmpty else {
                        throw RemoteFileError.operationFailed("本机文件提前结束。")
                    }
                    try await file.write(ByteBuffer(bytes: bytes), at: offset)
                    offset += UInt64(bytes.count)
                    checkpoint.advance(offset)
                    progress(offset)
                }
                guard offset == version.size, try Self.localVersion(url) == version,
                      try Self.version(await file.readAttributes()).size == offset else {
                    throw RemoteFileError.operationFailed("上传期间文件发生变化，请重新上传。")
                }
            }
            try Task.checkCancellation()
            try await session.rename(at: part, to: target)
            checkpoint.finish()
        }
    }

    private static func readTextBytes(_ file: SFTPFile) async throws -> Data {
        guard try version(await file.readAttributes()).size <= UInt64(EditableFile.limit) else {
            throw RemoteFileError.operationFailed("编辑器只支持 1 MB 以内的文本文件。")
        }
        var data = Data()
        while data.count <= EditableFile.limit {
            try Task.checkCancellation()
            var chunk = try await file.read(from: UInt64(data.count), length: UInt32(transferChunk))
            guard chunk.readableBytes > 0, let bytes = chunk.readBytes(length: chunk.readableBytes) else { break }
            data.append(contentsOf: bytes)
        }
        _ = try EditableFile.decode(data)
        return data
    }

    func readEditableFile(_ path: String) async throws -> Data {
        guard try await realPath(path) == path else {
            throw RemoteFileError.operationFailed("仅支持直接打开普通文件。")
        }
        beginTransfer()
        defer { endTransfer() }
        return try await withSFTP(path) { session in
            try await session.withFile(filePath: path, flags: .read) { file in
                try await Self.readTextBytes(file)
            }
        }
    }

    private static func writeTextBytes(_ data: Data, to file: SFTPFile) async throws {
        for start in stride(from: 0, to: data.count, by: transferChunk) {
            let end = min(start + transferChunk, data.count)
            try await file.write(ByteBuffer(bytes: data[start..<end]), at: UInt64(start))
        }
    }

    func saveEditableFile(_ path: String, original: Data, replacement: Data) async throws {
        _ = try EditableFile.decode(replacement)
        guard try await realPath(path) == path else {
            throw RemoteFileError.operationFailed("文件路径已经改变，已停止保存。")
        }
        beginTransfer()
        defer { endTransfer() }
        let backup = RemoteFileEntry.join((path as NSString).deletingLastPathComponent, ".sshfox-original-" + UUID().uuidString)
        // 同一文件句柄完成内容比对与原地写入，保留原文件权限和属主。先落一份私有恢复副本。
        try await withSFTP(path) { session in
            try await session.withFile(filePath: path, flags: [.read, .write]) { file in
                guard try await Self.readTextBytes(file) == original else {
                    throw RemoteFileError.operationFailed("远端已有其他修改，请复制当前草稿后重新加载。")
                }
                var attrs = SFTPFileAttributes.none
                attrs.permissions = 0o600
                try await session.withFile(filePath: backup, flags: [.write, .create, .forceCreate], attributes: attrs) {
                    try await Self.writeTextBytes(original, to: $0)
                }
                do {
                    guard try await Self.readTextBytes(file) == original else {
                        throw RemoteFileError.operationFailed("远端已变化，未写入。")
                    }
                    try Task.checkCancellation()
                    try await Self.writeTextBytes(replacement, to: file)
                    if replacement.count < original.count {
                        var truncate = SFTPFileAttributes.none
                        truncate.size = UInt64(replacement.count)
                        try await file.setAttributes(to: truncate)
                    }
                    guard try await Self.readTextBytes(file) == replacement else {
                        throw RemoteFileError.operationFailed("写入后校验失败。")
                    }
                } catch {
                    throw RemoteFileError.operationFailed("保存未完成。原件副本在 \(backup) 。\(error.localizedDescription)")
                }
            }
            do {
                try await session.remove(at: backup)
            } catch {
                throw RemoteFileError.operationFailed("内容已写入，未能删除原件副本 \(backup)。")
            }
        }
    }
}

// MARK: - 端口转发

extension CitadelSSHService {
    /// 每条规则独占一个服务实例。监听端口仅绑定回环，停止时关闭底层连接及所有子通道。
    func forward(_ rule: ForwardRule, ready: @escaping @MainActor @Sendable () -> Void) async throws {
        guard rule.valid, rule.hostID == host.id else { throw SSHServiceError.connectionFailed("转发规则无效。") }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let client = try await connectedClient(for: .exec)
            try Task.checkCancellation()
            if rule.reverse {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask {
                        // Citadel 0.12 高层接口把 SSHChannelData 当作 ByteBuffer，首包会触发断言。
                        try await client.withRemotePortForward(host: "127.0.0.1", port: rule.listenPort,
                            onOpen: { _ in await ready() }, handleChannel: { remote, _ in
                                remote.setOption(ChannelOptions.autoRead, value: false).flatMap {
                                    remote.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                                }.flatMap {
                                    remote.pipeline.addHandler(ForwardCodec())
                                }.flatMap {
                                    ClientBootstrap(group: remote.eventLoop)
                                        .channelOption(ChannelOptions.autoRead, value: false)
                                        .channelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                                        .channelInitializer { local in
                                            local.pipeline.addHandler(ForwardPipe(peer: remote)).flatMap {
                                                remote.pipeline.addHandler(ForwardPipe(peer: local))
                                            }
                                        }.connect(host: rule.destination, port: rule.targetPort).map { _ in () }
                                }
                            })
                    }
                    group.addTask {
                        while client.isConnected { try await Task.sleep(for: .seconds(1)) }
                        throw SSHServiceError.notConnected
                    }
                    defer { group.cancelAll() }
                    _ = try await group.next()
                }
                return
            }
            let listener = try await ServerBootstrap(group: client.eventLoop)
                .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(ChannelOptions.autoRead, value: false)
                .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
                .childChannelInitializer { local in
                    let promise = local.eventLoop.makePromise(of: Void.self)
                    Task {
                        do {
                            guard let address = local.remoteAddress else { throw SSHServiceError.notConnected }
                            let request = SSHChannelType.DirectTCPIP(targetHost: rule.destination,
                                targetPort: rule.targetPort, originatorAddress: address)
                            _ = try await client.createDirectTCPIPChannel(using: request) { remote in
                                remote.setOption(ChannelOptions.autoRead, value: false).flatMap {
                                    local.pipeline.addHandler(ForwardPipe(peer: remote))
                                }.flatMap {
                                    remote.pipeline.addHandler(ForwardPipe(peer: local))
                                }
                            }
                            promise.succeed(())
                        } catch { promise.fail(error) }
                    }
                    return promise.futureResult
                }.bind(host: "127.0.0.1", port: rule.listenPort).get()
            do {
                try Task.checkCancellation()
                await ready()
                while listener.isActive && client.isConnected {
                    try await Task.sleep(for: .milliseconds(300))
                }
            } catch {
                try? await listener.close()
                throw error
            }
            try? await listener.close()
        } onCancel: {
            // 反向监听由 sshd 持有。先让 Citadel 的取消处理发出取消请求并等服务器确认，
            // 否则先关连接会让上层误以为监听端口已释放。无响应时再关闭这条独立连接。
            if rule.reverse, let retiring = self.lock.withLock({ self.execClient }) {
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    if retiring.isConnected { try? await retiring.close() }
                }
            } else {
                Task { await self.disconnect() }
            }
        }
    }
}

/// 两边共用 SSH 的事件循环。写完一批再读下一批，限制慢接收端占用的内存。
private final class ForwardPipe: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    private let peer: Channel
    private var lastWrite: EventLoopFuture<Void>?
    init(peer: Channel) { self.peer = peer }
    func channelActive(context: ChannelHandlerContext) {
        context.fireChannelActive()
        context.read()
    }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        lastWrite = peer.write(unwrapInboundIn(data))
    }
    func channelReadComplete(context: ChannelHandlerContext) {
        let channel = context.channel
        peer.flush()
        guard let lastWrite else { channel.read(); return }
        self.lastWrite = nil
        lastWrite.whenComplete { result in
            switch result {
            case .success: channel.read()
            case .failure: channel.close(promise: nil)
            }
        }
    }
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event {
            peer.close(mode: .output, promise: nil)
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }
    func channelInactive(context: ChannelHandlerContext) {
        peer.close(promise: nil)
        context.fireChannelInactive()
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// 远程转发通道传递 SSH 数据帧，本地 TCP 管线只接收字节。
private final class ForwardCodec: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        guard frame.type == .channel, case .byteBuffer(let bytes) = frame.data else {
            context.close(promise: nil)
            return
        }
        context.fireChannelRead(wrapInboundOut(bytes))
    }
    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let frame = SSHChannelData(type: .channel, data: .byteBuffer(unwrapOutboundIn(data)))
        context.write(wrapOutboundOut(frame), promise: promise)
    }
}
