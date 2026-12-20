import SwiftUI

struct CodexDispatchView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = CodexDispatchModel()
    var initialJobID: String? = nil
    @State private var resources = false
    @State private var addWorkspace: SSHHost?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("远端 Codex", systemImage: "terminal.fill").font(.title2.bold())
                Spacer()
                Button("资源中心") { resources = true }.disabled(model.busy)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(model.busy)
            }
            if initialJobID == nil {
                Picker("页面", selection: $model.showHistory) {
                    Text("分配任务").tag(false)
                    Text("作业记录").tag(true)
                }.pickerStyle(.segmented).labelsHidden().disabled(model.busy)
            }
            if model.showHistory || initialJobID != nil { history } else { editor }
            if !model.message.isEmpty {
                Text(model.message).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if model.busy { ProgressView("正在与远端通信…").controlSize(.small) }
        }
        .padding(20)
        .frame(width: 670, height: 620)
        .interactiveDismissDisabled(model.busy)
        .onAppear { if initialJobID != nil { model.showHistory = true } }
        .sheet(isPresented: $resources) { ResourceCenter() }
        .sheet(item: $addWorkspace) { host in
            NavigationStack {
                RemoteDirectoryPickerView(host: host) { _ in
                    addWorkspace = nil
                    model.issues.removeValue(forKey: host.id)
                }
            }.frame(width: 500, height: 540)
        }
        .sheet(item: $model.plan) { plan in
            confirmation(plan)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("给远端 Codex 的指令").font(.headline)
            TextEditor(text: $model.prompt)
                .font(.body).padding(6).scrollContentBackground(.hidden)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .frame(height: 100)
            Picker("目标", selection: $model.chosen) {
                Text("自动分配 · 所有可用 VPS").tag(UUID?.none)
                ForEach(db.hosts) { host in
                    ForEach(db.workspaces.filter { $0.hostID == host.id }) { ws in
                        Text(host.name + " · " + ws.name).tag(Optional(ws.id))
                    }
                }
            }
            .onChange(of: model.chosen) { _, _ in
                model.nodes = [:]
                model.issues = [:]
                model.message = ""
            }
            HStack {
                Picker("优先用途", selection: $model.use) {
                    ForEach(ResourceUse.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                TextField("所需空间", text: $model.size).frame(width: 84)
                Text("GiB")
                Picker("权限", selection: $model.access) {
                    ForEach(RemoteCodex.Access.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
            HStack {
                Text("\(model.prompt.utf8.count) / 16384 字节").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("检测节点") { Task { await model.prepare(app: app, dispatch: false) } }
                Button("分配并核对…") { Task { await model.prepare(app: app, dispatch: true) } }
                    .buttonStyle(.borderedProminent).disabled(!model.valid)
            }
            Text("每次分配都会重新检测。多工作区请先在资源中心指定收件工作区。下载按带宽选机，Codex 沙盒可能限制联网。")
                .font(.caption).foregroundStyle(.secondary)
            List {
                if db.fleetHosts.isEmpty && model.chosen == nil { Text("请右键侧栏连接，将 VPS 加入资源池。") }
                ForEach((model.chosen == nil ? db.fleetHosts : db.hosts).filter { host in
                    model.chosen == nil || db.workspace(id: model.chosen)?.hostID == host.id
                }) { host in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(host.name).font(.headline)
                            Spacer()
                            if !db.workspaces.contains(where: { $0.hostID == host.id }) {
                                Button("添加工作区…") { addWorkspace = host }
                            }
                            if let node = model.nodes[host.id] {
                                Text(node.version)
                                Text(node.sample.date, style: .time)
                            }
                        }
                        if let node = model.nodes[host.id] {
                            let result = RemoteCodex.score(node, profile: db.resources[host.id] ?? ResourceProfile(),
                                use: model.use, size: model.amount ?? 0, automatic: model.chosen == nil, now: Date())
                            Text(node.workspace.name + " · " + result.1)
                                .foregroundStyle(result.0 == nil ? Color.secondary : Color.accentColor)
                            Text(node.sample.summary).font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(model.issues[host.id] ?? "待检测").foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 4)
                }
            }
        }.disabled(model.busy)
    }

    private func confirmation(_ plan: RemoteCodex.Plan) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("确认远端执行").font(.title2.bold())
            Text(plan.node.host.name + " · " + plan.node.workspace.name).font(.headline)
            Text("\(plan.node.host.username)@\(plan.node.host.hostname):\(plan.node.host.port) · \(plan.node.cwd)").textSelection(.enabled)
            Text(plan.reason + " · " + plan.access.rawValue)
            Text(plan.access.invocation).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            ScrollView {
                Text(plan.prompt).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            Text("将使用这台服务器的 Codex 登录与配置，可能向模型服务商发送指令和相关源码并产生费用。远端 CLI 在所选沙盒内自行运行命令，SSHFox 不会逐条询问。日志保存在远端，关闭窗口不会停止作业。")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("取消") { model.plan = nil }.keyboardShortcut(.cancelAction)
                Button("批准并启动") {
                    model.plan = nil
                    Task { await model.submit(plan, app: app) }
                }.buttonStyle(.borderedProminent)
            }
        }.padding(20).frame(width: 580, height: 460)
    }

    private var history: some View {
        let jobs = db.jobs.filter { RemoteCodex.validID($0.id) && (initialJobID == nil || initialJobID == $0.id) }.sorted { $0.startedAt > $1.startedAt }
        return VStack(alignment: .leading) {
            Text("显示上次已知状态。点「查看结果」刷新状态并读取最后 24 KB 日志。").foregroundStyle(.secondary)
            List(jobs) { job in
                let ws = db.workspace(id: job.workspaceID)
                let host = db.host(id: ws?.hostID)
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        if let title = job.dispatchTitle { Text(title).lineLimit(2) }
                        Text((host?.name ?? "原主机已删除") + " · " + (ws?.name ?? job.cwd)).font(.headline)
                        Text(job.startedAt.formatted() + " · " + job.id.prefix(14)).font(.caption).foregroundStyle(.secondary)
                        if let date = job.checkedAt { Text("更新于 " + date.formatted()).font(.caption2) }
                    }
                    Spacer()
                    Text(job.exitCode.map { $0 == 0 ? "已完成" : "退出码 \($0)" } ?? job.state.displayName)
                    Button("查看结果") { Task { await model.refresh(job, app: app) } }.disabled(model.busy)
                }.padding(.vertical, 4)
            }.overlay { if jobs.isEmpty { Text("还没有远端 Codex 作业").foregroundStyle(.secondary) } }
            if let id = model.logID {
                Text(id).font(.caption).textSelection(.enabled)
                ScrollView {
                    Text(model.log).font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: 190)
            }
        }
    }
}
