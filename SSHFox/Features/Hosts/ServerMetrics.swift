import SwiftUI
import Charts

/// 服务器实时状态的采集与状态持有。
///
/// 这是**整个 App 里唯一主动发起连接去采数据的地方**:服务器列表页是纯本地渲染,
/// 只有用户点进某台机器才会连上去,并随页面消失停止轮询(见 AGENTS.md 硬约束 4c)。
///
/// 为什么是一个 ObservableObject 而不是把 @State 塞在视图里:
/// 监控被拆成了**两段**渲染——概览(系统负载及以上)在上,流量与趋势图在下,
/// 中间夹着「打开终端」和工作台。两段共用同一份轮询数据;
/// 状态若留在视图里,就会变成两个各自采集的实例,等于每 2 秒发两条 SSH 命令。
@MainActor
final class ServerMetricsModel: ObservableObject {
    @Published private(set) var snapshot: ServerSnapshot?
    @Published private(set) var history: [MonitorPoint] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var refreshing = false

    let host: SSHHost
    let refreshInterval: TimeInterval = 2

    /// 供详情页判断要不要整节渲染。空 Section 在 List 里会留下一条空白行。
    var hasSnapshot: Bool { snapshot != nil }

    private var previousCounters: ServerCounters?

    init(host: SSHHost) {
        self.host = host
    }

    /// 由 `ServerDetailView` 的 `.task` 驱动,页面消失即取消。
    func run(appState: AppState) async {
        while !Task.isCancelled {
            await refresh(appState: appState)
            do { try await Task.sleep(for: .seconds(refreshInterval)) } catch { return }
        }
    }

    private func refresh(appState: AppState) async {
        refreshing = true
        defer { refreshing = false }
        // `host` 是构造时的快照(本对象是 @StateObject,不会随页面重建)。
        // 首次连接采到指纹后数据库里的记录就变了,继续拿快照去取 service,
        // 会和详情页其他用最新记录的调用方来回互相顶掉连接,并且一直不校验指纹。
        let host = appState.database.host(id: self.host.id) ?? self.host
        guard let secret = appState.hostSecret(for: host) else {
            errorMessage = "找不到该主机的凭据，请到主机设置中重新保存。"
            return
        }
        let ssh = await appState.sshSessions.service(for: host, secret: secret)
        do {
            let result = try await ssh.run(Self.metricsCommand, cwd: nil, timeout: 15)
            guard result.succeeded else { throw MonitorError.collection(result.output) }
            var next = try ServerSnapshot.parse(result.output)
            if let previousCounters {
                let elapsed = max(next.capturedAt.timeIntervalSince(previousCounters.date), 0.1)
                if next.cpuTotal >= previousCounters.cpuTotal {
                    let totalDelta = next.cpuTotal - previousCounters.cpuTotal
                    let idleDelta = next.cpuIdle - previousCounters.cpuIdle
                    if totalDelta > 0 { next.cpuPercent = max(0, min(100, 100 * (1 - Double(idleDelta) / Double(totalDelta)))) }
                }
                next.receiveRate = counterRate(next.networkReceived, previousCounters.networkReceived, elapsed)
                next.transmitRate = counterRate(next.networkTransmitted, previousCounters.networkTransmitted, elapsed)
            }
            previousCounters = ServerCounters(snapshot: next)
            snapshot = next
            history.append(MonitorPoint(date: next.capturedAt, cpu: next.cpuPercent, receiveRate: next.receiveRate, transmitRate: next.transmitRate))
            if history.count > 60 { history.removeFirst(history.count - 60) }
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func counterRate(_ current: UInt64, _ previous: UInt64, _ elapsed: TimeInterval) -> Double {
        current >= previous ? Double(current - previous) / elapsed : 0
    }

    private static let metricsCommand = #"""
    os=$(uname -s)
    echo "os=$os"
    if [ "$os" = "Linux" ]; then
      read _ u n s i w q z t _ < /proc/stat
      echo "cpu_total=$((u+n+s+i+w+q+z+t))"
      echo "cpu_idle=$((i+w))"
      awk '/MemTotal:/ {t=$2*1024} /MemAvailable:/ {a=$2*1024} END {printf "mem_total=%.0f\nmem_used=%.0f\n",t,t-a}' /proc/meminfo
      set -- $(cat /proc/loadavg); echo "load1=$1"; echo "load5=$2"; echo "load15=$3"
      df -Pk / | awk 'NR==2 {printf "disk_total=%.0f\ndisk_used=%.0f\n",$2*1024,$3*1024}'
      awk 'NR>2 {gsub(":"," "); if ($1!="lo") {rx+=$2; tx+=$10}} END {printf "net_rx=%.0f\nnet_tx=%.0f\n",rx,tx}' /proc/net/dev
      awk '{printf "uptime=%.0f\n",$1}' /proc/uptime
    elif [ "$os" = "Darwin" ]; then
      idle=$(top -l 1 -n 0 | awk '/CPU usage/ {gsub("%", "", $7); print $7}')
      echo "cpu_percent=$(awk -v idle="$idle" 'BEGIN {print 100-idle}')"
      load=$(sysctl -n vm.loadavg | tr -d '{}'); set -- $load; echo "load1=$1"; echo "load5=$2"; echo "load15=$3"
      total=$(sysctl -n hw.memsize); page=$(sysctl -n hw.pagesize)
      free=$(vm_stat | awk '/Pages free/ {gsub("\\.","",$3); f=$3} /Pages inactive/ {gsub("\\.","",$3); i=$3} /Pages speculative/ {gsub("\\.","",$3); s=$3} END {print f+i+s}')
      echo "mem_total=$total"; echo "mem_used=$((total-free*page))"
      df -Pk / | awk 'NR==2 {printf "disk_total=%.0f\ndisk_used=%.0f\n",$2*1024,$3*1024}'
      netstat -ibn | awk 'NR>1 && $1!="lo0" {if ($7~/^[0-9]+$/ && $7>rx[$1]) rx[$1]=$7; if ($10~/^[0-9]+$/ && $10>tx[$1]) tx[$1]=$10} END {for(i in rx) r+=rx[i]; for(i in tx) t+=tx[i]; printf "net_rx=%.0f\nnet_tx=%.0f\n",r,t}'
      boot=$(sysctl -n kern.boottime | awk -F'[=,]' '{gsub(/ /,"",$2); print $2}'); now=$(date +%s); echo "uptime=$((now-boot))"
    else
      exit 2
    fi
    """#
}

// MARK: - 概览段(系统负载及以上)

/// 状态条、四张指标卡、系统负载。
///
/// 排在「打开终端」与工作台**之前**:这几项是进页面一眼要看的。
/// 而流量数值与两张趋势图加起来接近一屏高、又不是每次都读,
/// 挡在终端按钮前面只会逼用户每次都先滚一段——所以它们被放到了工作台之后。
struct ServerMetricsOverviewSection: View {
    @ObservedObject var model: ServerMetricsModel

    var body: some View {
        VStack(spacing: 16) {
            statusHeader

            if let snapshot = model.snapshot {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                    MetricCard(title: "CPU", value: snapshot.cpuPercent.formatted(.number.precision(.fractionLength(1))) + "%", detail: "系统负载", icon: "cpu", tint: .blue)
                    MetricCard(title: "内存", value: percent(snapshot.memoryUsed, snapshot.memoryTotal), detail: "\(bytes(snapshot.memoryUsed)) / \(bytes(snapshot.memoryTotal))", icon: "memorychip", tint: .purple)
                    MetricCard(title: "磁盘", value: percent(snapshot.diskUsed, snapshot.diskTotal), detail: "\(bytes(snapshot.diskUsed)) / \(bytes(snapshot.diskTotal))", icon: "internaldrive", tint: .orange)
                    MetricCard(title: "运行时间", value: uptime(snapshot.uptimeSeconds), detail: snapshot.osName, icon: "clock.arrow.circlepath", tint: .green)
                }
                loadCard(snapshot)
            } else if model.errorMessage == nil {
                ProgressView("正在连接服务器…")
                    .frame(maxWidth: .infinity, minHeight: 120)
            }

            if let errorMessage = model.errorMessage {
                // 刻意用一行紧凑提示,而不是 ContentUnavailableView。
                // 这是嵌在详情页里的一个区块,不是整屏空状态:
                // 连不上的时候用户多半正想去下面开终端排查,
                // 撑开一屏高度只会把工作台和终端按钮推到看不见的地方。
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.caution)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("监控暂时不可用")
                            .font(.subheadline.weight(.medium))
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    private var statusHeader: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(model.errorMessage == nil && model.snapshot != nil ? Color.green : Color.gray)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(model.errorMessage == nil && model.snapshot != nil ? "实时监控中" : "等待数据")
                    .font(.headline)
                Text("每 \(Int(model.refreshInterval)) 秒刷新 · 离开本页即停止")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.refreshing && model.snapshot != nil {
                ProgressView().controlSize(.small)
            }
            if let date = model.snapshot?.capturedAt {
                Text(date, style: .time)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func loadCard(_ value: ServerSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("系统负载", systemImage: "gauge.with.dots.needle.50percent")
                .font(.headline)
            HStack {
                loadValue("1 分钟", value.load1)
                Spacer()
                loadValue("5 分钟", value.load5)
                Spacer()
                loadValue("15 分钟", value.load15)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func loadValue(_ label: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value.formatted(.number.precision(.fractionLength(2))))
                .font(.title3.bold().monospacedDigit())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func percent(_ used: UInt64, _ total: UInt64) -> String {
        guard total > 0 else { return "—" }
        return (100 * Double(used) / Double(total)).formatted(.number.precision(.fractionLength(0))) + "%"
    }

    private func bytes(_ value: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .memory)
    }

    private func uptime(_ seconds: UInt64) -> String {
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        return days > 0 ? "\(days)天 \(hours)小时" : "\(hours)小时"
    }
}

// MARK: - 流量与趋势段(工作台之后)

/// 网速数值与两张趋势图。
struct ServerMetricsTrafficSection: View {
    @ObservedObject var model: ServerMetricsModel

    var body: some View {
        if let snapshot = model.snapshot {
            VStack(spacing: 16) {
                trafficCard(snapshot)
                cpuChart
                trafficChart
            }
        }
    }

    private func trafficCard(_ value: ServerSnapshot) -> some View {
        HStack(spacing: 12) {
            trafficValue("下载", value.receiveRate, "arrow.down.circle.fill", .blue)
            Divider()
            trafficValue("上传", value.transmitRate, "arrow.up.circle.fill", .green)
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func trafficValue(_ title: String, _ rate: Double, _ icon: String, _ color: Color) -> some View {
        HStack {
            Image(systemName: icon).font(.title2).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(bytesPerSecond(rate)).font(.headline.monospacedDigit())
            }
            Spacer()
        }
    }

    private var cpuChart: some View {
        chartContainer(title: "CPU 趋势", icon: "waveform.path.ecg") {
            Chart(model.history) { point in
                AreaMark(x: .value("时间", point.date), y: .value("CPU", point.cpu))
                    .foregroundStyle(.blue.opacity(0.12))
                LineMark(x: .value("时间", point.date), y: .value("CPU", point.cpu))
                    .foregroundStyle(.blue)
                    .interpolationMethod(.catmullRom)
            }
            .chartYScale(domain: 0...100)
            .chartYAxis { AxisMarks(position: .leading, values: [0, 50, 100]) { value in AxisGridLine(); AxisValueLabel { if let number = value.as(Int.self) { Text("\(number)%") } } } }
            .chartXAxis(.hidden)
            .frame(height: 150)
        }
    }

    private var trafficChart: some View {
        chartContainer(title: "网络流量", icon: "network") {
            Chart(model.history) { point in
                LineMark(x: .value("时间", point.date), y: .value("下载", point.receiveRate))
                    .foregroundStyle(by: .value("方向", "下载"))
                LineMark(x: .value("时间", point.date), y: .value("上传", point.transmitRate))
                    .foregroundStyle(by: .value("方向", "上传"))
            }
            .chartForegroundStyleScale(["下载": Color.blue, "上传": Color.green])
            .chartXAxis(.hidden)
            .chartYAxis { AxisMarks(position: .leading) { value in AxisGridLine(); AxisValueLabel { if let number = value.as(Double.self) { Text(shortBytes(number) + "/s") } } } }
            .frame(height: 160)
        }
    }

    private func chartContainer<Content: View>(title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: icon).font(.headline)
            content()
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private func bytesPerSecond(_ value: Double) -> String { shortBytes(value) + "/s" }
    private func shortBytes(_ value: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(max(0, value)), countStyle: .file)
    }
}

private struct MetricCard: View {
    let title: String
    let value: String
    let detail: String
    let icon: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: icon).font(.caption.weight(.semibold)).foregroundStyle(tint)
            Text(value).font(.title2.bold().monospacedDigit())
            Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}

struct ServerSnapshot {
    var capturedAt = Date()
    var osName = "Unknown"
    var cpuTotal: UInt64 = 0
    var cpuIdle: UInt64 = 0
    var cpuPercent: Double = 0
    var memoryTotal: UInt64 = 0
    var memoryUsed: UInt64 = 0
    var diskTotal: UInt64 = 0
    var diskUsed: UInt64 = 0
    var load1: Double = 0
    var load5: Double = 0
    var load15: Double = 0
    var networkReceived: UInt64 = 0
    var networkTransmitted: UInt64 = 0
    var receiveRate: Double = 0
    var transmitRate: Double = 0
    var uptimeSeconds: UInt64 = 0

    static func parse(_ output: String) throws -> ServerSnapshot {
        let values = Dictionary(uniqueKeysWithValues: output.split(separator: "\n").compactMap { line -> (String, String)? in
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            return parts.count == 2 ? (parts[0], parts[1]) : nil
        })
        guard let os = values["os"], values["mem_total"] != nil else { throw MonitorError.invalidResponse }
        var value = ServerSnapshot()
        value.osName = os
        value.cpuTotal = UInt64(values["cpu_total"] ?? "0") ?? 0
        value.cpuIdle = UInt64(values["cpu_idle"] ?? "0") ?? 0
        value.cpuPercent = Double(values["cpu_percent"] ?? "0") ?? 0
        value.memoryTotal = UInt64(values["mem_total"] ?? "0") ?? 0
        value.memoryUsed = UInt64(values["mem_used"] ?? "0") ?? 0
        value.diskTotal = UInt64(values["disk_total"] ?? "0") ?? 0
        value.diskUsed = UInt64(values["disk_used"] ?? "0") ?? 0
        value.load1 = Double(values["load1"] ?? "0") ?? 0
        value.load5 = Double(values["load5"] ?? "0") ?? 0
        value.load15 = Double(values["load15"] ?? "0") ?? 0
        value.networkReceived = UInt64(values["net_rx"] ?? "0") ?? 0
        value.networkTransmitted = UInt64(values["net_tx"] ?? "0") ?? 0
        value.uptimeSeconds = UInt64(values["uptime"] ?? "0") ?? 0
        return value
    }
}

private struct ServerCounters {
    let date: Date
    let cpuTotal: UInt64
    let cpuIdle: UInt64
    let networkReceived: UInt64
    let networkTransmitted: UInt64

    init(snapshot: ServerSnapshot) {
        date = snapshot.capturedAt
        cpuTotal = snapshot.cpuTotal
        cpuIdle = snapshot.cpuIdle
        networkReceived = snapshot.networkReceived
        networkTransmitted = snapshot.networkTransmitted
    }
}

struct MonitorPoint: Identifiable {
    let id = UUID()
    let date: Date
    let cpu: Double
    let receiveRate: Double
    let transmitRate: Double
}

private enum MonitorError: LocalizedError {
    case collection(String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .collection(let detail): return "服务器指标采集失败：\(detail)"
        case .invalidResponse: return "服务器返回了无法识别的监控数据。"
        }
    }
}
