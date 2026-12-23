import SwiftUI

/// 头像列宽度,气泡与系统卡片的左侧缩进都靠它对齐——头像 24pt + 间距 7pt。
enum ChatMetrics {
    static let avatarSize: CGFloat = 24
    static let avatarSpacing: CGFloat = 7
    static let avatarColumn: CGFloat = avatarSize + avatarSpacing
    static let bubbleLargeRadius: CGFloat = 18
    static let bubbleSmallRadius: CGFloat = 5
    /// 对话内容的最大宽度。iPad 横屏铺满时一行能排一百多个汉字,眼睛跟不上换行;
    /// 超出这个宽度就居中留白,和 Mail / Messages 在 iPad 上的做法一致。
    static let readableWidth: CGFloat = 760
}

// MARK: - AI 头像

/// AI 一侧固定的小头像。同一组连续消息只在第一条露出,其余用 `visible: false`
/// 占位但不显示——保持左侧对齐,不是每条都露头像(那不是聊天软件的规矩)。
struct AIAvatar: View {
    var visible: Bool = true

    var body: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [Color.accentColor, Color.accentColor.opacity(0.55)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
            )
            .frame(width: ChatMetrics.avatarSize, height: ChatMetrics.avatarSize)
            .overlay {
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .opacity(visible ? 1 : 0)
            .accessibilityHidden(true)
    }
}

// MARK: - 日期分隔线

func dayDividerLabel(_ date: Date) -> String {
    let calendar = Calendar.current
    if calendar.isDateInToday(date) { return "今天" }
    if calendar.isDateInYesterday(date) { return "昨天" }
    return date.formatted(.dateTime.month(.wide).day())
}

struct DayDividerView: View {
    let date: Date

    var body: some View {
        Text(dayDividerLabel(date))
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Color(.secondarySystemBackground), in: Capsule())
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
    }
}

// MARK: - 消息气泡

struct MessageBubbleView: View {
    let message: ProviderMessage
    /// 是否是同发送者连续消息里的第一条:决定要不要露头像、气泡朝头像那侧的角是不是收尖。
    var isFirstInGroup: Bool = true
    /// 是否是这一组的最后一条:决定要不要在气泡下方露出时间(与已送达标记)。
    var isLastInGroup: Bool = true
    /// 仅对 `role == "user"` 生效:这条消息是否已经确认同步到了远端服务器。
    var isDelivered: Bool = false

    var body: some View {
        switch message.role {
        case "user":
            VStack(alignment: .trailing, spacing: 3) {
                HStack {
                    Spacer(minLength: 44)
                    Text(message.content ?? "")
                        .foregroundStyle(.white)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 9)
                        .background(userShape.fill(Color.accentColor))
                }
                if isLastInGroup { metaLine }
            }

        case "assistant":
            if let content = message.content, !content.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .bottom, spacing: ChatMetrics.avatarSpacing) {
                        AIAvatar(visible: isFirstInGroup)
                        Text(content)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9)
                            .background(aiShape.fill(Color(.secondarySystemBackground)))
                            .textSelection(.enabled)
                        Spacer(minLength: 44)
                    }
                    if isLastInGroup {
                        metaLine.padding(.leading, ChatMetrics.avatarColumn)
                    }
                }
            }

        case "tool":
            HStack(alignment: .top, spacing: ChatMetrics.avatarSpacing) {
                AIAvatar(visible: isFirstInGroup)
                ToolResultCard(message: message)
            }

        default:
            EmptyView()
        }
    }

    private var userShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: ChatMetrics.bubbleLargeRadius,
            bottomLeadingRadius: ChatMetrics.bubbleLargeRadius,
            bottomTrailingRadius: isFirstInGroup ? ChatMetrics.bubbleLargeRadius : ChatMetrics.bubbleSmallRadius,
            topTrailingRadius: isFirstInGroup ? ChatMetrics.bubbleSmallRadius : ChatMetrics.bubbleLargeRadius,
            style: .continuous
        )
    }

    private var aiShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: isFirstInGroup ? ChatMetrics.bubbleSmallRadius : ChatMetrics.bubbleLargeRadius,
            bottomLeadingRadius: isFirstInGroup ? ChatMetrics.bubbleLargeRadius : ChatMetrics.bubbleSmallRadius,
            bottomTrailingRadius: ChatMetrics.bubbleLargeRadius,
            topTrailingRadius: ChatMetrics.bubbleLargeRadius,
            style: .continuous
        )
    }

    @ViewBuilder
    private var metaLine: some View {
        // 两者都没有就不占位——不然会在气泡下面留一条空白窄缝。
        if message.createdAt != nil || (message.role == "user" && isDelivered) {
            HStack(spacing: 4) {
                if let created = message.createdAt {
                    Text(created, style: .time)
                }
                if message.role == "user" && isDelivered {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
    }
}

// MARK: - 执行中反馈(工具在远端跑的时候)

/// 任务和总管共用，流式正文优先于工具执行提示。
struct ChatProgressBubble: View {
    let streamingText: String
    let currentActivity: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if !streamingText.isEmpty || currentActivity != nil {
            HStack(alignment: .bottom, spacing: ChatMetrics.avatarSpacing) {
                AIAvatar()
                Group {
                    if !streamingText.isEmpty {
                        Text(streamingText)
                    } else if let activity = currentActivity {
                        HStack(spacing: 7) {
                            Text(activity)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if reduceMotion {
                                dots()
                            } else {
                                TimelineView(.animation) { context in
                                    dots(time: context.date.timeIntervalSinceReferenceDate)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(
                    RoundedRectangle(cornerRadius: ChatMetrics.bubbleLargeRadius, style: .continuous)
                        .fill(Color(.secondarySystemBackground))
                )
                Spacer(minLength: 44)
            }
        }
    }

    private func dots(time: TimeInterval? = nil) -> some View {
        HStack(spacing: 3) {
            ForEach(0..<3, id: \.self) { i in
                let offset = time.map { sin($0 * 4 + Double(i) * 0.6) * -2.5 } ?? 0
                Circle()
                    .frame(width: 5, height: 5)
                    .foregroundStyle(.tertiary)
                    .offset(y: CGFloat(offset))
            }
        }
    }
}

// MARK: - 工具结果卡片(默认折叠)

struct ToolResultCard: View {
    let message: ProviderMessage
    @State private var expanded = false

    private var isDenial: Bool {
        (message.content ?? "").hasPrefix("用户拒绝")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isDenial ? "hand.raised.fill" : "checkmark.circle.fill")
                        .foregroundStyle(isDenial ? Color.caution : .green)
                    Text(message.toolName ?? "工具")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            if expanded {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(message.content ?? "")
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 260)
            } else {
                Text((message.content ?? "").prefix(80).replacingOccurrences(of: "\n", with: " "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(10)
        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.3), lineWidth: 1)
        )
    }
}

// MARK: - 权限确认卡片

struct ApprovalCardView: View {
    let request: ApprovalRequest
    let onDecision: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "hand.raised.fill")
                Text("需要你的批准")
                    .font(.headline)
                Spacer()
                Text(request.risk.displayName)
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(request.risk.color.opacity(0.15), in: Capsule())
                    .foregroundStyle(request.risk.color)
            }

            Text(request.reason)
                .font(.subheadline)

            #if os(macOS)
            ScrollView(.vertical) {
                Text(verbatim: request.preview)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(maxHeight: 180)
            .scrollBounceBehavior(.basedOnSize)
            .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 8))
            #else
            ScrollView(.horizontal, showsIndicators: false) {
                Text(request.preview)
                    .font(.callout.monospaced())
                    .padding(8)
                    .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 8))
            }

            #endif

            // 写入类工具:把要写的内容摆出来。只看路径就批准等于盲批。
            if let detail = request.detail {
                Text(request.toolName == "create_file" ? "将写入的内容" : "将做的替换(- 原文 / + 新文)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ScrollView([.vertical, .horizontal]) {
                    Text(detail)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(8)
                }
                .frame(maxHeight: 240)
                .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 8))
            }

            Label(request.cwd, systemImage: "folder")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            // 如实说明边界:命令一旦被批准,在远端就是普通 shell 命令,
            // 工作区沙盒约束不了它。不要让"中风险"读起来像"系统已经帮你兜底"。
            if request.toolName == "run_command" || request.toolName == "start_background_job" {
                Text("命令以你的 SSH 账号身份执行,批准后不受工作区目录限制;风险标签只是提示,请自行确认命令内容。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Button(role: .destructive) {
                    onDecision(false)
                } label: {
                    Text("拒绝").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    onDecision(true)
                } label: {
                    Text("允许一次").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(request.risk == .high ? .red : .accentColor)
            }
        }
        .padding(14)
        .background(request.risk.color.opacity(0.08), in: RoundedRectangle(cornerRadius: ChatMetrics.bubbleLargeRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: ChatMetrics.bubbleLargeRadius, style: .continuous)
                .strokeBorder(request.risk.color.opacity(0.4), lineWidth: 1)
        )
    }
}
