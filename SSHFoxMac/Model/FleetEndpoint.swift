import Foundation
import Network

/// 默认按 SSH 入口归组，不根据用户名、私钥或服务器公钥推断物理机器。
struct FleetEndpoint: Hashable {
    let address: String
    let port: Int
    let jump: UUID?
    init(_ host: SSHHost) {
        let raw = host.hostname.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[] ."))
        if let ip = IPv6Address(raw) { address = ip.debugDescription }
        else { address = raw }
        port = host.port
        jump = host.jumpHostID
    }

    var automatic: Bool {
        if let ip = IPv4Address(address) {
            let b = Array(ip.rawValue)
            return ![0,10,127].contains(b[0]) && b[0] < 224 &&
                !(b[0] == 172 && (16...31).contains(b[1])) &&
                !(b[0] == 192 && b[1] == 168) && !(b[0] == 169 && b[1] == 254) &&
                !(b[0] == 100 && (64...127).contains(b[1]))
        }
        if let ip = IPv6Address(address) { return ip.rawValue.first.map { $0 & 0xe0 == 0x20 } ?? false }
        // 域名可能是代码托管、跳板或内网别名，需用户明确加入。
        return false
    }

    static func pool(_ hosts: [SSHHost], profiles: [UUID:ResourceProfile], spaces: [Workspace]) -> [SSHHost] {
        let work = Set(spaces.map(\.hostID))
        func priority(_ h: SSHHost) -> Int {
            let p = profiles[h.id]
            return (p?.fleetMember == true ? 32 : 0) + (p?.inboxWorkspaceID != nil ? 16 : 0)
                + (work.contains(h.id) ? 8 : 0) + (h.hasTrustedHostKey ? 4 : 0)
                + (p != nil ? 2 : 0) + (h.lastConnectedAt != nil ? 1 : 0)
        }
        // 用户移出整组后，新导入的同地址别名不能偷偷恢复自动派发。
        let managed = Set(hosts.filter { profiles[$0.id]?.fleetMember != nil }.map(Self.init))
        var chosen: [Self:SSHHost] = [:]
        for host in hosts where !host.isLocal {
            let key = Self(host)
            guard profiles[host.id]?.fleetMember ?? (key.automatic && !managed.contains(key)) else { continue }
            if let prior = chosen[key], priority(prior) >= priority(host) { continue }
            chosen[key] = host
        }
        return hosts.filter { chosen[Self($0)]?.id == $0.id }
    }
}

extension AppDatabase {
    var fleetHosts: [SSHHost] { FleetEndpoint.pool(hosts, profiles: resources, spaces: workspaces) }
    func setFleetHost(_ host: SSHHost, enabled: Bool) {
        for item in hosts where FleetEndpoint(item) == FleetEndpoint(host) {
            var profile = resources[item.id] ?? ResourceProfile()
            profile.fleetMember = enabled && item.id == host.id
            saveResource(profile, id: item.id)
        }
    }
}
