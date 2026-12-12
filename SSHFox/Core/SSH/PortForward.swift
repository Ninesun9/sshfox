import Foundation
import Combine
import Darwin

struct ForwardRule: Identifiable, Codable, Hashable, Sendable {
    var id = UUID()
    var hostID: UUID
    var reverse: Bool
    var listenPort: Int
    var destination: String
    var targetPort: Int

    static func validDestination(_ input: String) -> Bool {
        // 仅允许非空、可打印 ASCII，拒绝空白、控制字符及非 ASCII。
        guard input.utf8.count <= 254 else { return false }
        let bytes = Array(input.utf8)
        guard !bytes.isEmpty, bytes.allSatisfy({ $0 > 32 && $0 < 127 }) else { return false }

        // inet_pton 严格校验地址，并拒绝方括号及 IPv6 zone。
        var ipv4 = in_addr()
        if input.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 { return true }
        var ipv6 = in6_addr()
        if input.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 { return true }

        // 非合法地址的纯数字点串不得回退为 DNS 名。
        guard !bytes.allSatisfy({ $0 == 46 || ($0 >= 48 && $0 <= 57) }) else { return false }
        var host = bytes
        if host.last == 46 { host.removeLast() }
        guard (1...253).contains(host.count) else { return false }

        // DNS 标签只能包含 ASCII 字母、数字和连字符，且两端不能是连字符。
        let alnum: (UInt8) -> Bool = {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122)
        }
        return host.split(separator: 46, omittingEmptySubsequences: false).allSatisfy { label in
            guard let first = label.first, let last = label.last, label.count <= 63 else { return false }
            return alnum(first) && alnum(last) && label.allSatisfy { alnum($0) || $0 == 45 }
        }
    }

    var valid: Bool {
        (1...65535).contains(listenPort) && (1...65535).contains(targetPort)
            && Self.validDestination(destination)
            && (!reverse || destination == "127.0.0.1")
    }
}

/// 规则可以保存，监听只在明确点击启动后建立，独立于普通终端和任务。
@MainActor
final class PortForwards: ObservableObject {
    @Published private(set) var rules: [ForwardRule] = []
    @Published private(set) var states: [UUID: String] = [:]
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var routes: [UUID: Set<UUID>] = [:]
    private let key = "sshfox.portForwards.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let items = try? JSONDecoder().decode([ForwardRule].self, from: data) {
            rules = items.filter(\.valid)
        }
    }

    func add(_ rule: ForwardRule) {
        guard rule.valid else { return }
        rules.append(rule)
        save()
    }

    func remove(_ rule: ForwardRule) {
        guard !active(rule) else { return }
        rules.removeAll { $0.id == rule.id }
        states[rule.id] = nil
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(rules), forKey: key)
    }

    func active(_ rule: ForwardRule) -> Bool { jobs[rule.id] != nil }

    func stop(_ rule: ForwardRule) {
        guard let job = jobs[rule.id] else { return }
        states[rule.id] = "正在关闭…"
        job.cancel()
    }

    func invalidate(_ hostID: UUID) {
        for rule in rules where routes[rule.id]?.contains(hostID) == true { stop(rule) }
    }

    func start(_ rule: ForwardRule, app: AppState) {
        guard rule.valid, !active(rule) else { return }
        guard let host = app.database.host(id: rule.hostID), !host.isLocal,
              let secret = app.hostSecret(for: host), !secret.isEmpty else {
            states[rule.id] = "服务器不存在或缺少凭据"
            return
        }
        guard host.hasTrustedHostKey else {
            states[rule.id] = "请先连接服务器并核对指纹"
            return
        }
        do {
            let hops = try SSHRoute.gateways(for: host, hosts: app.database.hosts)
            routes[rule.id] = Set(hops.map(\.id) + [host.id])
        } catch {
            states[rule.id] = error.localizedDescription
            return
        }
        states[rule.id] = "正在连接…"
        let service = CitadelSSHService(host: host, secret: secret, jumpResolver: app.sshSessions.jumpResolver)
        jobs[rule.id] = Task { [weak self] in
            var result: String?
            do {
                try await service.forward(rule) { [weak self] in
                    self?.states[rule.id] = "正在转发"
                }
                result = "连接已断开"
            } catch {
                result = "转发中断，请检查端口占用及服务器转发权限。\(error.localizedDescription)"
            }
            await service.disconnect()
            self?.states[rule.id] = Task.isCancelled ? nil : result
            self?.routes[rule.id] = nil
            self?.jobs[rule.id] = nil
        }
    }
}
