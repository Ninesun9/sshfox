import SwiftUI

/// 任务页外壳:只负责延迟装配 ViewModel 与生命周期收敛。
///
/// ⚠️ 关键约束:真正消费 ViewModel 的界面必须是一个用 `@ObservedObject` 持有它的**子视图**。
/// 早期版本把 ViewModel 当普通参数传给 `chatBody(vm:)`,SwiftUI 因此只订阅了 holder,
/// ViewModel 后续的 @Published 变化(新消息、流式正文、审批卡片、运行状态)全都不会触发刷新,
/// 表现为"发出去的消息要退出重进才看得到"。改结构时不要退回那种写法。
struct TaskChatView: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var viewModelHolder = ViewModelHolder()

    let task: TaskRecord

    /// StateObject 需要无参构造,这里用 holder 延迟装配 ViewModel。
    @MainActor
    final class ViewModelHolder: ObservableObject {
        @Published var viewModel: TaskChatViewModel?
        func setUpIfNeeded(task: TaskRecord, appState: AppState) {
            guard viewModel == nil else { return }
            viewModel = TaskChatViewModel(task: task, appState: appState)
        }
    }

    var body: some View {
        Group {
            if let vm = viewModelHolder.viewModel {
                TaskChatContentView(vm: vm, initialGoal: task.title)
            } else {
                ContentUnavailableView(
                    "任务数据不完整",
                    systemImage: "exclamationmark.triangle",
                    description: Text("对应的工作区或主机可能已被删除。")
                )
            }
        }
        .onAppear {
            viewModelHolder.setUpIfNeeded(task: task, appState: appState)
        }
        .onDisappear {
            // 返回列表即结束本次会话:runtime 随页面销毁,任务状态必须同步收敛,
            // 否则列表会一直显示"执行中"。DiffView 是 sheet,不会触发这里。
            viewModelHolder.viewModel?.detach()
        }
    }
}

// MARK: - 对话主体

/// 用 `@ObservedObject` 订阅 ViewModel,保证流式正文、新消息与审批卡片实时刷新。
private struct TaskChatContentView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var vm: TaskChatViewModel
    /// 任务标题即首条目标,进入页面时自动发出(仅当对话还是空的)。
    let initialGoal: String

    @State private var input: String = ""
    @State private var showingDiff = false
    @State private var showingSkills = false
    @State private var showingTerminal = false
    @State private var didSendInitialGoal = false
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            skillBanner

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(renderPlan) { item in
                            switch item.kind {
                            case .dayDivider(let date):
                                DayDividerView(date: date)
                            case .message(let message, let isFirstInGroup, let isLastInGroup):
                                MessageBubbleView(
                                    message: message,
                                    isFirstInGroup: isFirstInGroup,
                                    isLastInGroup: isLastInGroup,
                                    isDelivered: vm.syncEnabled && isDelivered(message)
                                )
                            }
                        }

                        // 流式正文优先于"正在执行 X"——两者按设计不会同时非空
                        // (文字回复和工具调用是同一轮里先后发生的两个阶段),
                        // 这里的判断顺序只是个保险,不是真的会二选一。
                        if !vm.streamingText.isEmpty {
                            HStack(alignment: .bottom, spacing: ChatMetrics.avatarSpacing) {
                                AIAvatar()
                                Text(vm.streamingText)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 9)
                                    .background(
                                        RoundedRectangle(cornerRadius: ChatMetrics.bubbleLargeRadius, style: .continuous)
                                            .fill(Color(.secondarySystemBackground))
                                    )
                                Spacer(minLength: 44)
                            }
                        } else if let activity = vm.currentActivity {
                            ActivityIndicatorBubble(text: activity)
                        }

                        if let approval = vm.pendingApproval {
                            ApprovalCardView(request: approval) { approved in
                                vm.resolveApproval(approved: approved)
                            }
                            .padding(.leading, ChatMetrics.avatarColumn)
                        }

                        if let error = vm.setupError {
                            Label(error, systemImage: "gearshape.arrow.triangle.2.circlepath")
                                .font(.caption)
                                .foregroundStyle(Color.caution)
                                .padding(10)
                                .background(Color.caution.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                        }

                        if let warning = vm.skillLoadWarning {
                            Label(warning, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(Color.caution)
                                .padding(10)
                                .background(Color.caution.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                        }

                        if let note = vm.lastRunNote {
                            Text(note)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
                // 手机上收起键盘必须有明确入口。这里给的是 iMessage 那种下滑收起,
                // 配合输入框上方的「收起键盘」按钮,两条路都通。
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: vm.transcript.count) {
                    withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onChange(of: vm.streamingText) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                // 审批卡片出现时立刻收起键盘。
                // 卡片渲染在对话流里,键盘升着的时候很可能正好被挡住,
                // 而用户不点这张卡,AgentRuntime 就一直挂在 continuation 上——
                // 表现成"任务卡死",但其实只是按钮在键盘后面。
                .onChange(of: vm.pendingApproval?.id) { _, newValue in
                    if newValue != nil { inputFocused = false }
                }
            }

            Divider()
            inputBar
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // 标题做成菜单:对话里想确认工作区路径、或者临时开个终端看一眼,
            // 不用退回服务器详情页再点。终端走独立的 PTY 连接,
            // 与工具调用的 exec 连接互不影响。
            ToolbarItem(placement: .principal) {
                Menu {
                    Section(vm.workspaceRoot) {
                        Button {
                            showingTerminal = true
                        } label: {
                            Label("打开终端", systemImage: "terminal")
                        }
                        Button {
                            showingDiff = true
                        } label: {
                            Label("查看 Diff", systemImage: "plus.forwardslash.minus")
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(vm.workspaceName)
                            .font(.headline)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.primary)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 12) {
                    Button { showingSkills = true } label: {
                        Image(systemName: "books.vertical")
                    }
                    Button { showingDiff = true } label: {
                        Image(systemName: "plus.forwardslash.minus")
                    }
                }
            }
        }
        .sheet(isPresented: $showingDiff) {
            NavigationStack {
                DiffView(fetch: { await vm.fetchDiff() })
            }
        }
        .sheet(isPresented: $showingTerminal) {
            NavigationStack {
                ConsoleView(host: vm.host)
            }
        }
        .sheet(isPresented: $showingSkills) {
            NavigationStack {
                TaskSkillPickerView(
                    workspace: vm.workspace,
                    host: vm.host,
                    initialKeys: vm.task.enabledSkillKeys
                ) { keys in
                    vm.updateEnabledSkills(keys: keys)
                }
            }
        }
        .keyboardDismissBar()
        .onAppear { sendInitialGoalIfNeeded() }
    }

    private var skillBanner: some View {
        let keys = SkillCatalog.resolvedKeys(
            taskKeys: vm.task.enabledSkillKeys,
            localSkills: appState.database.localSkills
        )
        return Button { showingSkills = true } label: {
            HStack(spacing: 6) {
                Image(systemName: "books.vertical.fill")
                    .font(.caption)
                if let explicit = vm.task.enabledSkillKeys {
                    Text(explicit.isEmpty ? "Skills: 已关闭" : "Skills: \(explicit.count) 个启用")
                        .font(.caption)
                } else {
                    Text(keys.isEmpty ? "Skills: 默认(无) · 点此配置" : "Skills: 默认 \(keys.count) 个")
                        .font(.caption)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(.secondarySystemBackground))
        }
        .buttonStyle(.plain)
    }

    /// system 消息永远不进聊天流,过滤之后再规划分组与日期分隔线。
    private var renderPlan: [ChatLayout.Item] {
        ChatLayout.plan(for: vm.transcript.filter { $0.role != "system" })
    }

    /// 这条用户消息是否已经确认同步到了服务器。
    ///
    /// `syncedThroughUID` 记录的是"最后一次成功推送覆盖到哪条消息",转录只会追加、
    /// 不会重排,所以拿它在数组里的位置和当前消息比较序号就够了——不需要维护一个集合。
    private func isDelivered(_ message: ProviderMessage) -> Bool {
        guard message.role == "user", let throughUID = vm.syncedThroughUID else { return false }
        guard let throughIndex = vm.transcript.firstIndex(where: { $0.uid == throughUID }),
              let messageIndex = vm.transcript.firstIndex(where: { $0.uid == message.uid })
        else { return false }
        return messageIndex <= throughIndex
    }

    private func sendInitialGoalIfNeeded() {
        guard !didSendInitialGoal,
              !initialGoal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              vm.transcript.filter({ $0.role != "system" }).isEmpty
        else { return }
        didSendInitialGoal = true
        vm.send(initialGoal)
    }

    @ViewBuilder
    private var inputBar: some View {
        if let usage = vm.usageSummary {
            Text(usage)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 4)
        }
        HStack(alignment: .bottom, spacing: 10) {
            TextField("描述你的开发任务…", text: $input, axis: .vertical)
                .lineLimit(1...5)
                .focused($inputFocused)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))

            if vm.isRunning {
                Button {
                    vm.stop()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.red)
                }
            } else {
                Button {
                    vm.send(input)
                    input = ""
                    // 发出去之后收起键盘:此时输入框已被禁用(isRunning 期间不能再发),
                    // 键盘留着只会挡住正在流式输出的回复。
                    inputFocused = false
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                }
                .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}
