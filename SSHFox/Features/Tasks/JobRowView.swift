import SwiftUI

// MARK: - 后台任务行

/// 服务器详情页与「运行中」看板共用。
struct JobRowView: View {
    let job: JobRecord
    let isKilling: Bool
    let onKill: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(job.command)
                .font(.caption.monospaced())
                .lineLimit(2)

            HStack(spacing: 8) {
                Label(stateText, systemImage: icon)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(tint)
                Text(job.startedAt.formatted(.relative(presentation: .named).locale(.app)) + "启动")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: 0)
                if job.state.isActive {
                    if isKilling {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("终止", role: .destructive) { onKill() }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.bordered)
                    }
                }
            }

            if let checkedAt = job.checkedAt {
                Text("状态更新于 " + checkedAt.formatted(.relative(presentation: .named).locale(.app)))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else {
                Text("尚未查询过状态")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 3)
    }

    private var stateText: String {
        if job.state == .finished, let code = job.exitCode {
            return code == 0 ? "已结束 · 成功" : "已结束 · 退出码 \(code)"
        }
        return job.state.displayName
    }

    private var icon: String {
        switch job.state {
        case .running: return "circle.dotted"
        case .finished: return job.didFail ? "xmark.circle.fill" : "checkmark.circle.fill"
        case .zombie, .unknown: return "questionmark.circle"
        case .gone: return "trash.circle"
        }
    }

    private var tint: Color {
        switch job.state {
        case .running: return .blue
        case .finished: return job.didFail ? .red : .green
        case .zombie, .unknown: return .caution
        case .gone: return .secondary
        }
    }
}
