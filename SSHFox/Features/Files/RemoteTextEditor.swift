import SwiftUI

/// 只读入小型 UTF-8 普通文件。保存时用打开时的原始字节做冲突检查。
struct RemoteTextEditor: View {
    @ObservedObject var model: FileBrowserModel
    let entry: RemoteFileEntry
    @Environment(\.dismiss) private var dismiss
    @State private var original: Data?
    @State private var text = ""
    @State private var error: String?
    @State private var saving = false
    @State private var confirmDiscard = false
    @State private var confirmReload = false
    @State private var generation = 0

    private var dirty: Bool { original.map { !$0.elementsEqual(text.utf8) } ?? false }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 8) {
                Text(entry.path)
                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                if let error {
                    Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                }
                if original != nil {
                    TextEditor(text: $text)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .disabled(saving)
                } else if error == nil {
                    ProgressView("正在读取…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                HStack {
                    Text("UTF-8 · " + RemotePath.formatBytes(UInt64(text.utf8.count)))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if saving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("重新加载") {
                            if dirty { confirmReload = true } else { generation += 1 }
                        }
                    }
                }
            }
            .padding()
            .navigationTitle(entry.name)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        if dirty { confirmDiscard = true } else { dismiss() }
                    }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(!dirty || saving)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 540, minHeight: 420)
        #endif
        .interactiveDismissDisabled(dirty || saving)
        .confirmationDialog("放弃未保存的修改？", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("放弃并关闭", role: .destructive) { dismiss() }
        }
        .confirmationDialog("重新加载会丢弃当前修改。", isPresented: $confirmReload, titleVisibility: .visible) {
            Button("放弃修改并重新加载", role: .destructive) { generation += 1 }
        }
        .task(id: generation) {
            original = nil
            text = ""
            error = nil
            do {
                let data = try await model.browserService().readEditableFile(entry.path)
                try Task.checkCancellation()
                text = try EditableFile.decode(data)
                original = data
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func save() {
        guard !saving, let original else { return }
        saving = true
        error = nil
        let replacement = Data(text.utf8)
        Task {
            defer { saving = false }
            do {
                try await model.browserService().saveEditableFile(
                    entry.path, original: original, replacement: replacement
                )
                self.original = replacement
                await model.refresh(silent: true)
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
