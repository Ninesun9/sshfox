import Foundation

/// 按主机复用 SSH 连接;主机配置(含已信任公钥)或凭据变化时自动重建会话。
actor SSHSessionManager {
    nonisolated let jumpResolver: SSHRoute.Resolver?

    init(jumpResolver: SSHRoute.Resolver? = nil) {
        self.jumpResolver = jumpResolver
    }

    /// 同一 UUID 在主机和任务两个命名空间中也不能共用连接。
    private enum ChannelKey: Hashable {
        case host(UUID)
        case task(UUID)
    }

    private struct Session {
        let service: CitadelSSHService
        let secret: String
    }

    private var sessions: [ChannelKey: Session] = [:]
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
        session(for: host, secret: secret, key: .host(host.id))
    }

    /// 文件连接在服务内部独立建立，按主机复用同一份凭据快照。
    func fileService(for host: SSHHost, secret: String) -> RemoteFileService {
        session(for: host, secret: secret, key: .host(host.id))
    }

    /// 每个任务独占命令通道，超时关闭连接不能中断同主机的其他任务。
    func agentService(for host: SSHHost, secret: String, taskID: UUID) -> SSHService {
        session(for: host, secret: secret, key: .task(taskID))
    }

    private func session(for host: SSHHost, secret: String, key: ChannelKey) -> SSHService & RemoteFileService {
        #if os(macOS)
        if host.isLocal { return localService }
        #endif
        if let existing = sessions[key] {
            let previous = existing.service.host
            if previous.id == host.id, Self.sameEndpoint(previous, host), existing.secret == secret {
                return existing.service
            }
            Task { await existing.service.disconnect() }
        }
        let service = CitadelSSHService(
            host: host, secret: secret, jumpResolver: jumpResolver,
            onHostKeyCaptured: hostKeyHandler, onHostKeyCaptureFailed: hostKeyFailureHandler
        )
        sessions[key] = Session(service: service, secret: secret)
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
        for session in sessions.values where session.service.hasLiveConnection {
            result.insert(session.service.host.id)
        }
        return result
    }

    func hasSession(hostID: UUID) -> Bool {
        sessions.values.contains { $0.service.host.id == hostID }
    }

    func releaseAgentService(taskID: UUID) async {
        await sessions.removeValue(forKey: .task(taskID))?.service.disconnect()
    }

    /// 在第一个 await 前移除全部旧通道，避免断开期间复用旧凭据或误删新会话。
    func dropSession(hostID: UUID) async {
        let stale = sessions.filter { $0.value.service.host.id == hostID }
        for key in stale.keys { sessions.removeValue(forKey: key) }
        for session in stale.values { await session.service.disconnect() }
    }
}
