import SwiftUI

/// 只有用户打开的控制面板会刷新。已提交的请求等待执行端回执，不把上传成功当成操作成功。
@MainActor
struct RemoteControlView: View {
    @EnvironmentObject private var app: AppState
    @EnvironmentObject private var db: AppDatabase
    @Environment(\.scenePhase) private var phase
    @StateObject private var controls = RemoteControls()

    let host: SSHHost
    let currentTaskID: UUID?
    let back: () -> Void
    let didTakeOver: () -> Void

    @State private var selected: UUID?
    @State private var didSelect = false
    @State private var review: Review?
    @State private var refreshing = false
    @State private var sending = false
    @State private var lastRefresh: Date?
    @State private var refreshError: String?
    @State private var actionError: String?
    @State private var pending: [UUID: Pending] = [:]
    @State private var draft = ""
    @State private var verification = ""

    private struct Pending {
        let run: UUID
        let previous: String?
        let deadline: Date
    }

    private enum Decision: String {
        case approve = "允许一次"
        case deny = "拒绝"
        case stop = "停止任务"
        case takeOver = "在本机接管"
    }

    private struct Review {
        let frame: ControlFrame
        let decision: Decision
        let model: ModelConfiguration?

        var resumes: Bool { decision == .takeOver && frame.needsResume && frame.uncertain == nil }

        /// 确认时仍使用展示的快照。不同任务、执行轮次或审批请求不能共用一次确认。
        func matches(_ latest: ControlFrame?, model currentModel: ModelConfiguration?) -> Bool {
            guard let latest, latest.id == frame.id, latest.run == frame.run,
                  latest.active == frame.active, latest.mine == frame.mine else { return false }
            switch decision {
            case .approve, .deny:
                return latest.active && !latest.mine && latest.proof != nil && latest.proof == frame.proof
            case .takeOver:
                return !latest.active && latest.revision == frame.revision && latest.uncertain == frame.uncertain
                    && (!resumes || model == currentModel)
            case .stop:
                return latest.active && !latest.mine
            }
        }
    }

    private var current: ControlFrame? { controls.items.first { $0.id == selected } }
    private var unavailable: Bool { phase != .active || refreshError != nil || lastRefresh == nil || sending }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    actionError = nil
                    if review != nil { review = nil; verification = "" }
                    else if selected != nil { selected = nil; draft = "" }
                    else { back() }
                } label: { Label("返回", systemImage: "chevron.left") }
                .disabled(sending)
                Spacer()
                Text(review?.decision.rawValue ?? "远程控制").font(.headline)
                Spacer()
                Button { Task { await refresh() } } label: {
                    Image(systemName: "arrow.clockwise").accessibilityLabel("刷新")
                }.disabled(refreshing || sending)
            }.padding()
            Divider()
            if let refreshError {
                Text("刷新失败，已暂停操作。\(refreshError)")
                    .font(.caption).foregroundStyle(.red).padding(8)
            } else if let lastRefresh {
                Text("\(host.name) · 最近刷新 \(lastRefresh.formatted(date: .omitted, time: .standard))")
                    .font(.caption).foregroundStyle(.secondary).padding(8)
            }
            if let actionError {
                Text(actionError).font(.callout).foregroundStyle(.red).padding(8)
            }
            if let review {
                confirm(review)
            } else if let current {
                details(current).id(current.id)
            } else if selected != nil {
                ContentUnavailableView("任务已不在列表中", systemImage: "questionmark.folder")
            } else {
                tasks
            }
        }
        .interactiveDismissDisabled(sending)
        .task(id: phase) {
            guard phase == .active else { lastRefresh = nil; return }
            while !Task.isCancelled {
                await refresh()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }

    private var tasks: some View {
        List {
            if lastRefresh == nil && refreshError == nil {
                ProgressView("正在读取加密检查点…")
            } else if controls.items.isEmpty {
                Text("还没有任务检查点。请确认两端已配对，并在另一台设备开始任务。")
                    .foregroundStyle(.secondary)
            }
            ForEach(controls.items) { item in
                Button { selected = item.id } label: {
                    HStack {
                        summary(item)
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
    }

    private func summary(_ frame: ControlFrame) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: frame.record.meta.displayTitle).font(.headline)
            Text(verbatim: frame.record.workspacePath).font(.caption.monospaced()).foregroundStyle(.secondary)
            HStack {
                if frame.active {
                    StatusBadge(status: frame.approval == nil ? .running : .waitingApproval)
                } else if frame.needsResume || frame.uncertain != nil {
                    Label("等待接管", systemImage: "pause.circle").font(.caption)
                } else {
                    StatusBadge(status: TaskStatus(rawValue: frame.record.status) ?? .paused)
                }
                Text(frame.mine ? "本机" : frame.record.deviceLabel).font(.caption)
            }
            Text("已完成 \(frame.step) 步 · \(frame.updatedAt.formatted(date: .abbreviated, time: .standard))")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 4)
    }

    private func details(_ frame: ControlFrame) -> some View {
        List {
            Section {
                summary(frame)
                if let activity = frame.activity { raw(activity) }
                if let receipt = frame.receipt {
                    Text("执行端回执 · \(receipt)").font(.callout).textSelection(.enabled)
                }
                if pending[frame.id] != nil {
                    Label("已提交，等待执行端确认，请勿连续发送。", systemImage: "clock")
                        .font(.callout).foregroundStyle(Color.caution)
                }
            }
            if let approval = frame.approval {
                Section("待审批操作") {
                    approvalText(frame, approval)
                    if frame.active && !frame.mine {
                        HStack {
                            Button("拒绝", role: .destructive) { begin(.deny, frame) }
                                .buttonStyle(.bordered)
                            Spacer()
                            Button("核对并批准…") { begin(.approve, frame) }
                                .buttonStyle(.borderedProminent)
                                .disabled(frame.arguments == nil)
                        }.disabled(unavailable || pending[frame.id] != nil)
                    }
                }
            }
            if frame.active {
                if frame.mine {
                    Text("任务在本机执行。请返回本机任务对话处理审批或停止任务。")
                } else {
                    Section("发送到执行设备") {
                        Text("指令由执行设备在后续步骤处理。请等收到回执后再继续发送。")
                            .font(.caption).foregroundStyle(.secondary)
                        TextField("追加指令", text: $draft, axis: .vertical)
                            .lineLimit(2...6).textFieldStyle(.roundedBorder)
                        if draft.utf8.count > 8192 {
                            Text("指令过长，请缩短至 8192 字节以内。").font(.caption).foregroundStyle(.red)
                        }
                        HStack {
                            Button("停止任务…", role: .destructive) { begin(.stop, frame) }
                                .buttonStyle(.bordered)
                            Spacer()
                            Button("发送指令") {
                                submit(.append(draft.trimmingCharacters(in: .whitespacesAndNewlines)), frame)
                            }.buttonStyle(.borderedProminent)
                                .disabled(draft.utf8.count > 8192 || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }.disabled(unavailable || pending[frame.id] != nil)
                }
            } else {
                Section("接续检查点") {
                    if frame.needsResume || frame.uncertain != nil {
                        Text("原设备已停止执行或未及时续期。可以等待原设备恢复，或在本机接管。")
                    } else {
                        Text("这轮执行已结束，可接管对话后手动继续。")
                    }
                    if let uncertain = frame.uncertain {
                        Label("上次操作结果不明，请先核查。", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Color.caution)
                        raw(uncertain)
                    }
                    Button("在本机接管任务…") { begin(.takeOver, frame) }
                        .buttonStyle(.borderedProminent).disabled(unavailable)
                }
            }
            if !frame.queued.isEmpty {
                Section("待处理的追加指令") {
                    ForEach(frame.queued.indices, id: \.self) { index in raw(frame.queued[index]) }
                }
            }
            if !frame.jobs.isEmpty {
                Section("后台任务 · 最近记录") {
                    ForEach(frame.jobs) { job in
                        Text("\(job.id) · \(job.state.displayName)").font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
            if !frame.streaming.isEmpty {
                Section("正在输出") { raw(frame.streaming) }
            }
            Section("最近对话") {
                ForEach(frame.record.messages.suffix(12).reversed()) { message in
                    if message.role != "system", let body = message.content, !body.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(message.role == "user" ? "用户" : message.role == "assistant" ? "AI" : "工具结果")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: body).textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    private func begin(_ decision: Decision, _ frame: ControlFrame) {
        verification = ""
        actionError = nil
        review = Review(frame: frame, decision: decision, model: db.defaultModelConfig)
    }

    private func confirm(_ snapshot: Review) -> some View {
        let frame = snapshot.frame
        let valid = snapshot.matches(current, model: db.defaultModelConfig)
        let note = verification.trimmingCharacters(in: .whitespacesAndNewlines)
        return List {
            Section("确认此次操作") {
                summary(frame)
                raw("\(host.username)@\(host.hostname):\(host.port)")
                if !valid {
                    Text("任务或模型已变化，请返回重新核对。").foregroundStyle(.red)
                }
            }
            switch snapshot.decision {
            case .approve, .deny:
                if let approval = frame.approval { approvalText(frame, approval) }
            case .stop:
                Text("停止后，已执行的修改不会撤销，独立后台任务可能继续运行。")
            case .takeOver:
                if let uncertain = frame.uncertain {
                    raw(uncertain)
                    Text("请在服务器核查这一步的实际结果，确认原设备不再执行。不要重复发送结果不明的命令。")
                        .foregroundStyle(Color.caution)
                    TextField("填写已核实的结果", text: $verification, axis: .vertical)
                        .lineLimit(3...8).textFieldStyle(.roundedBorder)
                    if note.utf8.count > 8192 {
                        Text("核查记录过长，请缩短至 8192 字节以内。").foregroundStyle(.red)
                    }
                    Text("核查结果会写入对话。接管后任务暂停，待你发送新消息再继续。")
                } else if snapshot.resumes {
                    if let model = snapshot.model {
                        Text("接管后会继续执行，并将对话上下文和工具结果发送给本机默认模型「\(model.name)」，可能产生费用。")
                            .foregroundStyle(Color.caution)
                    } else {
                        Text("请先在本机设置默认模型。").foregroundStyle(.red)
                    }
                    if let approval = frame.approval {
                        Text("以下待批操作将在本机重新请求确认。接管本身不会批准它。")
                        approvalText(frame, approval)
                    }
                } else {
                    Text("接管后打开已保存的对话，不会自动调用模型。")
                }
            }
            HStack {
                Button("取消") { review = nil; verification = ""; actionError = nil }.buttonStyle(.bordered)
                Spacer()
                Button(snapshot.decision.rawValue) {
                    switch snapshot.decision {
                    case .approve: submit(.approve, frame)
                    case .deny: submit(.deny, frame)
                    case .stop: submit(.stop, frame)
                    case .takeOver: takeOver(frame, verification: note)
                    }
                }.buttonStyle(.borderedProminent)
                    .tint(snapshot.decision == .stop || snapshot.decision == .deny ? Color.red : Color.accentColor)
                    .disabled(!valid || unavailable || (snapshot.resumes && snapshot.model == nil) ||
                        (snapshot.decision == .takeOver && frame.uncertain != nil && (note.isEmpty || note.utf8.count > 8192)) ||
                        (snapshot.decision == .approve && frame.arguments == nil))
            }.disabled(sending)
        }
    }

    @ViewBuilder private func approvalText(_ frame: ControlFrame, _ approval: ApprovalRequest) -> some View {
        Text("\(approval.toolName) · \(approval.risk.displayName)")
            .font(.headline).foregroundStyle(approval.risk.color)
        Text(verbatim: approval.reason)
        raw(approval.preview)
        if let detail = approval.detail { raw(detail) }
        Text("完整参数 · JSON").font(.caption.bold())
        raw(frame.arguments ?? "无法获取原始参数，不能批准。")
        Text("风险标记只作提示。批准的命令以该 SSH 账号执行，可能影响工作区以外的文件。")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func raw(_ value: String) -> some View {
        Text(verbatim: value).font(.callout.monospaced())
            .textSelection(.enabled).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
    }

    private func refresh() async {
        guard phase == .active, !refreshing, !sending else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            try await controls.refresh(host: host, app: app)
            guard !Task.isCancelled, phase == .active else { return }
            lastRefresh = Date()
            refreshError = nil
            if !didSelect {
                didSelect = true
                if let currentTaskID, controls.items.contains(where: { $0.id == currentTaskID }) {
                    selected = currentTaskID
                }
            }
            for frame in controls.items {
                guard let ticket = pending[frame.id] else { continue }
                if ticket.run != frame.run || ticket.previous != frame.receipt || !frame.active {
                    pending[frame.id] = nil
                } else if ticket.deadline < Date() {
                    pending[frame.id] = nil
                    if selected == frame.id { actionError = "未收到执行确认。请核对最新进度后再决定是否重试。" }
                }
            }
        } catch {
            if !Task.isCancelled { refreshError = error.localizedDescription }
        }
    }

    private func submit(_ action: ControlAction, _ frame: ControlFrame) {
        guard !unavailable, pending[frame.id] == nil else { return }
        perform {
            guard let latest = current, latest.run == frame.run, latest.active, !latest.mine else {
                throw ControlStore.Failure.lost
            }
            // 审批必须与当时核对的原始参数一一对应，停止和追加则绑定同一轮执行。
            let target = (action == .approve || action == .deny) ? frame : latest
            try await controls.send(action, frame: target, host: host, app: app)
            pending[frame.id] = Pending(run: frame.run, previous: latest.receipt, deadline: Date().addingTimeInterval(65))
            if case .append = action { draft = "" }
            review = nil
        }
    }

    private func takeOver(_ frame: ControlFrame, verification: String) {
        guard !unavailable else { return }
        perform {
            try await controls.takeOver(frame, verification: verification, host: host, app: app)
            didTakeOver()
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !sending else { return }
        sending = true
        actionError = nil
        Task { @MainActor in
            defer { sending = false }
            do {
                // 审批或接管与当前刷新串行，等待期间确认内容不随检查点更新而变动。
                while refreshing { try await Task.sleep(for: .milliseconds(100)) }
                guard phase == .active, refreshError == nil, lastRefresh != nil else { return }
                if let review, !review.matches(current, model: db.defaultModelConfig) { return }
                try await action()
            } catch { actionError = error.localizedDescription }
        }
    }
}
