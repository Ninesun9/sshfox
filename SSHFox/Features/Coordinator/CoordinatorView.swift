import SwiftUI

/// 总管对话页(docs/CONTROL_PLANE.md §6b)。从任务页列表顶部的固定行进来。
///
/// 控制器归 `AppState.coordinator`,这里用 `@ObservedObject` 订阅(硬约束 5)。
struct CoordinatorView: View {
    @EnvironmentObject private var appState: AppState
    var body: some View {
        CoordinatorChatContent(vm: appState.coordinator)
    }
}

private struct CoordinatorChatContent: View {
    @EnvironmentObject private var db: AppDatabase
    @ObservedObject var vm: CoordinatorViewModel
    @State private var input = ""
    @State private var confirmingClear = false
    @State private var renaming = false
    @State private var draftName = ""
    @FocusState private var inputFocused: Bool

    private static let suggestions = [
        "现在有什么在等我处理?",
        "最近一天完成了哪些任务?",
        "各台服务器上在跑什么?",
    ]

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if vm.renderPlan.isEmpty, vm.streamingText.isEmpty {
                            intro
                        }
                        ForEach(vm.renderPlan) { item in
                            switch item.kind {
                            case .dayDivider(let date):
                                DayDividerView(date: date)
                            case .message(let message, let isFirst, let isLast):
                                MessageBubbleView(message: message, isFirstInGroup: isFirst, isLastInGroup: isLast)
                            }
                        }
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
                            ApprovalCardView(request: approval) { vm.resolveApproval(approved: $0) }
                                .padding(.leading, ChatMetrics.avatarColumn)
                        }
                        if let error = vm.setupError ?? vm.lastRunNote {
                            Label(error, systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(Color.caution)
                                .padding(10)
                                .background(Color.caution.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: ChatMetrics.readableWidth)
                    .frame(maxWidth: .infinity)
                }
                .scrollDismissesKeyboard(.interactively)
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: vm.transcript.count) {
                    withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onChange(of: vm.streamingText) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            Divider()
            inputBar
                .frame(maxWidth: ChatMetrics.readableWidth)
                .frame(maxWidth: .infinity)
        }
        .navigationTitle(db.coordinator.displayName)
        .inlineNavigationTitle()
        // 顶部菜单走 `taskChatChrome`:iPhone 放导航栏,Mac 放窗格自己的头部栏(往窗口工具栏塞
        // 会把隐藏的标题栏撑回来,硬约束 17)。
        .taskChatChrome(
            titleMenu: {
                Menu {
                    Picker("模型", selection: Binding(
                        get: { db.coordinator.modelConfigID },
                        set: { vm.selectModel($0) }
                    )) {
                        Text("跟随默认模型").tag(UUID?.none)
                        ForEach(db.modelConfigs) { config in
                            Text(config.name).tag(UUID?.some(config.id))
                        }
                    }
                    Button {
                        draftName = db.coordinator.name ?? ""
                        renaming = true
                    } label: {
                        Label("改名…", systemImage: "pencil")
                    }
                    Divider()
                    Button(role: .destructive) {
                        confirmingClear = true
                    } label: {
                        Label("清空对话", systemImage: "trash")
                    }
                    .disabled(vm.transcript.isEmpty || vm.isBusy)
                } label: {
                    HStack(spacing: 4) {
                        Text(db.coordinator.displayName)
                            .font(.headline)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.primary)
                }
            },
            trailing: { EmptyView() }
        )
        .alert("给\(db.coordinator.displayName)改名", isPresented: $renaming) {
            TextField(CoordinatorState.defaultName, text: $draftName)
            Button("取消", role: .cancel) {}
            Button("保存") { vm.rename(draftName) }
        } message: {
            Text("留空恢复为「\(CoordinatorState.defaultName)」。最多 \(CoordinatorState.maxNameChars) 个字。")
        }
        .confirmationDialog("清空和\(db.coordinator.displayName)的对话?", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) { vm.clear() }
        } message: {
            Text("只清空这里的问答,不影响任何任务。")
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("\(db.coordinator.displayName)能看全部任务的状态与最近对话,以及各台服务器上最后一次采集到的 Job 和外部 agent。它不能替你批准、不能运行命令。", systemImage: "binoculars")
                .font(.subheadline)
            Text(db.coordinatorModelConfig == nil
                 ? "还没有配置模型,先到「设置」里添加一个。"
                 : "提问时,任务标题和最近几句对话会发给「\(vm.modelName)」。")
                .font(.caption)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Self.suggestions, id: \.self) { text in
                    Button(text) { vm.send(text) }
                        .buttonStyle(.bordered)
                        .disabled(vm.isBusy)
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 10) {
            TextField("问问全局进展…", text: $input, axis: .vertical)
                .lineLimit(1...5)
                .focused($inputFocused)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18))
            if vm.isRunning {
                Button { vm.stop() } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.red)
                }
                .accessibilityLabel("停止")
            } else {
                Button {
                    vm.send(input)
                    input = ""
                    inputFocused = false
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 30))
                }
                .accessibilityLabel("发送")
                .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

/// 任务列表顶部的固定行。不是任务,也不是新建任务的入口(4e)。
struct CoordinatorRow: View {
    @EnvironmentObject private var db: AppDatabase

    var body: some View {
        let attention = tasksNeedingAttention(in: db).count
        HStack(spacing: 10) {
            Image(systemName: "binoculars.fill")
                .font(.system(size: 17))
                .foregroundStyle(Color.accentColor)
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color.accentColor.opacity(0.12)))
            VStack(alignment: .leading, spacing: 3) {
                Text(db.coordinator.displayName)
                    .font(.subheadline.weight(.semibold))
                Text(attention > 0 ? "\(attention) 个任务需要你 · 问问全局进展" : "问问全部任务和服务器的进展")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 3)
    }
}
