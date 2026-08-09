import Foundation

enum PathGuardError: LocalizedError {
    case escapesWorkspace(String)
    case sensitiveFile(String)
    case cannotResolve(String)

    var errorDescription: String? {
        switch self {
        case .escapesWorkspace(let path):
            return "路径越出工作区范围,已拒绝:\(path)"
        case .sensitiveFile(let path):
            return "该文件属于敏感文件,默认拒绝访问:\(path)"
        case .cannotResolve(let path):
            return "无法解析远端路径(路径可能不存在):\(path)"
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
    static let grepExcludeDirectories: [String] = [
        ".git", "node_modules", ".ssh", ".aws",
    ]

    /// 传给 grep 的 `--exclude` 通配(与 `sensitivePatterns` 语义对齐)。
    static let grepExcludeGlobs: [String] = [
        ".env", ".env.*", "*.pem", "*.key", "id_rsa*", "id_ed25519*",
    ]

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

    /// 在远端解析符号链接后的真实路径并再次校验边界。
    ///
    /// 词法检查只能阻止 `..`，无法阻止工作区内指向外部的符号链接。
    /// 文件工具、cwd 与 git 路径必须使用此入口。
    func resolveCanonical(_ rawPath: String?, ssh: SSHService) async throws -> String {
        let lexical = try resolve(rawPath)
        let lexicalRoot = try resolve(nil)

        let rootResult = try await ssh.run(
            "realpath \(shellQuoted(lexicalRoot))", cwd: nil, timeout: 15
        )
        guard rootResult.succeeded else {
            throw PathGuardError.cannotResolve(lexicalRoot)
        }
        let canonicalRoot = rootResult.output.trimmingCharacters(in: .whitespacesAndNewlines)

        let targetResult = try await ssh.run(
            "realpath \(shellQuoted(lexical))", cwd: nil, timeout: 15
        )
        guard targetResult.succeeded else {
            throw PathGuardError.cannotResolve(lexical)
        }
        let canonicalTarget = targetResult.output.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !canonicalRoot.isEmpty, !canonicalTarget.isEmpty,
              canonicalTarget == canonicalRoot || canonicalTarget.hasPrefix(canonicalRoot + "/")
        else {
            throw PathGuardError.escapesWorkspace(canonicalTarget.isEmpty ? lexical : canonicalTarget)
        }

        if Self.isSensitivePath(canonicalTarget) {
            throw PathGuardError.sensitiveFile(canonicalTarget)
        }
        return canonicalTarget
    }
}
