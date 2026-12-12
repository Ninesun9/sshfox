import Foundation

/// 只保存下一跳的主机 ID。每次建连时读取路线，断链时禁止绕过跳板直连。
enum SSHRoute {
    typealias Resolver = @MainActor @Sendable (SSHHost) throws -> [Hop]
    struct Hop: Sendable {
        let host: SSHHost
        let secret: String
    }

    static func gateways(for target: SSHHost, hosts: [SSHHost]) throws -> [SSHHost] {
        var seen: Set<UUID> = [target.id]
        var chain: [SSHHost] = []
        var next = target.jumpHostID
        while let id = next {
            guard seen.insert(id).inserted else {
                throw SSHServiceError.connectionFailed("跳板机设置形成循环，请检查连接路线。")
            }
            guard let gateway = hosts.first(where: { $0.id == id }), !gateway.isLocal else {
                throw SSHServiceError.connectionFailed("跳板机不存在，请重新选择。")
            }
            guard gateway.hasTrustedHostKey else {
                throw SSHServiceError.connectionFailed("请先连接跳板机「\(gateway.name)」并核对服务器指纹。")
            }
            chain.append(gateway)
            next = gateway.jumpHostID
        }
        return chain.reversed()
    }
}
