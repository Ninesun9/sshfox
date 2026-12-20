import SwiftUI

struct ChatHome: View {
    @ObservedObject var workspace: TerminalWorkspace
    @EnvironmentObject private var db: AppDatabase
    @EnvironmentObject private var app: AppState
    @StateObject private var launcher = ChatLauncher()
    @FocusState private var focused: Bool
    @State private var showSelection = false
    @State private var filter = ""
    @Environment(\.openSettings) private var settings
    private var pinned: SSHHost? { db.host(id: launcher.pin) }
    private var mention: String? {
        let input = launcher.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard input.hasPrefix("@") || input.hasPrefix("＠") else { return nil }
        return String(input.dropFirst().prefix { !$0.isWhitespace })
    }
    private var showingPicker: Bool {
        launcher.picking || (mention != nil && !launcher.text.trimmingCharacters(in:.whitespacesAndNewlines).contains(where: \.isWhitespace))
    }
    private var choices: [SSHHost] {
        let query = mention ?? filter
        return db.hosts.filter { h in
            query.isEmpty || h.name.localizedCaseInsensitiveContains(query) || h.hostname.localizedCaseInsensitiveContains(query) || h.username.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(spacing: 20) {
                    Spacer(minLength: 20)
                    FoxBrand().frame(width: 43, height: 43)
                    Text("今天想完成什么？").font(.system(size: 27,weight: .semibold))
                    VStack(alignment:.leading,spacing:14) {
                        TextField("描述任务，或输入 @ 指定一台服务器…",text:$launcher.text,axis:.vertical)
                            .textFieldStyle(.plain).font(.system(size:16)).lineLimit(3...9).focused($focused)
                            .onSubmit { submit() }
                        if showingPicker { picker }
                        Divider()
                        HStack {
                            Button { filter = ""; launcher.picking.toggle(); focused = true } label: {
                                Label(pinned?.name ?? (launcher.pin == nil ? "自动选机" : "目标已删除"),systemImage:"at")
                                    .lineLimit(1)
                            }.buttonStyle(.borderless)
                            if launcher.pin != nil {
                                Button { launcher.pin = nil; launcher.error = "" } label: {
                                    Image(systemName:"xmark.circle.fill")
                                }.buttonStyle(.plain).help("恢复自动分配")
                            } else if mention == nil {
                                Picker("用途",selection:$launcher.use) {
                                    ForEach(ResourceUse.allCases,id:\.self) { Text($0.rawValue) }
                                }.labelsHidden().frame(width: 85)
                                TextField("空间",text:$launcher.size).frame(width:54).help("所需空间，留空不限")
                                Text("GiB").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if launcher.busy { ProgressView().controlSize(.small) }
                            Button(action:submit) {
                                Image(systemName:"arrow.up").font(.headline).frame(width:24,height:26)
                            }.buttonStyle(.borderedProminent).buttonBorderShape(.circle)
                                .help("核对任务与目标").disabled(launcher.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                        }
                    }.padding(18).background(Palette.raised,in:RoundedRectangle(cornerRadius:18))
                        .overlay(RoundedRectangle(cornerRadius:18).stroke(focused ? Color.cyan.opacity(0.46) : Palette.hairline))
                    if !launcher.error.isEmpty {
                        Text(launcher.error).foregroundStyle(.orange).textSelection(.enabled)
                        if !launcher.ranking.isEmpty {
                            DisclosureGroup("选机详情", isExpanded: $showSelection) { ChatRanking(rows: launcher.ranking) }
                        }
                    }
                    HStack {
                        Button { settings() } label: {
                            Label(db.defaultModelConfig?.name ?? "配置模型", systemImage:"slider.horizontal.3")
                        }
                        Spacer()
                        Text(launcher.pin == nil && mention == nil ? "自动分配 · 仅资源池" : "指定连接 · 不换机")
                    }.buttonStyle(.plain).font(.callout).foregroundStyle(.secondary)
                    if !showingPicker {
                        HStack {
                            Button("安装软件") { launcher.picking = launcher.pin == nil; launcher.text = "请检查系统并安装 "; focused = true }
                            Button("检查磁盘") { launcher.text = "检查磁盘占用，列出建议，不删除文件。"; focused = true }
                            Button("多机编排") { workspace.openTask(DeskPage.flow.id) }
                        }.disabled(!launcher.text.isEmpty)
                    }
                    Spacer(minLength: 30)
                }.frame(maxWidth: 710).padding(.horizontal,24)
                    .frame(maxWidth:.infinity,minHeight:geo.size.height)
            }
        }
        .disabled(launcher.busy)
        .overlay(alignment:.bottom) {
            if launcher.busy && !launcher.progress.isEmpty {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(launcher.progress).monospacedDigit()
                    if launcher.progress.hasPrefix("采集") {
                        Button("取消选机") { launcher.cancelSelection() }
                    }
                }.padding(12).background(Palette.raised,in: Capsule()).padding(.bottom,12)
            }
        }
        .onDisappear { launcher.cancelSelection() }
        .sheet(item:$launcher.offer) { plan in
            ChatConfirmation(plan: plan, ranking: launcher.ranking) { confirmed in
                Task { await launcher.start(confirmed, app:app, workspace:workspace) }
            }
        }
    }
    private func submit() {
        guard !launcher.busy else { return }
        if launcher.picking && launcher.pin == nil {
            launcher.error = "请先选择目标服务器，或再次点自动选机收起列表。"
            return
        }
        launcher.submit(app)
    }
    @ViewBuilder private var picker: some View {
        let pool = Set(db.fleetHosts.map(\.id))
        if mention == nil { TextField("筛选服务器、地址或账号", text:$filter) }
        ScrollView {
            LazyVStack(alignment:.leading,spacing:6) {
                if choices.isEmpty { Text("没有匹配的连接，请检查名称或在节点页添加。").foregroundStyle(.secondary) }
                ForEach(choices) { host in
                    Button {
                        if let mention {
                            let input = launcher.text.trimmingCharacters(in:.whitespacesAndNewlines)
                            launcher.text = String(input.dropFirst(mention.count+1)).trimmingCharacters(in:.whitespacesAndNewlines)
                        }
                        launcher.pin = host.id
                        launcher.picking = false
                        launcher.error = ""
                        focused = true
                    } label: {
                        HStack {
                            Text(host.name).bold()
                            Text(host.username + "@" + host.hostname + " · " + String(host.port)).foregroundStyle(.secondary)
                            Spacer()
                            if !pool.contains(host.id) { Text("池外").foregroundStyle(.orange) }
                        }.lineLimit(1).padding(6).background(Palette.chrome,in:RoundedRectangle(cornerRadius:6))
                    }.buttonStyle(.plain)
                }
            }
        }.frame(height:min(180,CGFloat(max(1,choices.count))*40))
    }
}

private struct ChatRanking: View {
    let rows: [ChatSelection.Result]
    var body: some View {
        ForEach(rows) { row in
            HStack {
                Image(systemName: row.score == nil ? "minus.circle" : "checkmark.circle")
                    .foregroundStyle(row.score == nil ? Color.secondary : .mint)
                Text(row.host.name).lineLimit(1)
                Spacer()
                Text(row.reason).foregroundStyle(.secondary)
            }.font(.callout).padding(.vertical, 3)
        }
    }
}

private struct ChatConfirmation: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var db: AppDatabase
    @State var plan: ChatLauncher.Offer
    let ranking: [ChatSelection.Result]
    let confirm: (ChatLauncher.Offer) -> Void

    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text("确认对话目标").font(.title2.bold())
            Text(plan.host.name + " · " + plan.host.username + "@" + plan.host.hostname + ":" + String(plan.host.port)).textSelection(.enabled)
            Text(plan.reason).foregroundStyle(.cyan)
            if let days = db.resources[plan.host.id]?.daysLeft(now: Date()), days <= 0 {
                Text("已到续费日，请核对服务器归属再继续。").foregroundStyle(.orange)
            }
            if !plan.spaces.isEmpty {
                Picker("工作区", selection:$plan.space) {
                    ForEach(plan.spaces) { space in
                        Text(space.name + " · " + space.remotePath).tag(Optional(space))
                    }
                    Text("新建独立目录").tag(Workspace?.none)
                }
            }
            Text(plan.space?.remotePath ?? "将创建私有工作区 ~/" + plan.folder).textSelection(.enabled)
            ScrollView {
                VStack(alignment:.leading, spacing:14) {
                    Text(plan.message).frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)
                    if plan.automatic {
                        DisclosureGroup("选机详情 · " + String(ranking.count) + " 个节点") {
                            ChatRanking(rows:ranking)
                        }
                    }
                }
            }
            Text("使用「" + plan.model.name + "」处理消息及工具结果。后续对话绑定此连接。安装和其他 shell 命令将单独请求批准，执行权限取决于 SSH 账号。")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(plan.space == nil ? "创建工作区并发送" : "发送") {
                    confirm(plan)
                }.buttonStyle(.borderedProminent)
            }
        }.padding(24).frame(width:570,height:460)
    }
}
