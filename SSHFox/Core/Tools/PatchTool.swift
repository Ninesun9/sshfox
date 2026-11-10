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
        let path = try await context.pathGuard.resolveCanonical(
            rawPath, ssh: context.ssh, forWriting: true
        )

        // 1. 读取当前内容(大小判定与内容读取合并成一次往返)
        var content: String
        switch try await RemoteFile.readText(
            path: path, maxBytes: maxPatchFileBytes, ssh: context.ssh
        ) {
        case .text(let text, _):
            content = text
        case .tooLarge(let size):
            return "文件过大(\(size) 字节),V0.1 的 apply_patch 上限为 \(maxPatchFileBytes) 字节。"
        case .notUTF8:
            return "无法把目标文件按 UTF-8 文本读取,已拒绝修改。"
        case .unreadable(let detail):
            return "目标文件不存在或不可读:\(detail)"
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

        // 3. 备份原文件。备份不成功就不改——回复里写着「备份:xxx」,那就必须真有这份备份。
        let backupPath: String
        do {
            backupPath = try await makeBackup(of: path, context: context)
        } catch let error as BackupError {
            return "\(error.localizedDescription)已放弃修改,文件保持原样。"
        }

        // 4. 分块 base64 上传新内容(兼容 GNU/BSD base64)
        do {
            try await RemoteFile.write(text: content, to: path, ssh: context.ssh)
        } catch {
            return "写入失败:\(error.localizedDescription)\n原文件备份在 \(backupPath)"
        }

        // 5. 返回该文件的 diff。path 已经是 canonical,不要再走一次 resolveCanonical。
        let diff = try await ExecTools.gitDiff(canonicalPath: path, context: context)
        return "修改成功,备份:\(backupPath)\n\n\(diff)"
    }

    // MARK: - 备份

    /// 备份目录。
    ///
    /// 放在工作区内而不是 `/tmp`:`/tmp` 在多用户服务器上是共享的,
    /// 默认 umask 下备份文件对其他用户可读——等于把用户源码摊开。
    /// 另外 `/tmp/sshfox-backups` 这种固定名字可以被其他用户抢先创建成符号链接。
    /// 放进工作区还有个好处:它跟着项目走,用户能看见、能自己清理。
    static let backupDirName = ".sshfox/backups"
    /// 保留的备份份数,超出的按时间从旧到新删除。
    static let maxBackupsKept = 50

    static func backupDirectory(workspaceRoot: String) -> String {
        let root = workspaceRoot.hasSuffix("/") ? String(workspaceRoot.dropLast()) : workspaceRoot
        return "\(root)/\(backupDirName)"
    }

    /// 备份脚本的三种结局哨兵。
    static let backupOK = "__SSHFOX_BACKUP_OK__"
    static let backupSymlinkRefused = "__SSHFOX_BACKUP_SYMLINK__"
    static let backupFailed = "__SSHFOX_BACKUP_FAILED__"

    enum BackupError: LocalizedError {
        case symlink
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .symlink:
                return "工作区里的 .sshfox 或 .sshfox/backups 是符号链接,"
                    + "为防止备份与清理被带到工作区之外,拒绝创建备份。"
                    + "请确认后删除该链接再重试。"
            case .failed(let detail):
                return "无法创建备份(\(detail.prefix(200)))。"
            }
        }
    }

    /// 组装备份命令(纯字符串,便于单测;shell 测试第 12 组守住它在真 shell 上的行为)。
    ///
    /// ⚠️ 必须先拒绝符号链接。仓库里提交一个 `.sshfox/backups -> ~` 的链接,
    /// `mkdir -p` 会把它当成已存在的目录照用,后面的滚动清理就会在**家目录**里
    /// 删掉最新 50 个以外的全部文件——用户只是批准了一次看起来无害的 patch。
    /// `.gitignore` 同理:悬空链接对 `-f` 为假,`printf >` 会顺着链接写到外面去。
    ///
    /// `mkdir -m 700` 保证即使目录是新建的也不对其他用户开放;
    /// 目录里放一个内容为 `*` 的 .gitignore,让备份目录对 git 完全隐身
    /// (连 .gitignore 自己也忽略),否则每次改文件都会在 git status 里多出一堆噪音。
    /// 清理用 ls -t 按时间排序后跳过最新 N 份,只在备份成功之后才做。
    /// `cp -p` 之后必须 `touch`:`-p` 会把源文件的旧 mtime 带过来,
    /// 改一个半年没动过的文件,新备份在 `ls -t` 里就排在最旧的位置,
    /// 备份满 50 份之后会被当场清理掉(shell 测试第 12 组逮到过)。
    static func backupScript(workspaceRoot: String, source: String, backupPath: String) -> String {
        let dir = backupDirectory(workspaceRoot: workspaceRoot)
        let parent = (dir as NSString).deletingLastPathComponent
        let quotedDir = shellQuoted(dir)
        let gitignore = shellQuoted(dir + "/.gitignore")
        return """
        if [ -L \(shellQuoted(parent)) ] || [ -L \(quotedDir) ] || [ -L \(gitignore) ]; then
          echo '\(backupSymlinkRefused)'
        elif mkdir -p -m 700 \(quotedDir) \
          && { [ -f \(gitignore) ] || printf '*\\n' > \(gitignore); } \
          && cp -p \(shellQuoted(source)) \(shellQuoted(backupPath)) \
          && touch \(shellQuoted(backupPath)); then
          echo '\(backupOK)'
          (cd \(quotedDir) && ls -1t 2>/dev/null | grep -v '^\\.gitignore$' | tail -n +\(maxBackupsKept + 1) | while IFS= read -r f; do rm -f -- "$f"; done) 2>/dev/null
        else
          echo '\(backupFailed)'
        fi
        """
    }

    /// 备份一个文件,返回备份路径。备份没有真正落盘时抛 `BackupError`。
    private static func makeBackup(of path: String, context: ToolContext) async throws -> String {
        let dir = backupDirectory(workspaceRoot: context.workspaceRoot)
        let stamp = Int(Date().timeIntervalSince1970)
        let name = "\(stamp)-\(UUID().uuidString.prefix(8))-\(URL(fileURLWithPath: path).lastPathComponent)"
        let backupPath = "\(dir)/\(name)"
        let result = try await context.ssh.run(
            backupScript(workspaceRoot: context.workspaceRoot, source: path, backupPath: backupPath),
            cwd: nil, timeout: 30
        )
        if result.output.contains(backupOK) { return backupPath }
        if result.output.contains(backupSymlinkRefused) { throw BackupError.symlink }
        throw BackupError.failed(
            result.output.replacingOccurrences(of: backupFailed, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

}
