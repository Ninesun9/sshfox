import SwiftUI

struct FleetView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var db: AppDatabase
    @ObservedObject private var model = FlowControl.shared
    @State private var reviewing = false
    @State private var reviewedAt: Date?
    @State private var reviewedSteps: [Int] = []
    @State private var recipe = ""
    @State private var clearing = false
    @State private var setup = false
    @State private var log: String?
    private let colors: [Color] = [.cyan, .mint, .orange]
    private let symbols = ["arrow.down.to.line", "cpu", "externaldrive"]
    private var stages: [CodexStage] { model.flow?.slots.map(\.stage) ?? model.stages }
    private var parallel: Bool { model.flow?.parallel ?? model.parallel }
    private var ready: [Int] {
        guard let flow = model.flow else { return [] }
        return flow.slots.indices.filter { flow.eligible($0, jobs: db.jobs) }
    }
    private func job(_ i: Int) -> JobRecord? {
        guard let slot = model.flow?.slots[i], let id = slot.job else { return nil }
        return db.jobs.first { $0.id == id && $0.workspaceID == slot.workspace.id }
    }
    private func state(_ i: Int) -> String {
        guard let flow = model.flow else { return "待选机" }
        if let j = job(i) {
            if let ok = j.succeeded { return ok ? "已成功" : "失败 · \(j.exitCode ?? -1)" }
            return j.state.displayName
        }
        if flow.slots[i].job != nil { return "待核实" }
        return ready.contains(i) ? "待批准" : "等待上游"
    }
    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "square.stack.3d.up.fill").font(.title).foregroundStyle(.cyan)
                VStack(alignment: .leading) {
                    Text("AI 编排").font(.title2.bold())
                    Text("\(db.fleetHosts.count) 个 VPS 节点  /  \(stages.count) 个阶段").foregroundStyle(.secondary)
                }
                Spacer()
                Button("节点与工作区") { setup = true }

            }
            HStack {
                if model.flow == nil {
                    Picker("", selection: $model.parallel) {
                        Text("并行执行").tag(true)
                        Text("顺序接力").tag(false)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 200)
                    Button("下载 → 计算 → 归档") {
                        model.parallel = false
                        model.stages = ResourceUse.allCases.enumerated().map { i, role in
                            var stage = i < model.stages.count ? model.stages[i] : CodexStage()
                            stage.role = role.rawValue
                            return stage
                        }
                    }
                    Spacer()
                    Button(stages.count == 2 ? "＋ 增加阶段" : "移除第三阶段") {
                        if stages.count == 2 { model.stages.append(CodexStage(role: ResourceUse.archive.rawValue)) }
                        else { model.stages.removeLast() }
                    }
                } else {
                    Label(parallel ? "并行执行" : "顺序接力", systemImage: parallel ? "arrow.triangle.branch" : "arrow.right")
                    Spacer()
                    Text("完成 \(stages.indices.filter { job($0)?.succeeded == true }.count) / \(stages.count)").monospacedDigit()
                    Button("重新编排") { clearing = true }
                }
            }
            if model.flow == nil && model.stages.allSatisfy({ $0.instruction.isEmpty }) {
                HStack {
                    TextField("快速接力 · 用 → 分隔，例如 下载数据 → 清洗数据 → 归档报告", text: $recipe)
                        .textFieldStyle(.roundedBorder)
                    Button("拆分为阶段") {
                        if let draft = CodexStage.draft(recipe) {
                            model.parallel = false
                            model.stages = draft
                            recipe = ""
                        }
                    }.disabled(CodexStage.draft(recipe) == nil)
                }
            }
            graph
                .background {
                    Canvas { context, size in
                        for x in stride(from: 4.0, to: size.width, by: 14) {
                            for y in stride(from: 4.0, to: size.height, by: 14) {
                                context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.4, height: 1.4)), with: .color(.cyan.opacity(0.17)))
                            }
                        }
                    }
                }
            ScrollView {
                VStack(spacing: 10) {
                    if let flow = model.flow {
                        ForEach(flow.slots.indices, id: \.self) { i in detail(flow.slots[i], i) }
                    } else {
                        ForEach(model.stages.indices, id: \.self) { i in editor(i) }
                        ForEach(db.fleetHosts) { host in
                            if let issue = model.issues[host.id] {
                                Text(host.name + " · " + issue).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    recentJobs
                }
            }
            HStack {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.note.isEmpty ? (parallel ? "每台服务器独立执行一项指令。" : "上游成功后刷新并批准交接。文件经 Mac 中转。") : model.note)
                    .foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
                Spacer()
                if model.flow != nil {
                    Button("刷新状态与日志") { Task { await model.refresh(app) } }
                    if !ready.isEmpty {
                        Button("核对并派发 · \(ready.count)") {
                            reviewedSteps = ready
                            reviewedAt = model.flow?.created
                            reviewing = true
                        }.buttonStyle(.borderedProminent)
                    }
                } else {
                    Button("自动选机") { Task { await model.allocate(app) } }
                        .buttonStyle(.borderedProminent).disabled(!stages.allSatisfy(\.valid))
                }
            }
        }
        .padding(20).frame(minWidth: 740, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity)
        .background(Palette.canvas)
        .environment(\.colorScheme, .dark).disabled(model.busy)
        .sheet(isPresented: $setup) { CodexDispatchView() }
        .sheet(isPresented: $reviewing) { review }
        .sheet(isPresented: Binding(get: { log != nil }, set: { if !$0 { log = nil } })) {
            VStack {
                ScrollView { Text(log ?? "").font(.body.monospaced()).textSelection(.enabled) }
                Button("关闭") { log = nil }.keyboardShortcut(.cancelAction)
            }.padding().frame(width: 650, height: 450)
        }
        .alert("清除当前编排？", isPresented: $clearing) {
            Button("取消", role: .cancel) {}
            Button("返回编辑", role: .destructive) { model.clear() }
        } message: { Text("保留指令草稿，解除作业关联。远端作业继续执行，仍可在远端 Codex 查看。再次派发可能重复运行。") }
    }

    private var recentJobs: some View {
        let jobs = db.jobs.filter { RemoteCodex.validID($0.id) }.sorted { $0.startedAt > $1.startedAt }
        return VStack(alignment: .leading, spacing: 10) {
            Hairline()
            HStack {
                Text("最近的 Codex 作业").font(.headline)
                Spacer()
                Text("最后已知状态").font(.caption).foregroundStyle(.secondary)
            }
            if jobs.isEmpty {
                Label("派发后可在这里查看各台服务器的作业记录", systemImage: "tray")
                    .foregroundStyle(.secondary)
            }
            ForEach(jobs.prefix(6)) { job in
                let ws = db.workspace(id: job.workspaceID)
                HStack {
                    Image(systemName: "terminal").foregroundStyle(.cyan)
                    Text(ws.flatMap { db.host(id: $0.hostID)?.name } ?? "主机已移除")
                    Text(ws?.name ?? "").foregroundStyle(.secondary)
                    Spacer()
                    Text(job.succeeded.map { $0 ? "成功" : "失败" } ?? job.state.displayName)
                        .foregroundStyle(job.succeeded == false ? Color.orange : .mint)
                    Text((job.checkedAt ?? job.startedAt).formatted()).monospacedDigit().foregroundStyle(.secondary)
                }.lineLimit(1)
                Hairline()
            }
        }.padding(.top, 12)
    }

    private var graph: some View {
        HStack(spacing: 12) {
            ForEach(stages.indices, id: \.self) { i in
                let stage = stages[i]
                let tint = colors[i]
                if i > 0 {
                    Image(systemName: parallel ? "plus" : "arrow.right").foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: symbols[ResourceUse.allCases.firstIndex(of: stage.use) ?? 1])
                            .symbolEffect(.pulse, isActive: job(i)?.state == .running).font(.title2).foregroundStyle(tint).shadow(color: tint.opacity(0.6), radius: 8)
                        Text("0\(i + 1)  /  " + stage.role).font(.headline.monospaced())
                        Spacer()
                        Text(state(i)).foregroundStyle(job(i)?.succeeded == false ? Color.red : tint)
                    }
                    Text(model.flow?.slots[i].host.name ?? "自动匹配").font(.title3.bold()).lineLimit(1)
                    Text(model.flow?.slots[i].reason ?? "至少 \(stage.space) GiB 可用空间").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }.padding(14).frame(maxWidth: .infinity, minHeight: 110, alignment: .leading)
                    .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(tint.opacity(0.35)))
            }
        }
    }

    private func editor(_ i: Int) -> some View {
        let stage = $model.stages[i]
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("0\(i+1)").font(.headline.monospaced()).foregroundStyle(colors[i])
                Picker("资源", selection: stage.role) {
                    ForEach(ResourceUse.allCases, id: \.rawValue) { use in Text(use.rawValue).tag(use.rawValue) }
                }.frame(width: 130)
                TextField("空间", value: stage.space, format: .number).frame(width: 66)
                Text("GiB").foregroundStyle(.secondary)
                Spacer()
                Toggle("允许写入工作区", isOn: stage.write).toggleStyle(.switch).controlSize(.small)
            }
            TextField("输入这台服务器要完成的任务", text: stage.instruction, axis: .vertical).lineLimit(1...5)
            if !parallel && i < stages.count - 1 {
                TextField("可选 · 交给下一台的根目录文件名，如 result.zip", text: stage.output)
                if !stages[i].valid && !stages[i].output.isEmpty {
                    Text("请填写指令，文件名限英文、数字、点、横线、下划线，禁止隐藏或敏感文件。").foregroundStyle(.orange)
                }
            }
        }.padding(14).background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }

    private func detail(_ slot: CodexFlow.Slot, _ i: Int) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(slot.host.username + "@" + slot.host.hostname + " · " + slot.cwd).font(.headline).foregroundStyle(colors[i])
                Spacer()
                Text(slot.stage.access.rawValue)
                if let id = slot.job, let output = model.logs[id] { Button("查看日志") { log = output } }
            }
            Text(slot.stage.prompt(input: slot.input)).textSelection(.enabled)
            if let date = job(i)?.checkedAt { Text("最后核对 " + date.formatted()).font(.caption).foregroundStyle(.secondary) }
        }.padding(14).background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("批准本次远端执行").font(.title2.bold())
            ScrollView {
                if let flow = model.flow, reviewedAt == flow.created {
                    ForEach(reviewedSteps, id: \.self) { i in
                        let slot = flow.slots[i]
                        VStack(alignment: .leading, spacing: 6) {
                            detail(slot, i)
                            Text("SSH 端口 \(slot.host.port) · " + slot.stage.access.invocation).font(.caption.monospaced())
                            if !flow.parallel && i > 0 && slot.input == nil && !flow.slots[i-1].stage.output.isEmpty {
                                let prev = flow.slots[i-1]
                                Text("将从 " + prev.host.name + " 的 " + prev.cwd + "/" + prev.stage.output + " 复制至目标工作区 sshfox-attachments/，同名改名。实际文件路径会追加到指令。").foregroundStyle(.orange)
                            }
                        }.padding(.bottom)
                    }
                }
            }
            Text("使用各机 Codex 登录，可能产生费用。审批覆盖整次调用，内部命令不逐条确认。下载仍受网络沙盒限制。")
            HStack {
                Spacer()
                Button("取消") { reviewing = false }.keyboardShortcut(.cancelAction)
                Button("批准执行") {
                    reviewing = false
                    Task {
                        guard reviewedAt == model.flow?.created else { return }
                        model.approvedIndices = reviewedSteps
                        await model.dispatch(app)
                    }
                }.disabled(reviewedAt != model.flow?.created).buttonStyle(.borderedProminent)
            }
        }.padding(20).frame(width: 620, height: 490)
    }
}
