import Foundation

enum PathGuardError: LocalizedError {
    case escapesWorkspace(String)
    case sensitiveFile(String)
    case cannotResolve(String)
    case notAFilePath(String)
    case invalidWorkspaceRoot(String)
    case writeProtected(String)

    var errorDescription: String? {
        switch self {
        case .escapesWorkspace(let path):
            return "路径越出工作区范围,已拒绝:\(path)"
        case .sensitiveFile(let path):
            return "该文件属于敏感文件,默认拒绝访问:\(path)"
        case .cannotResolve(let path):
            return "无法解析远端路径(路径可能不存在):\(path)"
        case .notAFilePath(let path):
            return "这不是一个可创建的文件路径:\(path)"
        case .invalidWorkspaceRoot(let root):
            return "工作区根目录「\(root)」不可用于文件工具。"
                + "请在「工作区」里重新选择一个具体的项目目录(不能选整个根目录 /)。"
        case .writeProtected(let path):
            return "写入类工具不允许修改 .git 或 .sshfox 下的内容:\(path)。"
                + "改动 git 配置或钩子可以让之后的 git 命令执行任意代码;"
                + "确有需要请用 run_command(需要用户批准)。"
        }
    }
}

/// 工作区路径沙盒:所有文件工具的路径必须经过这里。
struct PathGuard {
    let workspaceRoot: String

    /// 默认敏感文件规则(与产品文档一致)。
    static let sensitivePatterns: [(String) -> Bool] = [
        { $0 == ".env" || $0.hasPrefix(".env.") },
        { $0.hasSuffix(".pem") },
        { $0.hasSuffix(".key") },
        { $0.hasPrefix("id_rsa") },
        { $0.hasPrefix("id_ed25519") },
    ]
    static let sensitiveDirectories: Set<String> = [".ssh", ".aws"]

    /// 传给 grep 的 `--exclude-dir`(与 `sensitiveDirectories` 同步,外加常见噪音目录)。
    /// `.sshfox` 是本 App 自己在工作区里放备份的地方,搜到它只会得到旧版本的重复命中。
    static let grepExcludeDirectories: [String] = [
        ".git", "node_modules", ".ssh", ".aws", ".sshfox",
    ]

    /// 传给 grep 的 `--exclude` 通配(与 `sensitivePatterns` 语义对齐)。
    static let grepExcludeGlobs: [String] = [
        ".env", ".env.*", "*.pem", "*.key", "id_rsa*", "id_ed25519*",
    ]

    /// 写入类工具(`apply_patch` / `create_file`)不允许触碰的目录。
    ///
    /// 这不是隐私问题,是**代码执行**问题:`.git/config` 里加一行 `core.fsmonitor = <命令>`,
    /// 或者往 `.git/hooks/` 放一个脚本,之后自动放行的 `git_status` / `git_diff`
    /// 每次都会执行它——一次看起来无害的「修改 .git/config(1 处变更)」审批,
    /// 换来的是此后不经审批的任意命令。根目录下新建一个名为 `.git` 的**文件**
    /// (`gitdir: /别处`)同样能把 git 指向一份恶意配置。
    /// `.sshfox` 是本 App 的备份目录,模型没有理由改它。
    static let writeProtectedDirectories: Set<String> = [".git", ".sshfox"]

    /// `path` 相对于 `root` 的部分是否落进写保护目录(含它们本身)。
    /// 只看相对部分:工作区根本身的路径里有什么不归这里管。
    static func isWriteProtected(_ path: String, root: String) -> Bool {
        let base = root.hasSuffix("/") ? String(root.dropLast()) : root
        let relative = path == base ? "" : (path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : path)
        return relative.split(separator: "/").contains { writeProtectedDirectories.contains(String($0)) }
    }

    /// 路径(任意形式)是否命中敏感文件/目录规则。
    /// 供 `read_file` 边界与 `search_files` 结果二次过滤共用,避免 grep 扫到 .env 内容。
    static func isSensitivePath(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        for component in components where sensitiveDirectories.contains(component) {
            return true
        }
        if let filename = components.last {
            for matches in sensitivePatterns where matches(filename) {
                return true
            }
        }
        return false
    }

    /// 从 `grep -n` 输出行里取出文件路径部分(`path:line:content` / `path:line`)。
    /// Windows 盘符路径不在本产品范围内;路径中的冒号按「最后一个像行号的字段」之前切。
    static func filePathFromGrepLine(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // grep -n 格式: file:line:content。行号是连续数字字段。
        let parts = trimmed.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return String(trimmed) }
        // path 可能含冒号的极少见;标准 unix 下第一段即路径。
        return String(parts[0])
    }

    /// 过滤 grep 输出:丢掉命中敏感路径的行。
    static func filterGrepOutput(_ output: String) -> String {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        let kept = lines.filter { line in
            let text = String(line)
            guard let path = filePathFromGrepLine(text) else { return true }
            return !isSensitivePath(path)
        }
        return kept.map(String.init).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 拼出 grep 的 exclude 参数片段(已 shell 安全拼接,不含用户输入)。
    static var grepExcludeArguments: String {
        let dirs = grepExcludeDirectories
            .map { "--exclude-dir=\($0)" }
            .joined(separator: " ")
        let files = grepExcludeGlobs
            .map { "--exclude=\($0)" }
            .joined(separator: " ")
        return "\(dirs) \(files)"
    }

    /// 归一化并校验路径。相对路径基于 workspace root 解析;拒绝 `..` 越界与敏感文件。
    func resolve(_ rawPath: String?) throws -> String {
        let root = workspaceRoot.hasSuffix("/") ? String(workspaceRoot.dropLast()) : workspaceRoot
        var path = (rawPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if path.isEmpty || path == "." {
            return root
        }
        if !path.hasPrefix("/") {
            path = root + "/" + path
        }

        // 词法解析 ".." 与 "."
        var resolved: [String] = []
        for component in path.split(separator: "/") {
            switch component {
            case ".": continue
            case "..":
                if resolved.isEmpty { throw PathGuardError.escapesWorkspace(path) }
                resolved.removeLast()
            default:
                resolved.append(String(component))
            }
        }
        let normalized = "/" + resolved.joined(separator: "/")

        guard normalized == root || normalized.hasPrefix(root + "/") else {
            throw PathGuardError.escapesWorkspace(normalized)
        }

        // 敏感文件与目录检查
        if Self.isSensitivePath(normalized) {
            throw PathGuardError.sensitiveFile(normalized)
        }
        return normalized
    }

    /// 解析失败时远端回填的哨兵。用哨兵而不是退出码,是为了把「根解析失败」
    /// 和「目标解析失败」在**一次**往返里区分开。
    ///
    /// ⚠️ 两个平台的 `realpath` 对**不存在的路径**行为不同,已在真机上验证:
    /// - BSD(macOS):直接失败 → 回哨兵
    /// - GNU(Linux):最后一段不存在时仍成功,把它原样接在已解析的前缀后面
    ///
    /// 这不影响安全性——GNU 依然会解析前缀里的符号链接
    /// (`工作区/link/ghost` 在 link→/etc 时得到 `/etc/ghost`),
    /// 所以下面的前缀比对照样拦得住越界。差别只在于「不存在」这件事
    /// 是在这里报出来,还是留到后续的读/写命令报出来。
    /// 需要明确区分的地方(如 `create_file` 的父目录)要自己显式检查,别依赖这个差异。
    static let unresolvedMarker = "__SSHFOX_UNRESOLVED__"

    /// 组装一次性解析根与目标的命令(纯字符串,便于单测)。
    ///
    /// 蜂窝网下每次往返都是几百毫秒,而 `resolveCanonical` 是所有文件工具的必经之路。
    /// 原本这里发两条 `realpath`,`read_file` 一次就要 4 次往返。合并成一条之后是 2 次。
    /// 目标就是根时只解析一次(`list_directory` 不带 path、`run_command` 不带 cwd 都会走到)。
    static func canonicalizeCommand(root: String, target: String) -> String {
        let resolveRoot = "realpath \(shellQuoted(root)) 2>/dev/null || echo \(unresolvedMarker)"
        guard target != root else { return resolveRoot }
        return "{ \(resolveRoot); "
            + "realpath \(shellQuoted(target)) 2>/dev/null || echo \(unresolvedMarker); }"
    }

    /// 在远端解析符号链接后的真实路径并再次校验边界。
    ///
    /// 词法检查只能阻止 `..`，无法阻止工作区内指向外部的符号链接。
    /// 文件工具、cwd 与 git 路径必须使用此入口。
    /// `forWriting` 为真时(`apply_patch`)额外拒绝 `.git` / `.sshfox` 内的路径,
    /// 词法与 canonical 两层都查:符号链接可以把一个普通名字指进 `.git`。
    func resolveCanonical(
        _ rawPath: String?, ssh: SSHService, forWriting: Bool = false
    ) async throws -> String {
        let lexical = try resolve(rawPath)
        let lexicalRoot = try resolve(nil)
        if forWriting, Self.isWriteProtected(lexical, root: lexicalRoot) {
            throw PathGuardError.writeProtected(lexical)
        }
        guard !lexicalRoot.isEmpty else {
            // workspaceRoot == "/" 时去掉尾斜杠会得到空串,realpath '' 必然失败。
            // 与其让每个文件工具报「路径不存在」,不如在这里说清楚原因。
            throw PathGuardError.invalidWorkspaceRoot(workspaceRoot)
        }

        let result = try await ssh.run(
            Self.canonicalizeCommand(root: lexicalRoot, target: lexical), cwd: nil, timeout: 15
        )
        let lines = result.output
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let canonicalRoot: String
        let canonicalTarget: String
        if lexical == lexicalRoot {
            guard lines.count == 1 else { throw PathGuardError.cannotResolve(lexicalRoot) }
            canonicalRoot = lines[0]
            canonicalTarget = lines[0]
        } else {
            guard lines.count == 2 else { throw PathGuardError.cannotResolve(lexical) }
            canonicalRoot = lines[0]
            canonicalTarget = lines[1]
        }

        guard canonicalRoot != Self.unresolvedMarker, !canonicalRoot.isEmpty else {
            throw PathGuardError.cannotResolve(lexicalRoot)
        }
        guard canonicalTarget != Self.unresolvedMarker, !canonicalTarget.isEmpty else {
            throw PathGuardError.cannotResolve(lexical)
        }

        guard canonicalTarget == canonicalRoot || canonicalTarget.hasPrefix(canonicalRoot + "/")
        else {
            throw PathGuardError.escapesWorkspace(canonicalTarget)
        }

        if Self.isSensitivePath(canonicalTarget) {
            throw PathGuardError.sensitiveFile(canonicalTarget)
        }
        if forWriting, Self.isWriteProtected(canonicalTarget, root: canonicalRoot) {
            throw PathGuardError.writeProtected(canonicalTarget)
        }
        return canonicalTarget
    }

    /// 解析一个**尚不存在**的路径(供 `create_file` 使用)。
    ///
    /// `realpath` 对不存在的路径会失败,所以这里改为:校验父目录的真实路径在工作区内,
    /// 再把文件名拼回去。父目录必须已经存在——这是刻意的:
    /// 让边界校验只依赖「一个确实存在、能被 realpath 证实的目录」,
    /// 而不是去推断一串还不存在的路径段。需要建目录时由用户批准 `mkdir -p`。
    ///
    /// 它只服务于写入(`create_file`),所以总是带写保护:父目录走 `forWriting`,
    /// 文件名本身也不能是 `.git`(根目录下的 `.git` 文件能把 git 指向别处的配置)。
    func resolveCanonicalForNewFile(_ rawPath: String?, ssh: SSHService) async throws -> String {
        let lexical = try resolve(rawPath)
        let lexicalRoot = try resolve(nil)
        guard lexical != lexicalRoot else {
            throw PathGuardError.notAFilePath(lexical)
        }
        if Self.isWriteProtected(lexical, root: lexicalRoot) {
            throw PathGuardError.writeProtected(lexical)
        }

        let parent = (lexical as NSString).deletingLastPathComponent
        let filename = (lexical as NSString).lastPathComponent
        guard !filename.isEmpty, filename != "/" else {
            throw PathGuardError.notAFilePath(lexical)
        }

        // 父目录走完整的 canonical 校验(含符号链接与敏感目录)。
        let canonicalParent = try await resolveCanonical(parent, ssh: ssh, forWriting: true)
        let target = canonicalParent.hasSuffix("/")
            ? canonicalParent + filename
            : canonicalParent + "/" + filename
        if Self.writeProtectedDirectories.contains(filename) {
            throw PathGuardError.writeProtected(target)
        }

        if Self.isSensitivePath(target) {
            throw PathGuardError.sensitiveFile(target)
        }
        return target
    }
}
