import Foundation

/// 只用配置做第一轮筛选。无资格加入本次任务的主机无需建连。
struct ChatSelection {
    struct Result: Identifiable {
        let host: SSHHost
        let reason: String
        let score: Double?
        let memory: Double
        var id: UUID { host.id }
    }
    let use: ResourceUse
    let size: Int
    let now: Date

    func exclusion(_ host: SSHHost, _ profile: ResourceProfile) -> String? {
        if !host.hasTrustedHostKey { return "尚未核对指纹" }
        if profile.excluded == true { return "已排除自动选择" }
        if (profile.daysLeft(now: now) ?? 1) <= 0 { return "已到续费日" }
        if use == .download {
            if (profile.mbps ?? 0) <= 0 { return "缺少下行带宽" }
            if let remaining = profile.trafficGiB, remaining < max(1, size) { return "剩余流量不足" }
        }
        return nil
    }

    func needsSample(_ host: SSHHost, _ profile: ResourceProfile) -> Bool {
        guard exclusion(host, profile) == nil else { return false }
        guard let sample = profile.sample, profile.failed != true else { return true }
        return !(0..<60).contains(now.timeIntervalSince(sample.date))
    }

    func rank(_ hosts: [SSHHost], profiles: [UUID:ResourceProfile], busy: Set<FleetEndpoint> = [],
              skipped: [UUID:String] = [:]) -> [Result] {
        hosts.map { host in
            let profile = profiles[host.id] ?? ResourceProfile()
            let blocked = skipped[host.id] ?? exclusion(host, profile)
            let assessment = profile.assessment(use, size: size, now: now)
            let active = busy.contains(FleetEndpoint(host))
            let reason = blocked ?? (active ? "已有任务 · " : "") + assessment.reason
            return Result(host: host, reason: reason, score: blocked == nil ? assessment.score : nil,
                          memory: profile.sample?.memoryGiB ?? 0)
        }.sorted { left, right in
            if (left.score != nil) != (right.score != nil) { return left.score != nil }
            let a = busy.contains(FleetEndpoint(left.host))
            let b = busy.contains(FleetEndpoint(right.host))
            if a != b { return !a }
            if left.score != right.score { return (left.score ?? -1) > (right.score ?? -1) }
            if left.memory != right.memory { return left.memory > right.memory }
            return left.id.uuidString < right.id.uuidString
        }
    }
}

extension AppDatabase {
    var occupiedEndpoints: Set<FleetEndpoint> {
        let taskIDs = tasks.compactMap { task -> UUID? in
            task.status == .running || task.status == .waitingApproval ? task.workspaceID : nil
        }
        let jobIDs = jobs.compactMap { job -> UUID? in
            guard job.state == .running, Date().timeIntervalSince(job.checkedAt ?? job.startedAt) < 600 else { return nil }
            return job.workspaceID
        }
        let spaces = Set(taskIDs + jobIDs)
        let ids = Set(workspaces.filter { spaces.contains($0.id) }.map(\.hostID))
        return Set(hosts.filter { ids.contains($0.id) }.map(FleetEndpoint.init))
    }
}
