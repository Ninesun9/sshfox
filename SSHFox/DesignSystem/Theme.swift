import SwiftUI

extension TaskStatus {
    var color: Color {
        switch self {
        case .running: return .blue
        case .waitingApproval: return .orange
        case .completed: return .green
        case .failed: return .red
        case .paused: return .gray
        }
    }
}

extension RiskLevel {
    var color: Color {
        switch self {
        case .low: return .green
        case .medium: return .orange
        case .high: return .red
        }
    }
}

/// 状态徽章:颜色 + 文字,颜色不作为唯一状态表达。
struct StatusBadge: View {
    let status: TaskStatus

    var body: some View {
        Label(status.displayName, systemImage: icon)
            .font(.caption.weight(.medium))
            .foregroundStyle(status.color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(status.color.opacity(0.12), in: Capsule())
    }

    private var icon: String {
        switch status {
        case .running: return "arrow.triangle.2.circlepath"
        case .waitingApproval: return "hand.raised"
        case .completed: return "checkmark.circle"
        case .failed: return "xmark.circle"
        case .paused: return "pause.circle"
        }
    }
}
