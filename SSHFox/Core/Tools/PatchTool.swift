import Foundation

/// 结构化 Patch:old_string → new_string 精确替换。
/// 读回 → 本地替换 → base64 上传,避免 SFTP 依赖与 heredoc 转义问题。
enum PatchTool {
    static let maxPatchFileBytes = 262_144  // 256 KB

    static func applyPatch(args: [String: Any], context: ToolContext) async throws -> String {
        guard let rawPath = args["path"] as? String,
              let rawEdits = args["edits"] as? [[String: Any]], !rawEdits.isEmpty
        else {
            throw ToolError.badArguments("apply_patch 需要 path 与非空 edits")
        }
        let path = try await context.pathGuard.resolveCanonical(rawPath, ssh: context.ssh)

        // 1. 读取当前内容
        let sizeResult = try await context.ssh.run("wc -c < \(shellQuoted(path))")
        guard sizeResult.succeeded else {
            return "目标文件不存在或不可读:\(sizeResult.output)"
        }
        let size = Int(sizeResult.output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        guard size <= maxPatchFileBytes else {
            return "文件过大(\(size) 字节),V0.1 的 apply_patch 上限为 \(maxPatchFileBytes) 字节。"
        }

        let readResult = try await context.ssh.run("base64 < \(shellQuoted(path))")
        guard readResult.succeeded,
              let data = Data(base64Encoded: readResult.output.replacingOccurrences(of: "\n", with: "")),
              var content = String(data: data, encoding: .utf8)
        else {
            return "无法把目标文件按 UTF-8 文本读取,已拒绝修改。"
        }

        // 2. 逐条应用 edit,old_string 必须唯一
        for (index, edit) in rawEdits.enumerated() {
            guard let oldString = edit["old_string"] as? String,
                  let newString = edit["new_string"] as? String, !oldString.isEmpty
            else {
                throw ToolError.badArguments("edits[\(index)] 缺少 old_string/new_string")
            }
            let occurrences = content.components(separatedBy: oldString).count - 1
            if occurrences == 0 {
                return "edits[\(index)] 的 old_string 在文件中不存在,文件可能已变化。请先 read_file 重新确认内容。"
            }
            if occurrences > 1 {
                return "edits[\(index)] 的 old_string 出现了 \(occurrences) 次,不唯一。请提供更长的上下文。"
            }
            content = content.replacingOccurrences(of: oldString, with: newString)
        }

        // 3. 备份原文件
        let backupDir = "/tmp/sshfox-backups"
        let backupPath = "\(backupDir)/\(UUID().uuidString)-\(URL(fileURLWithPath: path).lastPathComponent)"
        _ = try await context.ssh.run("mkdir -p \(shellQuoted(backupDir)) && cp -p \(shellQuoted(path)) \(shellQuoted(backupPath))")

        // 4. 分块 base64 上传新内容(兼容 GNU/BSD base64)
        let newBytes = Data(content.utf8)
        do {
            try await upload(data: newBytes, to: path, context: context)
        } catch {
            return "写入失败:\(error.localizedDescription)\n原文件备份在 \(backupPath)"
        }

        // 5. 返回该文件的 diff
        let diff = try await ExecTools.gitDiff(args: ["path": path], context: context)
        return "修改成功,备份:\(backupPath)\n\n\(diff)"
    }

    // MARK: - 分块上传

    /// 单条命令携带的 base64 上限。
    ///
    /// 整个文件的 base64 曾经作为一个 shell 变量塞进单条命令,
    /// 256 KB 文件会产生约 350 KB 的命令行,已经逼近部分系统的 ARG_MAX,
    /// 且远端 shell 对单行长度也有实现相关的限制。改为分块追加写入临时文件。
    static let uploadChunkChars = 48_000

    enum UploadError: LocalizedError {
        case step(String, String)
        case sizeMismatch(expected: Int, actual: Int)

        var errorDescription: String? {
            switch self {
            case .step(let stage, let detail):
                return "\(stage)失败:\(detail.prefix(200))"
            case .sizeMismatch(let expected, let actual):
                return "上传校验不通过(期望 \(expected) 字节,实际 \(actual) 字节),已放弃写入。"
            }
        }
    }

    /// 分块把数据写到远端 path。
    ///
    /// 流程:分块追加 base64 → 解码到临时文件 → 校验字节数 → `cat` 覆盖目标。
    /// 最后一步用 `cat >` 而不是 `mv`,是为了保留目标文件原有的权限与属主。
    private static func upload(data: Data, to path: String, context: ToolContext) async throws {
        let token = UUID().uuidString
        let b64Path = "/tmp/sshfox-upload-\(token).b64"
        let binPath = "/tmp/sshfox-upload-\(token).bin"
        let b64 = data.base64EncodedString()

        func cleanup() async {
            _ = try? await context.ssh.run(
                "rm -f \(shellQuoted(b64Path)) \(shellQuoted(binPath))", cwd: nil, timeout: 15
            )
        }

        var index = b64.startIndex
        var isFirstChunk = true
        while index < b64.endIndex {
            let end = b64.index(index, offsetBy: uploadChunkChars, limitedBy: b64.endIndex)
                ?? b64.endIndex
            let chunk = String(b64[index..<end])
            index = end

            let redirect = isFirstChunk ? ">" : ">>"
            isFirstChunk = false
            let result = try await context.ssh.run(
                "printf '%s' \(shellQuoted(chunk)) \(redirect) \(shellQuoted(b64Path))",
                cwd: nil, timeout: 60
            )
            guard result.succeeded else {
                await cleanup()
                throw UploadError.step("上传数据块", result.output)
            }
        }

        let decode = "base64 -d < \(shellQuoted(b64Path)) > \(shellQuoted(binPath)) 2>/dev/null"
            + " || base64 -D < \(shellQuoted(b64Path)) > \(shellQuoted(binPath))"
        let decodeResult = try await context.ssh.run(decode, cwd: nil, timeout: 60)
        guard decodeResult.succeeded else {
            await cleanup()
            throw UploadError.step("远端 base64 解码", decodeResult.output)
        }

        let sizeResult = try await context.ssh.run(
            "wc -c < \(shellQuoted(binPath))", cwd: nil, timeout: 30
        )
        let actual = Int(sizeResult.output.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
        guard sizeResult.succeeded, actual == data.count else {
            await cleanup()
            throw UploadError.sizeMismatch(expected: data.count, actual: actual)
        }

        // cat 覆盖而不是 mv:保留目标文件原有权限与属主。
        let commit = try await context.ssh.run(
            "cat \(shellQuoted(binPath)) > \(shellQuoted(path))", cwd: nil, timeout: 60
        )
        await cleanup()
        guard commit.succeeded else {
            throw UploadError.step("写入目标文件", commit.output)
        }
    }
}
