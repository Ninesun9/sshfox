import SwiftUI

/// 任务页外壳:从 `TaskRunHub` 取任务控制器,出现时挂接、消失时释放。
///
/// 控制器归 hub 所有,不归页面:页面关了任务照跑、审批照等(docs/CONTROL_PLANE.md §2)。
/// 这里**不能**再在 onDisappear 里 `detach()`——那会让任务随页面一起停。
///
/// ⚠️ 关键约束:真正消费 ViewModel 的界面必须是一个用 `@ObservedObject` 持有它的**子视图**。
/// 早期版本把 ViewModel 当普通参数传给 `chatBody(vm:)`,SwiftUI 因此只订阅了 holder,
/// ViewModel 后续的 @Published 变化(新消息、流式正文、审批卡片、运行状态)全都不会触发刷新,
/// 表现为"发出去的消息要退出重进才看得到"。改结构时不要退回那种写法。
struct TaskChatView: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var viewModelHolder = ViewModelHolder()

    let task: TaskRecord

    /// StateObject 需要无参构造,这里用 holder 延迟从 hub 取控制器。
    @MainActor
    final class ViewModelHolder: ObservableObject {
        @Published var viewModel: TaskChatViewModel?
        private var attachedTaskID: UUID?

        func attachIfNeeded(task: TaskRecord, appState: AppState) {
            guard attachedTaskID == nil else { return }
            attachedTaskID = task.id
            viewModel = appState.runs.attach(task: task)
        }

        func release(appState: AppState) {
            guard let taskID = attachedTaskID else { return }
            attachedTaskID = nil
            appState.runs.release(taskID: taskID)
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
            viewModelHolder.attachIfNeeded(task: task, appState: appState)
        }
        .onDisappear {
            // 只释放挂接:空闲的控制器由 hub 回收(并在那里收敛状态、同步),
            // 在跑 / 等审批的留着。DiffView 是 sheet,不会触发这里。
            viewModelHolder.release(appState: appState)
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
    @State private var showingHandoff = false
    @State private var showingMailSettings = false
    @State private var didSendInitialGoal = false
    @State private var following = true
    @FocusState private var inputFocused: Bool
    /// 对话附件(传进工作区 sshfox-attachments/,发送时附上相对路径)。见 `ChatAttachmentModel`。
    @StateObject private var attachments = ChatAttachmentModel()

    var body: some View {
        let deliveryVisible = (vm.syncNote != nil || vm.syncedThroughUID != nil) && vm.syncEnabled
        VStack(spacing: 0) {
            skillBanner
            if let note = vm.syncNote, deliveryVisible {
                Button { showingHandoff = true } label: {
                    Label(note, systemImage: "arrow.triangle.2.circlepath").font(.caption)
                }.padding(.horizontal)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(vm.renderPlan) { item in
                            switch item.kind {
                            case .dayDivider(let date):
                                DayDividerView(date: date)
                            case .message(let message, let isFirstInGroup, let isLastInGroup):
                                MessageBubbleView(
                                    message: message,
                                    isFirstInGroup: isFirstInGroup,
                                    isLastInGroup: isLastInGroup,
                                    isDelivered: deliveryVisible && vm.deliveredUserIDs.contains(message.uid)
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
                    .frame(maxWidth: ChatMetrics.readableWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                // 手机上收起键盘必须有明确入口。这里给的是 iMessage 那种下滑收起,
                // 配合输入框上方的「收起键盘」按钮,两条路都通。
                .scrollDismissesKeyboard(.interactively)
                // 打开任务直接落在最新一条。
                //
                // 聊天流「越新越靠下」,有历史的任务从顶部打开等于每次都要手动划到底
                // 才能接着聊——转录越长越难受,而那是进这一页最常见的目的。
                //
                // ## 为什么是这个看起来很土的写法
                //
                // 这里确实在赌布局能在 50ms 内完成,不好看。但更"原生"的两条路都实测**更差**,
                // 记在这里免得后人再走一遍:
                //
                // 1. **只用 `.defaultScrollAnchor(.bottom)`** —— 没有时序问题,但它会把
                //    **短对话**也压到屏幕底部。两条消息的对话上方留一大片空白,
                //    看着像渲染出错(iMessage / Telegram 的短对话都贴顶)。
                // 2. **`.defaultScrollAnchor(.bottom)` + 内容 `minHeight` 撑满视口顶部对齐**
                //    —— 想同时解决上一条,结果**长对话变成空白页**:锚点落到了内容之外。
                //
                // 所以留显式滚动。它在内容不足一屏时天然是空操作(短对话自动贴顶),
                // 内容超一屏时精确定位到底部。代价只是那个 50ms。
                .task(id: vm.task.id) {
                    // 滚两次:第一次覆盖"内容已布局好"的情况(转录短、或视图被复用)立刻到位;
                    // 第二次等 LazyVStack 把下方的行补齐之后校准。缺任意一次都会有一类情况落不准。
                    // 不加动画:首次定位是"就该在这儿",带动画会看到内容从头飞到尾。
                    proxy.scrollTo("bottom", anchor: .bottom)
                    try? await Task.sleep(for: .milliseconds(50))
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                #if os(macOS)
                // 只有用户滚动时才暂停跟随，流式正文变高本身不算用户上翻。
                .onScrollPhaseChange { _, phase, context in
                    let geometry = context.geometry
                    let distance = geometry.contentSize.height - geometry.visibleRect.maxY
                    if phase == .interacting || phase == .decelerating { following = false }
                    if phase == .idle { following = distance < 36 }
                }
                .overlay(alignment: .bottom) {
                    if !following {
                        Button {
                            following = true
                            proxy.scrollTo("bottom", anchor: .bottom)
                        } label: {
                            Label(vm.pendingApproval == nil ? "回到最新消息" : "查看待批准操作", systemImage: "arrow.down")
                        }
                        .buttonStyle(.borderedProminent).padding(.bottom, 12)
                    }
                }
                #endif
                .onChange(of: vm.transcript.count) {
                    guard following else { return }
                    withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onChange(of: vm.streamingText) {
                    guard following else { return }
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
                // 键盘升起时也要重新贴底。
                //
                // 少了这一条的表现就是「一打开键盘,最后几条消息被挡住」:
                // 键盘出现让 ScrollView 变矮,但内容偏移不动,原本贴底的位置就被推到了
                // 输入框后面。中文输入更明显——候选词栏又多占一截高度。
                //
                // 等一帧再滚:焦点变化和键盘动画是同时开始的,立刻滚会按**变矮之前**的
                // 高度算,还是差一截。这里和首次定位是同一类时序问题(见上面那段注释)。
                .onChange(of: inputFocused) { _, focused in
                    guard focused && following else { return }
                    Task {
                        try? await Task.sleep(for: .milliseconds(120))
                        withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                }
                // 审批卡片出现时立刻收起键盘。
                // 卡片渲染在对话流里,键盘升着的时候很可能正好被挡住,
                // 而用户不点这张卡,AgentRuntime 就一直挂在 continuation 上——
                // 表现成"任务卡死",但其实只是按钮在键盘后面。
                .onChange(of: vm.pendingApproval?.id) { _, newValue in
                    if newValue != nil {
                        inputFocused = false
                        if following { proxy.scrollTo("bottom", anchor: .bottom) }
                    }
                }
            }

            // 收件箱:别的任务写来的信。放在输入栏上方而不是对话流里——它不是对话的一部分,
            // 交给 AI 之前这个任务的 AI 根本看不到它。
            TaskInboxView(taskID: vm.task.id, isBusy: vm.isBusy) { mail in
                vm.deliverMailToAI(mail)
            }
            .frame(maxWidth: ChatMetrics.readableWidth)

            Divider()
            VStack(spacing: 0) { inputBar }
                .frame(maxWidth: ChatMetrics.readableWidth)
                .frame(maxWidth: .infinity)
        }
        .inlineNavigationTitle()
        // 顶部操作(标题菜单 + Skills / Diff 按钮)按平台摆放:iPhone 放导航栏,
        // Mac 放在对话页自己的头部栏——Mac 窗口里可能同时开着好几个任务,
        // 都往同一条窗口工具栏里塞按钮会叠成好几组。见 `taskChatChrome`。
        .taskChatChrome(
            // 标题做成菜单:对话里想确认工作区路径、或者临时开个终端看一眼,
            // 不用退回服务器详情页再点。终端走独立的 PTY 连接,
            // 与工具调用的 exec 连接互不影响。
            titleMenu: {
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
                    if !vm.host.isLocal {
                        Button { showingHandoff = true } label: {
                            Label("跨设备接续…", systemImage: "laptopcomputer.and.iphone")
                        }
                    }
                    Button {
                        showingMailSettings = true
                    } label: {
                        Label("任务邮件…", systemImage: "envelope")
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
            },
            trailing: {
                HStack(spacing: 12) {
                    Button { showingSkills = true } label: {
                        Image(systemName: "books.vertical")
                    }
                    .help("Skills")
                    Button { showingDiff = true } label: {
                        Image(systemName: "plus.forwardslash.minus")
                    }
                    .help("查看 Diff")
                }
            }
        )
        .sheet(isPresented: $showingDiff) {
            NavigationStack {
                DiffView(fetch: { await vm.fetchDiff() })
            }
        }
        .sheet(isPresented: $showingTerminal) {
            NavigationStack {
                // 带上工作区:终端会接进这个项目专属的 tmux 会话,且首次创建时就在项目目录里。
                ConsoleView(host: vm.host, workspace: vm.workspace)
            }
        }
        .sheet(isPresented: $showingHandoff) {
            TaskHandoffView(hostID: vm.host.id, currentTaskID: vm.task.id)
                .frame(minWidth: 280, idealWidth: 520, minHeight: 280, idealHeight: 520)
        }
        .sheet(isPresented: $showingMailSettings) {
            NavigationStack {
                TaskMailSettingsView(taskID: vm.task.id)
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
        // 这一页**不挂** `.keyboardDismissBar()`:收起键盘的按钮已经做进输入栏左侧。
        // 两个都留会出现两个「收起键盘」入口,而且键盘上方那条会把输入框再顶高一截。
        .onAppear {
            attachments.bind(appState: appState, hostID: vm.host.id, workspacePath: vm.workspace.remotePath)
            sendInitialGoalIfNeeded()
        }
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

    private func sendInitialGoalIfNeeded() {
        #if os(macOS)
        // 首页启动的对话已由运行控制器发送，不把截短的标题再次当作指令。
        guard vm.task.lockedConnection == nil else { return }
        #endif
        // 收信建出来的任务不自动开跑:标题只是来信的主题,要不要做由用户在收件箱里决定。
        guard vm.task.parentTaskID == nil,
              appState.database.pendingMails(for: vm.task.id).isEmpty
        else { return }
        guard !didSendInitialGoal,
              !initialGoal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              vm.transcript.filter({ $0.role != "system" }).isEmpty
        else { return }
        didSendInitialGoal = true
        vm.send(initialGoal)
    }

    @ViewBuilder
    private var inputBar: some View {
        if !vm.isRunning, let draft = vm.unsentDraft {
            Button("恢复未发送内容") {
                input = draft + (input.isEmpty ? "" : "\n" + input)
                vm.unsentDraft = nil
            }
        }
        if let usage = vm.usageSummary {
            Text(usage)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 4)
        }
        ChatAttachmentStrip(model: attachments)
        HStack(alignment: .bottom, spacing: 10) {
            // 收起键盘。放在输入框**左侧**而不是键盘上方的工具条里,有两个理由:
            // 一是右侧已经被发送/停止占着,收起和发送挨在一起很容易误点——
            // 而这两个动作的后果完全不同(一个只是收键盘,一个把消息发出去)。
            // 二是键盘上方那条工具栏在中文输入时会被候选词栏挤开,位置飘忽。
            //
            // 只在键盘真的升起时出现:键盘没起的时候摆一个"收起键盘"没有意义,
            // 还白占一块输入宽度。
            #if !os(macOS)
            if inputFocused {
                Button {
                    inputFocused = false
                } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 30)
                }
                .accessibilityLabel("收起键盘")
                .transition(.scale.combined(with: .opacity))
            }

            #endif
            ChatAttachmentButton(model: attachments)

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
                    following = true
                    vm.send(ChatAttachmentModel.compose(
                        text: input, references: attachments.takeReadyReferences()
                    ))
                    input = ""
                    // 发出去之后收起键盘:此时输入框已被禁用(isRunning 期间不能再发),
                    // 键盘留着只会挡住正在流式输出的回复。
                    inputFocused = false
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                }
                // 附件还在传时不让发:发出去的消息里会少一个引用,用户却以为带上了。
                .disabled(
                    (input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.readyReferences.isEmpty)
                        || attachments.hasUploading
                )
            }
        }
        .animation(.snappy(duration: 0.18), value: inputFocused)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        // Mac 与 iPad 上可以直接把文件拖到输入栏。
        .localFileDrop { files in attachments.add(urls: files) }
    }
}
