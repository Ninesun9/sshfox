import SwiftUI

struct ResourceCenter: View {
    @EnvironmentObject private var db: AppDatabase
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var use = ResourceUse.archive
    @State private var size = ""
    @State private var editing: SSHHost?
    @State private var batch = false
    var select: ((UUID) -> Void)? = nil

    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 30)) { tick in
                content(now: tick.date)
            }
            .navigationTitle("资源中心")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .sheet(item: $editing) { host in
                ResourceEditor(host: host, profile: db.resources[host.id] ?? ResourceProfile())
            }
        }
        .frame(minWidth: 280, idealWidth: 500, minHeight: 360, idealHeight: 550)
    }

    private func content(now: Date) -> some View {
        let amount = size.isEmpty ? 0 : Int(size)
        #if os(macOS)
        let hosts = [SSHHost.local] + db.fleetHosts
        #else
        let hosts = db.agentHosts
        #endif
        let rows = hosts.map { host in
            let profile = db.resources[host.id] ?? ResourceProfile()
            let result = profile.assessment(use, size: amount ?? 0, now: now)
            return (host: host, profile: profile, score: result.score, reason: result.reason)
        }.sorted { ($0.score ?? -1) > ($1.score ?? -1) }
        let urgent = hosts.filter { (db.resources[$0.id]?.daysLeft(now: now) ?? 99) <= 7 }
        let valid = (amount ?? -1) >= 0
        return List {
            if !urgent.isEmpty {
                Section("七天内到期或已过期") {
                    ForEach(urgent) { host in
                        Button { editing = host } label: {
                            LabeledContent(host.name, value: db.resources[host.id]?.renewal(now: now) ?? "")
                                .foregroundStyle(.orange)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
            Section {
                Picker("用途", selection: $use) {
                    ForEach(ResourceUse.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                HStack {
                    Text("所需空间")
                    TextField("不限", text: $size).multilineTextAlignment(.trailing)
                    Text("GiB").foregroundStyle(.secondary)
                }
                if !valid { Text("请输入非负整数").foregroundStyle(.red) }
                if valid, let best = rows.first, best.score != nil {
                    Label("建议使用 " + best.host.name, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green).font(.headline)
                } else if valid {
                    Text("暂无符合条件的主机").foregroundStyle(.secondary)
                }
                Button {
                    batch = true
                    Task {
                        defer { batch = false }
                        await withTaskGroup(of: Void.self) { group in
                            for (index, host) in hosts.enumerated() {
                                if index >= 3 { await group.next() }
                                group.addTask { await db.sampleCapacity(host.id, app: app) }
                            }
                        }
                    }
                } label: {
                    Label(batch ? "正在采集…" : "采集全部 · \(hosts.count) 条配置", systemImage: "arrow.clockwise")
                }.disabled(batch || hosts.isEmpty || !db.sampling.isEmpty)
            } footer: {
                Text("仅手动采集。推荐使用十分钟内的快照，按配置分别列出，别名可能指向同一台机器。" + (use == .download ? "下载按所需空间估算流量，带宽和额度需手动填写。" : ""))
            }
            ForEach(rows, id: \.host.id) { row in
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label(row.host.name, systemImage: row.host.isLocal ? "desktopcomputer" : "server.rack")
                                .font(.headline)
                            Spacer()
                            if db.sampling.contains(row.host.id) {
                                ProgressView().controlSize(.small)
                            } else {
                                Button { Task { await db.sampleCapacity(row.host.id, app: app) } } label: {
                                    Image(systemName: "arrow.clockwise")
                                }.accessibilityLabel("刷新此主机").disabled(batch)
                            }
                            Button { editing = row.host } label: {
                                Image(systemName: "slider.horizontal.3")
                            }.accessibilityLabel("资源与续费设置")
                        }
                        if valid { Text(row.reason).foregroundStyle(row.score == nil ? Color.secondary : Color.accentColor) }
                        if let sample = row.profile.sample {
                            Text(sample.summary)
                            Text(row.profile.directory + " · " + sample.date.formatted(date: .abbreviated, time: .standard))
                                .foregroundStyle(.secondary)
                        }
                        if !row.host.isLocal {
                            Button(row.profile.renewal(now: now) ?? "设置到期日与续费提醒") { editing = row.host }
                        }
                        if let select {
                            Button("在此主机选择工作区") { select(row.host.id); dismiss() }
                        }
                    }.font(.subheadline).buttonStyle(.borderless).padding(.vertical, 5)
                }
            }
        }
    }
}

private struct ResourceEditor: View {
    let host: SSHHost
    @State var profile: ResourceProfile
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var noticeFailed = false

    private func number(_ key: WritableKeyPath<ResourceProfile, Int?>) -> Binding<String> {
        Binding(get: { profile[keyPath: key].map(String.init) ?? "" }, set: { value in
            if value.isEmpty { profile[keyPath: key] = nil }
            else if let n = Int(value), n >= 0 { profile[keyPath: key] = n }
        })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("资源设置") {
                    TextField("磁盘挂载目录", text: Binding(get: { profile.directory }, set: { profile.path = $0 }))
                    TextField("下行带宽（Mbps）", text: number(\.mbps))
                    TextField("剩余流量（GiB）", text: number(\.trafficGiB))
                    Toggle("排除选机推荐", isOn: Binding(get: { profile.excluded == true }, set: { profile.excluded = $0 }))
                    Text("填写绝对路径，如 /data。带宽与流量留空表示未知。排除推荐不会限制手动操作。").font(.caption).foregroundStyle(.secondary)
                }
                Section("跨主机任务") {
                    let spaces = db.workspaces.filter { $0.hostID == host.id }
                    Picker("收件工作区", selection: $profile.inboxWorkspaceID) {
                        Text("仅有一个时自动使用").tag(UUID?.none)
                        if let saved = profile.inboxWorkspaceID, !spaces.contains(where: { $0.id == saved }) {
                            Text("原工作区已删除，请重新指定").tag(Optional(saved))
                        }
                        ForEach(spaces) { space in
                            Text(space.name + " · " + space.remotePath).tag(Optional(space.id))
                        }
                    }
                    Text("只用于其他主机的 AI 选机建议。多工作区未指定时跳过本机，不影响手动写信或审批。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !host.isLocal {
                    Section("续费") {
                        Toggle("记录到期日", isOn: Binding(get: { profile.expiry != nil }, set: {
                            profile.expiry = $0 ? Date() : nil
                            if !$0 { profile.leadDays = nil }
                        }))
                        if profile.expiry != nil {
                            DatePicker("到期日", selection: Binding(get: { profile.expiry ?? Date() }, set: { profile.expiry = $0 }), displayedComponents: .date)
                            Picker("本机提醒", selection: $profile.leadDays) {
                                Text("关闭").tag(Int?.none)
                                Text("当天").tag(Int?.some(0))
                                ForEach([1, 3, 7, 14, 30], id: \.self) { Text("提前 \($0) 天").tag(Optional($0)) }
                            }
                            Text("按本机时间上午 9 点提醒一次。错过提醒时间且尚未过期时立即提醒。续费后请更新日期。").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(host.name)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await save() } }
                        .disabled(saving || !profile.directory.hasPrefix("/") || profile.directory.contains("\0") || profile.mbps == 0)
                }
            }
            .alert("配置已保存，续费通知未启用", isPresented: $noticeFailed) {
                Button("知道了") { dismiss() }
            } message: { Text("请检查系统通知权限，再重新设置提醒。") }
        }
        .interactiveDismissDisabled(saving)
        .frame(minWidth: 280, idealWidth: 500, minHeight: 360, idealHeight: 550)
    }

    @MainActor private func save() async {
        guard !saving, db.host(id: host.id)?.sameResourceTarget(host) == true else { return }
        saving = true
        defer { saving = false }
        let old = db.resources[host.id] ?? ResourceProfile()
        #if os(macOS)
        profile.fleetMember = old.fleetMember
        #endif
        profile.sample = old.directory == profile.directory ? old.sample : nil
        profile.failed = old.directory == profile.directory ? old.failed : nil
        db.saveResource(profile, id: host.id)
        if profile.expiry != old.expiry || profile.leadDays != old.leadDays {
            RenewalNotice.cancel(host.id)
            do {
                try await RenewalNotice.schedule(profile, id: host.id)
                if db.host(id: host.id)?.sameResourceTarget(host) != true { RenewalNotice.cancel(host.id) }
            } catch {
                if db.host(id: host.id)?.sameResourceTarget(host) == true,
                   var latest = db.resources[host.id], latest.expiry == profile.expiry, latest.leadDays == profile.leadDays {
                    latest.leadDays = nil
                    db.saveResource(latest, id: host.id)
                }
                noticeFailed = true
                return
            }
        }
        dismiss()
    }
}
