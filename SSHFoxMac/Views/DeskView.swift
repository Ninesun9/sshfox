import SwiftUI

enum DeskPage: String, CaseIterable, Identifiable {
    case chat = "新对话"
    case list = "VPS 总览", monitor = "资源监控", flow = "AI 编排"
    var id: UUID {
        switch self {
        case .chat: UUID(uuidString: "EF6A4060-0034-4F67-A184-629328850104")!
        case .list: UUID(uuidString: "EF6A4060-0034-4F67-A184-629328850101")!
        case .monitor: UUID(uuidString: "EF6A4060-0034-4F67-A184-629328850102")!
        case .flow: UUID(uuidString: "EF6A4060-0034-4F67-A184-629328850103")!
        }
    }
    var symbol: String {
        switch self {
        case .chat: "square.and.pencil"
        case .list: "server.rack"
        case .monitor: "chart.xyaxis.line"
        case .flow: "point.3.connected.trianglepath.dotted"
        }
    }
    static func find(_ id: UUID) -> Self? { allCases.first { $0.id == id } }
}

struct FoxBrand: View {
    var body: some View {
        Canvas { context, size in
            let lines: [[(Double,Double)]] = [
                [(1,1),(10,7),(20,7),(29,1),(28,18),(15,29),(2,18),(1,1)],
                [(2,18),(7,11),(10,7),(15,17),(20,7),(23,11),(28,18)],
                [(1,1),(7,11),(15,17),(23,11),(29,1)],
                [(2,18),(10,18),(15,25),(20,18),(28,18)],
                [(10,18),(15,17),(20,18)],[(15,25),(15,29)]
            ]
            for line in lines {
                var path = Path()
                path.addLines(line.map { CGPoint(x: $0.0 * size.width / 30, y: $0.1 * size.height / 30) })
                context.stroke(path, with: .color(Color(red: 1, green: 0.49, blue: 0.06)),
                               style: StrokeStyle(lineWidth: size.width / 19, lineCap: .round, lineJoin: .round))
            }
        }.accessibilityHidden(true)
    }
}

struct DeskNode: Identifiable {
    let host: SSHHost
    let profile: ResourceProfile
    var id: UUID { host.id }
    var sample: CapacitySample? { profile.sample }
    var pressure: Double? { sample.map { $0.load / Double(max(1,$0.cores)) } }
    func matches(_ query: String) -> Bool {
        query.isEmpty || [host.name, host.hostname, host.username].contains { $0.localizedCaseInsensitiveContains(query) }
    }
    func fresh(_ now: Date) -> Bool {
        guard let sample, profile.failed != true else { return false }
        return (0..<600).contains(now.timeIntervalSince(sample.date))
    }
    func status(_ now: Date) -> String {
        if profile.failed == true { return "采集失败" }
        guard let sample else { return "未采集" }
        return (fresh(now) ? "" : "旧 · ") + sample.date.formatted(date: .numeric, time: .shortened)
    }
}

struct DeskView: View {
    let page: DeskPage
    @ObservedObject var workspace: TerminalWorkspace
    @EnvironmentObject private var db: AppDatabase
    @EnvironmentObject private var app: AppState
    @State private var query = ""
    @State private var selected: UUID?
    @State private var files: SSHHost?
    @State private var resources = false
    @State private var sorting = "名称"
    @State private var filtering = "全部"
    @State private var batch = false
    @State private var usage = ResourceUse.compute
    @State private var history: [UUID:[Double]] = [:]
    @State private var now = Date()

    private var nodes: [DeskNode] {
        db.fleetHosts.map { DeskNode(host: $0, profile: db.resources[$0.id] ?? ResourceProfile()) }
    }
    private func rows(_ all: [DeskNode]) -> [DeskNode] {
        all.filter { item in
            guard item.matches(query) else { return false }
            switch filtering {
            case "即将到期": return (item.profile.daysLeft(now: now) ?? 999) <= 7
            case "采集失败": return item.profile.failed == true
            case "未采集": return item.sample == nil
            default: return true
            }
        }.sorted { a,b in
            switch sorting {
            case "负载": return (a.pressure ?? -1) > (b.pressure ?? -1)
            case "磁盘": return (a.sample?.freeGiB ?? -1) > (b.sample?.freeGiB ?? -1)
            case "到期日": return (a.profile.expiry ?? .distantFuture) < (b.profile.expiry ?? .distantFuture)
            default: return a.host.name.localizedStandardCompare(b.host.name) == .orderedAscending
            }
        }
    }
    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let all = nodes
            let visible = rows(all)
            if page == .chat {
                ChatHome(workspace: workspace)
            } else if page == .flow {
                HStack(spacing: 0) {
                    ScrollView([.horizontal, .vertical]) {
                        FleetView().frame(width: max(740, width - (width >= 1010 ? 260 : 0)), height: max(550,geo.size.height))
                    }
                    if width >= 1010 {
                        candidates(all).frame(width: 260).background(Palette.chrome)
                    }
                }
            } else {
                ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 15) {
                    HStack {
                        Text(page.rawValue).font(.title.bold())
                        Text("\(visible.count) / \(all.count)").monospacedDigit().foregroundStyle(.secondary)
                        Spacer()
                        Button("资源与续费") { resources = true }
                        if page == .monitor {
                            Button(batch ? "正在采集…" : "采集筛选结果") { collect(visible) }
                                .buttonStyle(.borderedProminent).disabled(batch || visible.isEmpty || !db.sampling.isEmpty)
                        }
                    }
                    HStack {
                        TextField("搜索名称、地址或用户", text: $query).textFieldStyle(.roundedBorder)
                        Picker("筛选", selection: $filtering) {
                            ForEach(["全部","即将到期","采集失败","未采集"], id: \.self) { Text($0) }
                        }.labelsHidden().frame(width: 106)
                        Picker("排序", selection: $sorting) {
                            ForEach(["名称","负载","磁盘","到期日"], id: \.self) { Text($0) }
                        }.frame(width: 130)
                    }
                    if visible.isEmpty {
                        ContentUnavailableView(all.isEmpty ? "右键侧栏连接，设为 VPS 资源池入口" : "没有匹配的服务器", systemImage: "server.rack")
                    } else if page == .monitor {
                        monitor(visible)
                    } else {
                        inventory(visible, width: width)
                    }
                }.padding(18).frame(width: max(width, 490),height:geo.size.height)
                }
            }
        }
        .background(Palette.canvas)
        .sheet(isPresented: $resources) { ResourceCenter().frame(width: 540, height: 580) }
        .sheet(item: $files) { host in
            NavigationStack { FileBrowserView(host: host, appState: app, start: .home) }.frame(width: 740, height: 560)
        }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { now = $0 }
        .onChange(of: db.resources) { old, new in
            now = Date()
            guard page == .monitor else { return }
            for (id, profile) in new where profile.sample != old[id]?.sample {
                guard let sample = profile.sample else { history[id] = nil; continue }
                let previous = history[id] ?? old[id]?.sample.map { [$0.load / Double(max(1,$0.cores))] } ?? []
                history[id] = Array((previous + [sample.load / Double(max(1,sample.cores))]).suffix(32))
            }
        }
    }

    private func collect(_ rows: [DeskNode]) {
        batch = true
        Task {
            defer { batch = false }
            await withTaskGroup(of: Void.self) { group in
                for (i,row) in rows.enumerated() {
                    if i >= 3 { await group.next() }
                    group.addTask { await db.sampleCapacity(row.id, app: app) }
                }
            }
        }
    }

    private func dot(_ row: DeskNode) -> some View {
        Circle().fill(row.profile.failed == true ? Color.orange : row.fresh(now) ? Color.mint : Color.gray)
            .frame(width: 7, height: 7).help(row.status(now))
    }
    private func inventory(_ rows: [DeskNode], width: CGFloat) -> some View {
        let chosen = rows.first { $0.id == selected } ?? rows[0]
        let wide = width >= 920
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                Text("按地址、端口和跳板去重 · 右键侧栏连接可调整资源池 · 绿色为近期快照").font(.caption).foregroundStyle(.secondary)
                ScrollView(.horizontal) {
                    VStack(spacing: 0) {
                        HStack {
                            Text("节点").frame(maxWidth: .infinity, alignment: .leading)
                            Text("负载 / 核数").frame(width: 90)
                            Text("可用内存").frame(width: 82)
                            Text("可用磁盘").frame(width: 88)
                            Text("到期日").frame(width: 98)
                        }.font(.caption).foregroundStyle(.secondary).padding(10).background(Palette.raised)
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(rows) { row in
                                    Button { selected = row.id } label: {
                                        HStack {
                                            dot(row)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(row.host.name).fontWeight(.medium)
                                                Text(row.host.hostname).font(.caption).foregroundStyle(.secondary)
                                            }.frame(maxWidth: .infinity, alignment: .leading)
                                            Text(row.sample.map { String(format: "%.2f / %d", $0.load,$0.cores) } ?? "—").frame(width: 90)
                                            Text(gib(row.sample?.memoryGiB)).frame(width: 82)
                                            Text(gib(row.sample?.freeGiB)).frame(width: 88)
                                            Text(row.profile.expiry?.formatted(date: .numeric,time: .omitted) ?? "—")
                                                .foregroundStyle((row.profile.daysLeft(now: now) ?? 999) <= 7 ? Color.orange : .secondary)
                                                .frame(width: 98)
                                        }.monospacedDigit().lineLimit(1).padding(10)
                                            .background(row.id == chosen.id ? Color.blue.opacity(0.23) : .clear).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                    Hairline()
                                }
                            }
                        }
                    }.frame(width: max(580,width - (wide ? 308 : 36)))
                }
                if !wide { actions(chosen) }
            }
            if wide {
                ScrollView {
                    VStack(alignment: .leading, spacing: 15) {
                        Text(chosen.host.name).font(.title2.bold())
                        Text(chosen.host.username + "@" + chosen.host.hostname + " · \(chosen.host.port)").textSelection(.enabled)
                        actions(chosen)
                        Divider()
                        Text("资源快照").font(.headline)
                        Text(chosen.status(now)).foregroundStyle(.secondary)
                        Text(chosen.sample?.summary ?? "前往资源监控手动采集").fixedSize(horizontal: false,vertical: true)
                        Text(chosen.profile.renewal(now: now) ?? "未设置到期日").foregroundStyle(.orange)
                        Divider()
                        Text("最近作业").font(.headline)
                        let jobs = db.jobs(hostID: chosen.id).sorted { $0.startedAt > $1.startedAt }
                        if jobs.isEmpty { Text("暂无作业").foregroundStyle(.secondary) }
                        ForEach(jobs.prefix(5)) { job in
                            Text((RemoteCodex.validID(job.id) ? "Codex" : "后台作业") + " · " + job.state.displayName)
                            Text(job.startedAt.formatted()).font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity,alignment: .leading).padding(15)
                }.frame(width: 260).background(Palette.chrome,in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private func actions(_ row: DeskNode) -> some View {
        HStack {
            Button { workspace.focusOrOpenSSH(hostID: row.id) } label: { Label("连接终端", systemImage: "terminal") }
                .buttonStyle(.borderedProminent)
            Button("文件") { files = row.host }
            Spacer()
        }
    }
    private func gib(_ value: Double?) -> String { value.map { String(format: "%.1f GiB", $0) } ?? "—" }

    private func monitor(_ rows: [DeskNode]) -> some View {
        let fresh = rows.filter { $0.fresh(now) }.compactMap(\.sample)
        let alerts = rows.filter { $0.profile.failed == true || ($0.profile.daysLeft(now: now) ?? 999) <= 7 }
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    stat("近期采集", "\(fresh.count) / \(rows.count)", .mint)
                    stat("逻辑核", fresh.isEmpty ? "—" : String(fresh.reduce(0) { $0 + $1.cores }), .cyan)
                    stat("可用内存", fresh.isEmpty ? "—" : gib(fresh.reduce(0) { $0 + $1.memoryGiB }), .blue)
                    stat("可用磁盘", fresh.isEmpty ? "—" : gib(fresh.reduce(0) { $0 + $1.freeGiB }), .orange)
                }
                Text("汇总近十分钟的成功快照 · 同一 SSH 入口只计一次 · 曲线为本页历次手动采集的负载与核数之比")
                    .font(.caption).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 166), spacing: 10)], spacing: 10) {
                    ForEach(rows) { row in
                        VStack(alignment: .leading, spacing: 7) {
                            HStack { dot(row); Text(row.host.name).bold().lineLimit(1); Spacer()
                                if db.sampling.contains(row.id) { ProgressView().controlSize(.mini) }
                                else {
                                    Button { Task { await db.sampleCapacity(row.id,app:app) } } label: { Image(systemName:"arrow.clockwise") }
                                        .buttonStyle(.plain).disabled(batch).help("采集此节点的资源")
                                }
                            }
                            let ratio = row.pressure ?? 0
                            let color = ratio >= 1 ? Color.orange : .mint
                            HStack {
                                Text(row.sample.map { String(format: "负载 %.2f / %d 核",$0.load,$0.cores) } ?? "负载 —")
                                Spacer()
                                if let points = history[row.id], points.count > 1 {
                                    Canvas { ctx,size in
                                        var path = Path()
                                        let peak = max(1,points.max() ?? 1)
                                        path.addLines(points.enumerated().map { i,p in
                                            CGPoint(x: Double(i)*size.width/Double(points.count-1), y: size.height*(1-p/peak))
                                        })
                                        ctx.stroke(path,with:.color(color),lineWidth:1.4)
                                    }.frame(width: 48,height: 16)
                                }
                            }.font(.caption)
                            ProgressView(value: min(1,max(0,ratio))).tint(color)
                            Text("可用磁盘  " + gib(row.sample?.freeGiB)).font(.caption)
                            Text(row.status(now)).font(.caption2).foregroundStyle(.secondary)
                        }.padding(12).background(Palette.chrome,in: RoundedRectangle(cornerRadius: 10))
                    }
                }
                if !alerts.isEmpty {
                    Text("需要关注 · \(alerts.count)").font(.headline)
                    ForEach(alerts) { row in
                        HStack {
                            Text(row.host.name); Spacer()
                            if row.profile.failed == true { Text("采集失败") }
                            if (row.profile.daysLeft(now: now) ?? 999) <= 7 { Text(row.profile.renewal(now: now) ?? "") }
                        }.foregroundStyle(.orange)
                    }
                }
            }
        }
    }
    private func stat(_ label: String,_ value: String,_ color: Color) -> some View {
        VStack(alignment: .leading,spacing: 7) {
            Text(label).foregroundStyle(.secondary)
            Text(value).font(.title2.bold()).monospacedDigit().foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.65)
        }.padding(12).frame(maxWidth:.infinity,alignment:.leading).background(Palette.chrome,in:RoundedRectangle(cornerRadius:10))
    }

    private func candidates(_ all: [DeskNode]) -> some View {
        let ranked = all.filter { $0.matches(query) }.map { node in
            (node: node, result: node.profile.assessment(usage,size:0,now:now))
        }.sorted { ($0.result.score ?? -1) > ($1.result.score ?? -1) }
        return VStack(alignment:.leading,spacing:12) {
            Text("候选节点 · \(ranked.count)").font(.headline)
            TextField("搜索节点",text:$query)
            Picker("用途",selection:$usage) {
                ForEach(ResourceUse.allCases,id:\.self) { Text($0.rawValue) }
            }.labelsHidden().pickerStyle(.segmented)
            Text("资源快照仅供预览，自动选机会重新检查工作区和 Codex 登录。").font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment:.leading,spacing:10) {
                    ForEach(ranked,id:\.node.id) { item in
                        HStack { dot(item.node); Text(item.node.host.name).fontWeight(.medium); Spacer() }
                        Text(item.result.reason).font(.caption).foregroundStyle(.secondary)
                        Hairline()
                    }
                }
            }
        }.padding(16)
    }
}
