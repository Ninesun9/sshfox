import Foundation

/// 在工作区里创建新文件。
///
/// 为什么需要单独一个工具:`apply_patch` 要求 `old_string` 已存在于文件中,
/// 结构上就无法用来建新文件;而 `PathGuard.resolveCanonical` 依赖远端 `realpath`,
/// 对不存在的路径必然失败。结果是「新加一个源文件 / 新建一个测试」这类最常见的
/// 开发任务只能绕道 `run_command` 里 `cat > file`——而 system prompt 恰恰禁止那么做,
/// 模型会被夹在中间。
///
/// 边界与 `apply_patch` 完全一致:路径必须在工作区内、不能是敏感文件、需要用户批准。
enum CreateFileTool {
    /// 新建文件的内容上限。与 `apply_patch` 一致,没有理由让新建的口子更大。
    static let maxContentBytes = 262_144  // 256 KB

    static func createFile(args: [String: Any], context: ToolContext) async throws -> String {
        guard let rawPath = args["path"] as? String,
              !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw ToolError.badArguments("create_file 需要 path")
        }
        let content = args["content"] as? String ?? ""
        let byteCount = Data(content.utf8).count
        guard byteCount <= maxContentBytes else {
            return "内容过大(\(byteCount) 字节,上限 \(maxContentBytes))。请拆分成多个文件,"
                + "或先建一个较小的骨架再用 apply_patch 补充。"
        }

        // 父目录必须已存在:边界校验只依赖一个能被 realpath 证实的真实目录,
        // 而不是去推断一串还不存在的路径段。
        let path = try await context.pathGuard.resolveCanonicalForNewFile(
            rawPath, ssh: context.ssh
        )

        // 一次往返同时确认两件事:
        //
        // 1. 父目录确实存在。不能只靠上一步的 realpath——GNU 的 realpath 对
        //    「最后一段不存在」是宽容的(会原样接上并返回成功),BSD 的则直接失败。
        //    不显式检查的话,Linux 上父目录不存在会一路走到 `cat >` 才失败,
        //    报出来的是"写入目标文件失败"而不是真正的原因。
        // 2. 目标文件尚不存在。覆盖是 apply_patch 的职责,那条路径会先读回内容、
        //    校验 old_string、并留下备份;走 create_file 覆盖等于绕开这三件事。
        //
        // ⚠️ 必须同时查 `-L`:悬空符号链接(指向一个还不存在的文件)对 `-e` 返回假,
        // 而后面的 `cat > path` 会**顺着链接**写过去。仓库里提交一个
        // `notes.md -> ~/.ssh/authorized_keys` 就能借 create_file 写到工作区外面,
        // 审批卡片上却只显示工作区里的路径。
        let parent = (path as NSString).deletingLastPathComponent
        let probe = "if [ ! -d \(shellQuoted(parent)) ]; then echo NO_PARENT; "
            + "elif [ -e \(shellQuoted(path)) ] || [ -L \(shellQuoted(path)) ]; then echo EXISTS; "
            + "else echo FREE; fi"
        let existence = try await context.ssh.run(probe, cwd: nil, timeout: 15)
        guard existence.succeeded else {
            return "无法确认目标路径是否已存在:\(existence.output)"
        }
        if existence.output.contains("NO_PARENT") {
            return "目录 \(parent) 不存在。create_file 不会自动建目录——"
                + "请先用 run_command 执行 mkdir -p(需要你批准),再重试。"
        }
        guard existence.output.contains("FREE") else {
            return "\(path) 已存在。create_file 不会覆盖已有文件——"
                + "如果确实要改它,请先 read_file 再用 apply_patch。"
        }

        do {
            try await RemoteFile.write(text: content, to: path, ssh: context.ssh)
        } catch {
            return "创建失败:\(error.localizedDescription)"
        }

        let diff = try await ExecTools.gitDiff(canonicalPath: path, context: context)
        // 新文件在 git 里是 untracked,`git diff` 看不到它——如实说明,
        // 否则模型会以为写入没生效而重试。
        let diffSection = diff.contains("没有未提交的变更")
            ? "(新文件尚未被 git 跟踪,git diff 看不到;需要的话可以 git add 后再查看)"
            : diff
        return "已创建 \(path)(\(byteCount) 字节)。\n\n\(diffSection)"
    }
}
