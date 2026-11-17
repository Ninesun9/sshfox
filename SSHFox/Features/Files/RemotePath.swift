import Foundation

/// 文件管理页用到的远端路径计算。纯函数,单测见 `FileBrowserTests`。
enum RemotePath {
    /// 上一级目录。已经在 `/` 时返回 nil。
    static func parent(of path: String) -> String? {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        guard trimmed != "/", trimmed.hasPrefix("/") else { return nil }
        let parent = (trimmed as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    /// 面包屑:`/home/dev` → [`/`, `home`, `dev`] 及各自的完整路径。
    static func breadcrumbs(_ path: String) -> [(name: String, path: String)] {
        guard path.hasPrefix("/") else { return [(path, path)] }
        var result: [(String, String)] = [("/", "/")]
        var current = ""
        for component in path.split(separator: "/") {
            current += "/" + component
            result.append((String(component), current))
        }
        return result
    }

    /// 一路要建的目录:`~/a/b` → [`~/a`, `~/a/b`];`/srv/x` → [`/srv`, `/srv/x`]。
    /// 用来实现 `mkdir -p`,SFTP 的 mkdir 只建一层。
    static func cumulativePrefixes(_ path: String) -> [String] {
        let isHomeRelative = path.hasPrefix("~/")
        let body = isHomeRelative ? String(path.dropFirst(2)) : path
        var current = isHomeRelative ? "~" : ""
        var result: [String] = []
        for component in body.split(separator: "/") {
            current += "/" + component
            result.append(current)
        }
        return result
    }

    /// `path` 是不是 `root` 本身或在它下面(都是 realpath 之后的绝对路径)。
    static func isInside(_ path: String, root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// 同名冲突时「保留两者」用的新名字:`a.txt` → `a (1).txt`,`a (1).txt` 也被占了就 `a (2).txt`。
    static func uniqueName(_ name: String, existing: Set<String>) -> String {
        guard existing.contains(name) else { return name }
        let ext = (name as NSString).pathExtension
        // `.bashrc` 这种以点开头、没有别的点的名字,整体当文件名,不拆扩展名。
        let hasExtension = !ext.isEmpty && !(name.hasPrefix(".") && name.dropFirst().contains(".") == false)
        let stem = hasExtension ? (name as NSString).deletingPathExtension : name
        var index = 1
        while true {
            let candidate = hasExtension ? "\(stem) (\(index)).\(ext)" : "\(stem) (\(index))"
            if !existing.contains(candidate) { return candidate }
            index += 1
        }
    }

    /// 新建 / 重命名时的名字校验。返回错误文案,合法返回 nil。
    static func nameProblem(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "名字不能为空。" }
        if trimmed == "." || trimmed == ".." { return "不能使用这个名字。" }
        if trimmed.contains("/") { return "名字里不能有 /。" }
        if trimmed.contains("\0") { return "名字里有非法字符。" }
        return nil
    }

    static func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
    }
}

extension RemoteFileEntry {
    /// 列表里的图标(SF Symbols)。文件页与 Mac 右侧面板共用。
    var symbolName: String {
        switch kind {
        case .directory: return "folder.fill"
        case .symlink: return "link"
        case .other: return "questionmark.square.dashed"
        case .file:
            switch (name as NSString).pathExtension.lowercased() {
            case "png", "jpg", "jpeg", "gif", "heic", "webp", "svg": return "photo"
            case "zip", "gz", "tgz", "xz", "bz2", "tar", "7z": return "doc.zipper"
            case "log", "txt", "md": return "doc.text"
            case "pdf": return "doc.richtext"
            default: return "doc"
            }
        }
    }
}
