import SwiftUI
import Charts

/// 服务器实时状态区。
///
/// 这是**整个 App 里唯一主动发起连接去采数据的地方**:服务器列表页是纯本地渲染,
/// 只有用户点进某台机器才会连上去,并随页面消失停止轮询(见动线设计)。
///
/// 刻意做成可嵌入的区块而不是一个独立页面:它没有自己的 ScrollView、导航标题和工具栏,
/// 由 `ServerDetailView` 提供外层容器。原本它是个完整页面,但全工程没有任何地方能打开它。
struct ServerMetricsSection: View {
    @EnvironmentObject private var appState: AppState

    let host: SSHHost

    @State private var snapshot: ServerSnapshot?
    @State private var previousCounters: ServerCounters?
    @State private var history: [MonitorPoint] = []
    @State private var errorMessage: String?
    @State private var refreshing = false

    private let refreshInterval: TimeInterval = 2

    var body: some View {
        VStack(spacing: 16) {
            statusHeader

            if let snapshot {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                    MetricCard(title: "CPU", value: snapshot.cpuPercent.formatted(.number.precision(.fractionLength(1))) + "%", detail: "系统负载", icon: "cpu", tint: .blue)
                    MetricCard(title: "内存", value: percent(snapshot.memoryUsed, snapshot.memoryTotal), detail: "\(bytes(snapshot.memoryUsed)) / \(bytes(snapshot.memoryTotal))", icon: "memorychip", tint: .purple)
                    MetricCard(title: "磁盘", value: percent(snapshot.diskUsed, snapshot.diskTotal), detail: "\(bytes(snapshot.diskUsed)) / \(bytes(snapshot.diskTotal))", icon: "internaldrive", tint: .orange)
                    MetricCard(title: "运行时间", value: uptime(snapshot.uptimeSeconds), detail: snapshot.osName, icon: "clock.arrow.circlepath", tint: .green)
                }

                loadCard(snapshot)
                trafficCard(snapshot)
                cpuChart
                trafficChart
            } else if errorMessage == nil {
                ProgressView("正在连接服务器…")
                    .frame(maxWidth: .infinity, minHeight: 120)
            }

            if let errorMessage {
                // 刻意用一行紧凑提示,而不是 ContentUnavailableView。
                // 这是嵌在详情页里的一个区块,不是整屏空状态:
                // 连不上的时候用户多半正想去下面开终端排查,
                // 撑开一屏高度只会把工作台和终端按钮推到看不见的地方。
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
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
        .task { await monitorLoop() }
    }

    private var statusHeader: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(errorMessage == nil && snapshot != nil ? Color.green : Color.gray)
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(errorMessage == nil && snapshot != nil ? "实时监控中" : "等待数据")
                    .font(.headline)
                Text("每 \(Int(refreshInterval)) 秒刷新 · 离开本页即停止")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if refreshing && snapshot != nil {
                ProgressView().controlSize(.small)
            }
            if let date = snapshot?.capturedAt {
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
            Chart(history) { point in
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
            Chart(history) { point in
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

    private func monitorLoop() async {
        while !Task.isCancelled {
            await refresh()
            do { try await Task.sleep(for: .seconds(refreshInterval)) } catch { return }
        }
    }

    private func refresh() async {
        refreshing = true
        defer { refreshing = false }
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

    private func percent(_ used: UInt64, _ total: UInt64) -> String {
        guard total > 0 else { return "—" }
        return (100 * Double(used) / Double(total)).formatted(.number.precision(.fractionLength(0))) + "%"
    }

    private func bytes(_ value: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: value), countStyle: .memory) }
    private func bytesPerSecond(_ value: Double) -> String { shortBytes(value) + "/s" }
    private func shortBytes(_ value: Double) -> String { ByteCountFormatter.string(fromByteCount: Int64(max(0, value)), countStyle: .file) }
    private func uptime(_ seconds: UInt64) -> String {
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3_600
        return days > 0 ? "\(days)天 \(hours)小时" : "\(hours)小时"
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

private struct ServerSnapshot {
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

private struct MonitorPoint: Identifiable {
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
