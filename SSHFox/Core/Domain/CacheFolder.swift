import Foundation

/// 每台服务器上的「缓存文件夹」:服务器之间收发文件的落脚点。
///
/// 「发送到另一台服务器」默认就放这里;文件页与 Mac 右侧面板可以直接打开它、拖进拖出。
/// **AI 不会自动读它**:文件工具只认工作区(硬约束 3)。要让 AI 用某个文件,
/// 用对话附件(传进工作区)或把它挪进工作区。
///
/// 它总是可用,不需要开关:只有用户自己打开或往里发文件时才在服务器上建出来(0700)。
/// 设置里存的是位置,留空用默认位置。
enum CacheFolder {
    /// 默认位置。放在家目录下一个专用目录里,不放 `~/.sshfox`(那是 App 自己的数据目录)。
    static let defaultPath = "~/sshfox-cache"
    /// 建目录用的权限:只有自己可读写。多人共用的服务器上,
    /// 默认 umask 建出来的 0755 会让别人读到你在服务器之间搬运的日志和备份。
    static let directoryPermissions: UInt32 = 0o700

    /// 不能直接当缓存文件夹的系统目录。它们的**子目录**可以(比如 `/srv/team`)。
    /// 缓存文件夹里可以在 App 里删文件,根设成 `/etc` 这种地方,一次手滑就是事故。
    static let systemDirectories: Set<String> = [
        "/bin", "/boot", "/dev", "/etc", "/home", "/lib", "/lib64", "/mnt", "/media", "/opt",
        "/private", "/proc", "/root", "/run", "/sbin", "/srv", "/sys", "/tmp", "/usr", "/var",
        "/Users", "/Library", "/System", "/Applications", "/Volumes",
    ]

    /// 主机设置里存的值 → 实际位置。nil、空串或存了非法值都用默认位置。
    static func effectivePath(_ stored: String?) -> String {
        let trimmed = (stored ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultPath }
        return validate(trimmed) ?? defaultPath
    }

    /// 校验并规范化用户填的路径。不合格返回 nil。
    ///
    /// - 必须是绝对路径或 `~/` 开头(相对路径相对谁?说不清就不收)
    /// - 不能含 `..` / `.`、不能是 `/`、`~` 本身或系统目录本身
    /// - 不能落在敏感目录里(`~/.ssh` 之类),任何一段都不能是 `.sshfox` / `.git`
    static func validate(_ raw: String) -> String? {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        guard path.hasPrefix("/") || path.hasPrefix("~/") else { return nil }

        let components = path.split(separator: "/").map(String.init)
        guard !components.contains(".."), !components.contains(".") else { return nil }
        // `/`、`~`、`~/` 都会落到这里:至少要有一层「自己的」目录。
        let ownComponents = path.hasPrefix("~/") ? components.dropFirst() : components[...]
        guard !ownComponents.isEmpty else { return nil }
        guard !systemDirectories.contains(path) else { return nil }
        guard !ownComponents.contains(where: PathGuard.writeProtectedDirectories.contains) else { return nil }
        guard !PathGuard.isSensitivePath(path) else { return nil }
        return path
    }

    /// 「发送到另一台服务器」的候选:除自己以外的全部服务器,按名字排。
    static func sendTargets(from hosts: [SSHHost], excluding hostID: UUID) -> [SSHHost] {
        hosts
            .filter { $0.id != hostID }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// SFTP 不认识 `~`。OpenSSH 的 sftp-server 以家目录为当前目录,所以相对路径即可。
    static func sftpPath(_ path: String) -> String {
        if path == "~" { return "." }
        if path.hasPrefix("~/") { return String(path.dropFirst(2)) }
        return path
    }
}

extension SSHHost {
    /// 这台服务器的缓存文件夹位置(`~/…` 或绝对路径)。
    /// 存储字段沿用 `sharedFolderPath`(JSON 键不能改,硬约束 2);
    /// 早先开启过「公共文件夹」的用户,原来的目录就是现在的缓存文件夹,里面的文件不丢。
    var cacheFolder: String { CacheFolder.effectivePath(sharedFolderPath) }
}
