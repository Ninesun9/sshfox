import Foundation

enum ResourceUse: String, CaseIterable {
    case download = "下载", compute = "计算", archive = "归档"
}

struct CapacitySample: Codable, Equatable, Sendable {
    let date: Date
    let cores: Int
    let load: Double
    let freeGiB: Double
    let memoryGiB: Double

    // 一次读取指定文件系统的可用块。负载是排队压力的近似值，不等于 CPU 使用率。
    static func command(path: String) -> String {
        #"""
        (
        export LC_ALL=C
        case "$(uname -s)" in
          Linux)
            cores=$(getconf _NPROCESSORS_ONLN)
            load=$(awk '{print $1}' /proc/loadavg)
            mem=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo) ;;
          Darwin)
            cores=$(sysctl -n hw.logicalcpu)
            load=$(sysctl -n vm.loadavg | awk '{print $2}')
            mem=$(vm_stat | awk -v page="$(sysctl -n hw.pagesize)" '/Pages (free|inactive|speculative):/ {n+=$NF} END {printf "%.0f",n*page/1024}') ;;
          *) exit 1 ;;
        esac
        disk=$(df -Pk \#(shellQuoted(path)) | awk 'NR==2 {print $4}')
        printf 'SSHFoxCapacity|%s|%s|%s|%s\n' "$cores" "$load" "$disk" "$mem"
        )
        """#
    }

    static func parse(_ text: String, now: Date = Date()) -> Self? {
        guard let line = text.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("SSHFoxCapacity|") }) else { return nil }
        let f = line.split(separator: "|", omittingEmptySubsequences: false)
        guard f.count == 5, let cores = Int(f[1]), cores > 0,
              let load = Double(f[2]), load.isFinite, load >= 0,
              let disk = UInt64(f[3]), let mem = UInt64(f[4]) else { return nil }
        return Self(date: now, cores: cores, load: load, freeGiB: Double(disk)/1048576, memoryGiB: Double(mem)/1048576)
    }

    var summary: String {
        String(format: "%d 核 · 1 分钟负载 %.2f · 可用内存约 %.1f GiB · 可用磁盘 %.1f GiB", cores, load, memoryGiB, freeGiB)
    }
}

struct ResourceProfile: Codable, Equatable, Sendable {
    var path: String?
    var mbps: Int?
    var trafficGiB: Int?
    var excluded: Bool?
    var inboxWorkspaceID: UUID?
    var expiry: Date?
    var leadDays: Int?
    var sample: CapacitySample?
    var failed: Bool?
    #if os(macOS)
    var fleetMember: Bool?
    #endif

    var directory: String { path ?? "/" }

    func daysLeft(now: Date, calendar: Calendar = .current) -> Int? {
        guard let expiry else { return nil }
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: expiry)).day
    }

    func renewal(now: Date) -> String? {
        guard let days = daysLeft(now: now) else { return nil }
        if days < 0 { return "已过期 \(-days) 天" }
        return days == 0 ? "今天到期" : "距到期 \(days) 天"
    }

    func reminder(now: Date, calendar: Calendar = .current) -> Date? {
        guard let leadDays, (0...90).contains(leadDays), let expiry,
              let days = daysLeft(now: now, calendar: calendar), days >= 0,
              let day = calendar.date(byAdding: .day, value: -leadDays, to: expiry),
              let scheduled = calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day) else { return nil }
        return max(scheduled, now.addingTimeInterval(5))
    }

    func unavailable(now: Date) -> String? {
        if excluded == true { return "已排除推荐" }
        if let days = daysLeft(now: now), days <= 0 { return "已到续费日，请核对租期" }
        if failed == true { return "上次刷新失败" }
        guard let sample else { return "尚未采集" }
        guard (0..<600).contains(now.timeIntervalSince(sample.date)) else { return "快照已过期" }
        return nil
    }

    func assessment(_ use: ResourceUse, size: Int, now: Date) -> (score: Double?, reason: String) {
        if let reason = unavailable(now: now) { return (nil, reason) }
        guard let s = sample, s.freeGiB >= Double(size), s.freeGiB > 0 else { return (nil, "可用空间不足") }
        switch use {
        case .download:
            if let trafficGiB, trafficGiB < size || trafficGiB == 0 { return (nil, "剩余流量不足") }
            guard let mbps, mbps > 0 else { return (nil, "请填写下行带宽") }
            return (Double(mbps), "下行 \(mbps) Mbps · " + (trafficGiB.map { "余 \($0) GiB 流量" } ?? "流量额度未知"))
        case .compute:
            let spare = Double(s.cores) - s.load
            guard spare > 0, s.memoryGiB > 0 else { return (nil, "负载或内存压力较高") }
            return (spare, String(format: "逻辑核数减负载 %.1f", spare))
        case .archive:
            return (s.freeGiB, String(format: "归档后预计剩余 %.1f GiB", s.freeGiB - Double(size)))
        }
    }

    func description(now: Date) -> String {
        var info = [renewal(now: now), unavailable(now: now), mbps.map { "标称下行 \($0) Mbps" }, trafficGiB.map { "手填剩余流量 \($0) GiB" }].compactMap { $0 }
        if let sample {
            info.append("采集于" + sample.date.formatted(date: .abbreviated, time: .standard) + " · " + sample.summary)
        }
        return info.joined(separator: "，")
    }
}

extension SSHHost {
    func sameResourceTarget(_ other: SSHHost) -> Bool {
        id == other.id && hostname == other.hostname && port == other.port &&
        username == other.username && jumpHostID == other.jumpHostID
    }
}
