import SwiftUI
import UniformTypeIdentifiers

/// 「把本机文件拖进来」的统一入口:文件页、Mac 右侧公共文件夹、对话输入栏都走它。
///
/// macOS 上不用 `dropDestination(for: URL.self)`:从访达拖进来时它经常认不出拖的是文件,
/// 表现为没有高亮、松手文件飞回去。这里改用 `onDrop(of: [.fileURL])`,
/// 直接按 `public.file-url` 取出 URL——访达拖文件一定带这个类型。
/// iOS 上保持原来的写法(「文件」App 拖出的是文件表示而不是 file-url)。
extension View {
    func localFileDrop(
        isTargeted: Binding<Bool>? = nil,
        perform: @escaping @MainActor ([URL]) -> Void
    ) -> some View {
        modifier(LocalFileDropModifier(isTargeted: isTargeted, perform: perform))
    }
}

enum PlatformFileDrop {
    /// 从拖放的 provider 里取出本机文件 URL,保持拖入时的顺序,取不出来的跳过。
    static func fileURLs(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            if let url = await fileURL(from: provider) { urls.append(url) }
        }
        return urls
    }

    private static func fileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                switch item {
                case let data as Data: url = URL(dataRepresentation: data, relativeTo: nil)
                case let value as URL: url = value
                case let text as String: url = URL(string: text)
                default: url = nil
                }
                continuation.resume(returning: url?.isFileURL == true ? url : nil)
            }
        }
    }
}

private struct LocalFileDropModifier: ViewModifier {
    let isTargeted: Binding<Bool>?
    let perform: @MainActor ([URL]) -> Void

    func body(content: Content) -> some View {
        #if os(macOS)
        content
            // 空白处也要能接住拖放(列表很短时下面大片是空的)。
            .contentShape(Rectangle())
            .onDrop(of: [.fileURL], isTargeted: isTargeted) { providers in
                guard providers.contains(where: {
                    $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                }) else { return false }
                Task { @MainActor in
                    let urls = await PlatformFileDrop.fileURLs(from: providers)
                    if !urls.isEmpty { perform(urls) }
                }
                return true
            }
        #else
        content
            .dropDestination(for: URL.self) { urls, _ in
                let files = urls.filter(\.isFileURL)
                guard !files.isEmpty else { return false }
                perform(files)
                return true
            } isTargeted: { isTargeted?.wrappedValue = $0 }
        #endif
    }
}
