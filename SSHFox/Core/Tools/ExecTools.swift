import Foundation

enum ExecTools {
    static let maxResultChars = 8_000

    static func runCommand(args: [String: Any], context: ToolContext) async throws -> String {
        guard let command = args["command"] as? String, !command.isEmpty else {
            throw ToolError.badArguments("run_command 需要 command")
        }
        let cwd = try await context.pathGuard.resolveCanonical(
            args["cwd"] as? String, ssh: context.ssh
        )
        let result = try await context.ssh.run(command, cwd: cwd, timeout: 120)
        var output = result.output
        if output.count > maxResultChars {
            output = String(output.prefix(maxResultChars)) + "\n…[输出已截断]"
        }
        return "exit code: \(result.exitCode)\n\(output)"
    }

    static func gitStatus(context: ToolContext) async throws -> String {
        let root = context.workspaceRoot
        let result = try await context.ssh.run(
            "git -C \(shellQuoted(root)) status --porcelain=v1 -b | head -c 4000"
        )
        guard result.succeeded else {
            return "git status 失败(该目录可能不是 git 仓库):\(result.output)"
        }
        return result.output.isEmpty ? "工作区干净,没有未提交变更。" : result.output
    }

    static func gitDiff(args: [String: Any], context: ToolContext) async throws -> String {
        let root = context.workspaceRoot
        var cmd = "git -C \(shellQuoted(root)) diff --no-color"
        if let path = args["path"] as? String, !path.isEmpty {
            let resolved = try await context.pathGuard.resolveCanonical(path, ssh: context.ssh)
            cmd += " -- \(shellQuoted(resolved))"
        }
        cmd += " | head -c 60000"
        let result = try await context.ssh.run(cmd)
        guard result.succeeded else {
            return "git diff 失败:\(result.output)"
        }
        return result.output.isEmpty ? "没有未提交的变更。" : result.output
    }
}
