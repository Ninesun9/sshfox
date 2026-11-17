import Foundation

/// 每台服务器上的「公共文件夹」:文件管理里上传的东西可以放这里,
/// 这台服务器上的**所有任务**都能用 `@shared/…` 访问它。
///
/// 解决的问题:任务各自绑在一个工作区上,文件工具出不了工作区。
/// 用户想把一张截图、一份日志交给 AI,或者让任务 A 产出的东西给任务 B 用,
/// 原来只能找一个工作区塞进去。公共文件夹就是那个约定好的中转站。
///
/// **默认关闭**,由用户在主机设置里逐台开启:它把 AI 能自动读到的范围扩大到工作区之外,
/// 这个决定只有用户能做(同 `syncTasksToServer` 的思路)。
///
/// 安全上它和工作区同等对待:同样走 `PathGuard` 的 realpath、敏感文件、写保护,
/// 写入同样要用户批准。根目录不能是 `/`、整个家目录或它们的上层——那等于把沙盒拆了。
/// 词法规则在这里(`validate`,保存设置时就拦),家目录相关的规则要等远端
/// realpath 之后才能判断(`isAcceptableCanonicalRoot`,每次工具调用都查)。
enum SharedFolder {
    /// 开启时预填的位置。放在家目录下一个专用目录里,而不是 `~/.sshfox`:
    /// 那是 App 自己的数据目录(Job、任务同步都在里面),写保护规则不允许模型改它;
    /// 公共文件夹恰恰要可写。
    static let defaultPath = "~/sshfox-shared"
    /// 模型在文件工具里引用公共文件夹的前缀。
    static let pathPrefix = "@shared"
    /// 第一次打开时建目录用的权限:只有自己可读写。多人共用的服务器上,
    /// 默认 umask 建出来的 0755 会让别人读到你传给 AI 的日志和截图。
    static let directoryPermissions: UInt32 = 0o700

    /// 「这台设备只取不放」:开启后在本机上只能从公共文件夹下载 / 拖出,
    /// 不能上传、拖入、建目录、改名、删除,对话附件也不可用。按设备存(UserDefaults),
    /// 不进备份、不随主机走——同一台服务器,手机上可以往里放,这台 Mac 只取。
    /// 只约束人在 UI 上的操作;AI 写入公共文件夹仍然逐次走审批(硬约束 4)。
    static let readOnlyDefaultsKey = "sharedFolder.readOnlyOnThisDevice"
    static var isReadOnlyOnThisDevice: Bool {
        UserDefaults.standard.bool(forKey: readOnlyDefaultsKey)
    }
    /// 「发送到另一台服务器」的候选:排除自己,只要开了公共文件夹的,按名字排。
    static func sendTargets(from hosts: [SSHHost], excluding hostID: UUID) -> [SSHHost] {
        hosts
            .filter { $0.id != hostID && $0.sharedFolder != nil }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    static let readOnlyNotice = "这台设备设置为公共文件夹「只取不放」,不能往里上传或修改。可以在右侧公共文件夹面板的菜单里关掉。"

    /// 不能直接当公共文件夹的系统目录。它们的**子目录**可以(比如 `/srv/team`),
    /// 本身不行:整个 `/etc`、`/home` 被 AI 自动读取,和拆掉沙盒没有区别。
    static let systemDirectories: Set<String> = [
        "/bin", "/boot", "/dev", "/etc", "/home", "/lib", "/lib64", "/mnt", "/media", "/opt",
        "/private", "/proc", "/root", "/run", "/sbin", "/srv", "/sys", "/tmp", "/usr", "/var",
        "/Users", "/Library", "/System", "/Applications", "/Volumes",
    ]

    /// 主机设置里存的值 → 实际生效的根。nil 或空串都表示关闭;存了非法值也当关闭。
    static func effectivePath(_ stored: String?) -> String? {
        guard let stored else { return nil }
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return validate(trimmed)
    }

    /// 校验并规范化用户填的路径。不合格返回 nil。
    ///
    /// - 必须是绝对路径或 `~/` 开头(相对路径相对谁?说不清就不收)
    /// - 不能含 `..` / `.`、不能是 `/`、`~` 本身或系统目录本身
    /// - 不能落在敏感目录里(`~/.ssh` 之类)
    /// - 任何一段都不能是 `.sshfox` / `.git`:`PathGuard` 的写保护只看根**以下**的部分,
    ///   根本身设在 `~/.sshfox` 里,模型就能改到 Job 的退出码文件和任务同步记录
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

    /// 远端 realpath 之后的根是否可用。`home` 是远端 `realpath "$HOME"` 的结果。
    ///
    /// 词法校验挡不住这几种:`/home/dev`(就是家目录,只是写成了绝对路径)、
    /// `~/link`(一个指向 `/` 或家目录的符号链接)、`/data`(恰好是家目录的上层)。
    /// 所以每次解析都拿真实路径再判一次。
    static func isAcceptableCanonicalRoot(_ root: String, home: String) -> Bool {
        guard root.hasPrefix("/"), root != "/" else { return false }
        if !home.isEmpty, home != "/" {
            if root == home || home.hasPrefix(root + "/") { return false }
        }
        guard !systemDirectories.contains(root) else { return false }
        let components = root.split(separator: "/").map(String.init)
        guard !components.contains(where: PathGuard.writeProtectedDirectories.contains) else { return false }
        return !PathGuard.isSensitivePath(root)
    }

    /// SFTP 不认识 `~`。OpenSSH 的 sftp-server 以家目录为当前目录,所以相对路径即可。
    static func sftpPath(_ path: String) -> String {
        if path == "~" { return "." }
        if path.hasPrefix("~/") { return String(path.dropFirst(2)) }
        return path
    }
}

extension SSHHost {
    /// 这台服务器实际生效的公共文件夹,nil 表示关闭。
    var sharedFolder: String? { SharedFolder.effectivePath(sharedFolderPath) }
}
