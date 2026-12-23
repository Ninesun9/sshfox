import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// 输入栏左侧的回形针:选文件或照片作为附件。iPhone 与 Mac 共用。
struct ChatAttachmentButton: View {
    @ObservedObject var model: ChatAttachmentModel
    @State private var pickingFiles = false
    @State private var pickingPhotos = false
    @State private var photoSelection: [PhotosPickerItem] = []

    var body: some View {
        Menu {
            Button {
                pickingFiles = true
            } label: {
                Label("选择文件", systemImage: "doc")
            }
            Button {
                pickingPhotos = true
            } label: {
                Label("照片", systemImage: "photo")
            }
        } label: {
            Image(systemName: "paperclip")
                .font(.system(size: 20))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
        } primaryAction: {
            // 传不了(比如工作区不可用)时直接解释,不让人在选完文件之后才知道。
            if let reason = model.unavailableReason {
                model.notice = reason
            } else {
                pickingFiles = true
            }
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("添加附件")
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): model.add(urls: urls)
            case .failure(let error): model.notice = error.localizedDescription
            }
        }
        .photosPicker(isPresented: $pickingPhotos, selection: $photoSelection, maxSelectionCount: 10, matching: .images)
        .onChange(of: photoSelection) { _, selection in
            guard !selection.isEmpty else { return }
            model.add(photos: selection)
            photoSelection = []
        }
        .alert(
            "附件",
            isPresented: .init(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })
        ) {
            Button("好") { model.notice = nil }
        } message: {
            Text(model.notice ?? "")
        }
    }
}

/// 输入框上方的附件条:上传进度、失败重试、移除。
struct ChatAttachmentStrip: View {
    @ObservedObject var model: ChatAttachmentModel

    var body: some View {
        if !model.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.items) { item in
                        chip(item)
                    }
                }
                .padding(.horizontal, 14)
            }
            .padding(.top, 6)
        }
    }

    private func chip(_ item: ChatAttachmentModel.Item) -> some View {
        HStack(spacing: 6) {
            switch item.state {
            case .uploading(let done, let total):
                if let total, total > 0 {
                    ProgressView(value: min(1, Double(done) / Double(total)))
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                } else {
                    ProgressView().controlSize(.small)
                }
            case .ready:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color.caution)
            }
            Text(item.name)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 160)
            if case .failed(let message) = item.state {
                Button("重试") { model.retry(item.id) }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.borderless)
                    .help(message)
            }
            Button {
                model.remove(item.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(item.isUploading ? "取消上传" : "移除附件")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground), in: Capsule())
        .contextMenu {
            if case .failed(let message) = item.state {
                Text(message)
            }
        }
    }
}
