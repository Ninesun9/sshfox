import Foundation

enum FileTools {
    static let maxFileBytes = 200_000
    static let maxResultChars = 20_000

    /// 用 base64 读取远程文件,避免任何转义与编码问题。
    static func readFile(args: [String: Any], context: ToolContext) async throws -> String {
        let path = try await context.pathGuard.resolveCanonical(
            args["path"] as? String, ssh: context.ssh
        )

        let sizeResult = try await context.ssh.run("wc -c < \(shellQuoted(path))")
        guard sizeResult.succeeded else {
            return "无法读取文件(可能不存在):\(sizeResult.output)"
        }
        let size = Int(sizeResult.output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        guard size <= maxFileBytes else {
            return "文件过大(\(size) 字节,上限 \(maxFileBytes)),请改用 search_files 或读取局部内容。"
        }

        let result = try await context.ssh.run("base64 < \(shellQuoted(path))")
        guard result.succeeded else {
            return "读取失败:\(result.output)"
        }
        let b64 = result.output.replacingOccurrences(of: "\n", with: "")
        guard let data = Data(base64Encoded: b64), let text = String(data: data, encoding: .utf8) else {
            return "该文件不是 UTF-8 文本(可能是二进制文件),默认不发送给模型。"
        }
        return text
    }

    static func listDirectory(args: [String: Any], context: ToolContext) async throws -> String {
        let path = try await context.pathGuard.resolveCanonical(
            args["path"] as? String, ssh: context.ssh
        )
        let result = try await context.ssh.run("ls -1Ap \(shellQuoted(path)) | head -300")
        guard result.succeeded else {
            return "无法列出目录:\(result.output)"
        }
        return result.output.isEmpty ? "(空目录)" : result.output
    }

    static func searchFiles(args: [String: Any], context: ToolContext) async throws -> String {
        guard let query = args["query"] as? String, !query.isEmpty else {
            throw ToolError.badArguments("search_files 需要 query")
        }
        let path = try await context.pathGuard.resolveCanonical(
            args["path"] as? String, ssh: context.ssh
        )
        // 排除敏感目录/文件名,避免只读工具自动放行时把 .env / 密钥扫进模型上下文。
        // 远端 exclude 之后仍在本地再滤一遍,防止 symlink 换名等漏网。
        let cmd = "grep -rIn \(PathGuard.grepExcludeArguments) -m 5 -e \(shellQuoted(query)) \(shellQuoted(path)) | head -c \(maxResultChars)"
        let result = try await context.ssh.run(cmd, cwd: nil, timeout: 60)
        let filtered = PathGuard.filterGrepOutput(result.output)
        if filtered.isEmpty {
            return "没有找到匹配「\(query)」的内容。"
        }
        return filtered
    }
}
