import SwiftUI

// MARK: - 消息气泡

struct MessageBubbleView: View {
    let message: ProviderMessage

    var body: some View {
        switch message.role {
        case "user":
            HStack {
                Spacer(minLength: 40)
                Text(message.content ?? "")
                    .padding(12)
                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 14))
            }
        case "assistant":
            if let content = message.content, !content.isEmpty {
                HStack {
                    Text(content)
                        .padding(12)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                        .textSelection(.enabled)
                    Spacer(minLength: 40)
                }
            }
        case "tool":
            ToolResultCard(message: message)
        default:
            EmptyView()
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
                        .foregroundStyle(isDenial ? .orange : .green)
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
        .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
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

            ScrollView(.horizontal, showsIndicators: false) {
                Text(request.preview)
                    .font(.callout.monospaced())
                    .padding(8)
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
        .background(request.risk.color.opacity(0.08), in: RoundedRectangle(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .strokeBorder(request.risk.color.opacity(0.4), lineWidth: 1)
        )
    }
}
