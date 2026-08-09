import SwiftUI

// MARK: - Unified Diff 解析

struct DiffLine: Identifiable {
    enum Kind { case fileHeader, hunkHeader, addition, deletion, context }
    let id = UUID()
    let kind: Kind
    let text: String
}

enum DiffParser {
    static func parse(_ raw: String) -> [DiffLine] {
        raw.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            let text = String(line)
            if text.hasPrefix("diff --git") || text.hasPrefix("+++") || text.hasPrefix("---")
                || text.hasPrefix("index ") || text.hasPrefix("new file") || text.hasPrefix("deleted file") {
                return DiffLine(kind: .fileHeader, text: text)
            }
            if text.hasPrefix("@@") {
                return DiffLine(kind: .hunkHeader, text: text)
            }
            if text.hasPrefix("+") {
                return DiffLine(kind: .addition, text: text)
            }
            if text.hasPrefix("-") {
                return DiffLine(kind: .deletion, text: text)
            }
            return DiffLine(kind: .context, text: text)
        }
    }
}

// MARK: - Diff 查看器(单栏 Unified)

struct DiffView: View {
    let fetch: () async -> String

    @Environment(\.dismiss) private var dismiss
    @State private var lines: [DiffLine] = []
    @State private var loading = true

    var body: some View {
        Group {
            if loading {
                ProgressView("正在获取 Diff…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if lines.isEmpty {
                ContentUnavailableView(
                    "没有未提交的变更",
                    systemImage: "checkmark.seal",
                    description: Text("工作区是干净的。")
                )
            } else {
                ScrollView([.vertical, .horizontal]) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(lines) { line in
                            Text(line.text.isEmpty ? " " : line.text)
                                .font(.caption.monospaced())
                                .foregroundStyle(foreground(for: line.kind))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 1)
                                .background(background(for: line.kind))
                        }
                    }
                    .textSelection(.enabled)
                    .padding(.vertical, 8)
                }
            }
        }
        .navigationTitle("变更审查")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }
            }
        }
        .task {
            let raw = await fetch()
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "没有未提交的变更。" {
                lines = []
            } else {
                lines = DiffParser.parse(raw)
            }
            loading = false
        }
    }

    private func foreground(for kind: DiffLine.Kind) -> Color {
        switch kind {
        case .fileHeader: return .secondary
        case .hunkHeader: return .blue
        case .addition: return .green
        case .deletion: return .red
        case .context: return .primary
        }
    }

    private func background(for kind: DiffLine.Kind) -> Color {
        switch kind {
        case .addition: return .green.opacity(0.1)
        case .deletion: return .red.opacity(0.1)
        case .fileHeader: return Color(.secondarySystemBackground)
        default: return .clear
        }
    }
}
