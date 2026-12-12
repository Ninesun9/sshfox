import SwiftUI
import SwiftTerm

/// 搜索当前 SwiftTerm 回滚区的内存快照，不保存搜索词或终端文字。
struct TerminalSearchView: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var lines: [String] = []
    let terminal: TerminalView

    static func matchingRows(_ lines: [String], query: String) -> [Int] {
        guard !query.isEmpty else { return [] }
        return lines.indices.filter { lines[$0].localizedCaseInsensitiveContains(query) }
    }

    private func refresh() {
        lines = String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self)
            .components(separatedBy: "\n")
    }

    var body: some View {
        let matches = Self.matchingRows(lines, query: query)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("查找终端输出").font(.headline)
                Spacer()
                Button("刷新") { refresh() }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            TextField("输入要查找的文字", text: $query)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .focused($focused)
            Text(query.isEmpty ? "仅查找本机缓冲区。tmux 更早的历史请在会话中查找。" : "匹配 \(matches.count) 行")
                .font(.caption).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(matches, id: \.self) { row in
                        HStack(alignment: .firstTextBaseline) {
                            Text("\(row + 1)").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                if row > 0 { Text(verbatim: lines[row - 1]).foregroundStyle(.secondary) }
                                Text(verbatim: lines[row]).foregroundStyle(Color.accentColor)
                                if row + 1 < lines.count { Text(verbatim: lines[row + 1]).foregroundStyle(.secondary) }
                            }
                        }
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        Divider()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
        .onAppear { refresh(); focused = true }
    }
}
