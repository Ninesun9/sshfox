package dev.ninesun.sshfox.core

/**
 * 工作区路径沙盒。所有文件工具的路径都必须经过这里。
 *
 * 这是 iOS 端 `Core/Tools/PathGuard.swift` 的逐条移植。两边必须保持一致——
 * 它是安全边界,任何一边宽松了都是真实的越权。改动请同时改两边并同步测试。
 */
class PathGuard(private val workspaceRoot: String) {

    companion object {
        /** 默认敏感文件规则(与产品文档一致)。 */
        private val sensitivePatterns: List<(String) -> Boolean> = listOf(
            { it == ".env" || it.startsWith(".env.") },
            { it.endsWith(".pem") },
            { it.endsWith(".key") },
            { it.startsWith("id_rsa") },
            { it.startsWith("id_ed25519") },
        )

        private val sensitiveDirectories = setOf(".ssh", ".aws")

        /**
         * 传给 grep 的 `--exclude-dir`。
         * `.sshfox` 是 App 自己在工作区里放备份的地方,搜到它只会得到旧版本的重复命中。
         */
        val grepExcludeDirectories = listOf(".git", "node_modules", ".ssh", ".aws", ".sshfox")

        /** 传给 grep 的 `--exclude` 通配(与 sensitivePatterns 语义对齐)。 */
        val grepExcludeGlobs = listOf(".env", ".env.*", "*.pem", "*.key", "id_rsa*", "id_ed25519*")

        /**
         * 解析失败时远端回填的哨兵。
         *
         * ⚠️ 两个平台的 `realpath` 对**不存在的路径**行为不同,已在真机上验证:
         * - BSD(macOS):直接失败 → 回哨兵
         * - GNU(Linux):最后一段不存在时仍成功,把它原样接在已解析的前缀后面
         *
         * 这不影响安全性——GNU 依然会解析前缀里的符号链接
         * (`工作区/link/ghost` 在 link→/etc 时得到 `/etc/ghost`),前缀比对照样拦得住越界。
         * 需要明确区分「存在与否」的地方要自己显式检查,别依赖这个差异。
         */
        const val UNRESOLVED_MARKER = "__SSHFOX_UNRESOLVED__"

        /** 路径(任意形式)是否命中敏感文件/目录规则。 */
        fun isSensitivePath(path: String): Boolean {
            val components = path.split("/").filter { it.isNotEmpty() }
            if (components.any { it in sensitiveDirectories }) return true
            val filename = components.lastOrNull() ?: return false
            return sensitivePatterns.any { it(filename) }
        }

        /**
         * 从 `grep -n` 输出行里取出文件路径部分(`path:line:content`)。
         * Windows 盘符路径不在本产品范围内。
         */
        fun filePathFromGrepLine(line: String): String? {
            val trimmed = line.trim()
            if (trimmed.isEmpty()) return null
            val parts = trimmed.split(":", limit = 3)
            if (parts.size < 2) return trimmed
            return parts[0]
        }

        /** 过滤 grep 输出:丢掉命中敏感路径的行。 */
        fun filterGrepOutput(output: String): String =
            output.split("\n")
                .filter { line -> filePathFromGrepLine(line)?.let { !isSensitivePath(it) } ?: true }
                .joinToString("\n")
                .trim()

        /** 拼出 grep 的 exclude 参数片段(不含用户输入)。 */
        val grepExcludeArguments: String
            get() = grepExcludeDirectories.joinToString(" ") { "--exclude-dir=$it" } +
                " " + grepExcludeGlobs.joinToString(" ") { "--exclude=$it" }

        /**
         * 组装一次性解析根与目标的命令。
         *
         * 蜂窝网下每次往返都是几百毫秒,而这是所有文件工具的必经之路。
         * 发两条 `realpath` 的话 `read_file` 一次就要 4 次往返;合并成一条之后是 2 次。
         * 目标就是根时只解析一次。
         */
        fun canonicalizeCommand(root: String, target: String): String {
            val resolveRoot = "realpath ${shellQuoted(root)} 2>/dev/null || echo $UNRESOLVED_MARKER"
            if (target == root) return resolveRoot
            return "{ $resolveRoot; " +
                "realpath ${shellQuoted(target)} 2>/dev/null || echo $UNRESOLVED_MARKER; }"
        }
    }

    sealed class PathGuardException(message: String) : Exception(message) {
        class EscapesWorkspace(path: String) : PathGuardException("路径越出工作区范围,已拒绝:$path")
        class SensitiveFile(path: String) : PathGuardException("该文件属于敏感文件,默认拒绝访问:$path")
        class CannotResolve(path: String) : PathGuardException("无法解析远端路径(路径可能不存在):$path")
        class NotAFilePath(path: String) : PathGuardException("这不是一个可创建的文件路径:$path")
        class InvalidWorkspaceRoot(root: String) : PathGuardException(
            "工作区根目录「$root」不可用于文件工具。" +
                "请在「工作区」里重新选择一个具体的项目目录(不能选整个根目录 /)。"
        )
    }

    /**
     * 归一化并校验路径。相对路径基于工作区根解析;拒绝 `..` 越界与敏感文件。
     */
    fun resolve(rawPath: String?): String {
        val root = workspaceRoot.removeSuffix("/")
        var path = (rawPath ?: "").trim()
        if (path.isEmpty() || path == ".") return root
        if (!path.startsWith("/")) path = "$root/$path"

        // 词法解析 ".." 与 "."
        val resolved = ArrayDeque<String>()
        for (component in path.split("/")) {
            when (component) {
                "", "." -> continue
                ".." -> {
                    if (resolved.isEmpty()) throw PathGuardException.EscapesWorkspace(path)
                    resolved.removeLast()
                }
                else -> resolved.addLast(component)
            }
        }
        val normalized = "/" + resolved.joinToString("/")

        if (normalized != root && !normalized.startsWith("$root/")) {
            throw PathGuardException.EscapesWorkspace(normalized)
        }
        if (isSensitivePath(normalized)) {
            throw PathGuardException.SensitiveFile(normalized)
        }
        return normalized
    }

    /**
     * 在远端解析符号链接后的真实路径并再次校验边界。
     *
     * 词法检查只能阻止 `..`,拦不住工作区内指向外部的符号链接。
     * 文件工具、cwd 与 git 路径必须走这个入口。
     */
    suspend fun resolveCanonical(rawPath: String?, ssh: SshRunner): String {
        val lexical = resolve(rawPath)
        val lexicalRoot = resolve(null)
        if (lexicalRoot.isEmpty()) {
            // workspaceRoot == "/" 时去掉尾斜杠会得到空串,realpath '' 必然失败。
            throw PathGuardException.InvalidWorkspaceRoot(workspaceRoot)
        }

        val result = ssh.run(canonicalizeCommand(lexicalRoot, lexical), timeoutSeconds = 15)
        val lines = result.output.split("\n").map { it.trim() }.filter { it.isNotEmpty() }

        val canonicalRoot: String
        val canonicalTarget: String
        if (lexical == lexicalRoot) {
            if (lines.size != 1) throw PathGuardException.CannotResolve(lexicalRoot)
            canonicalRoot = lines[0]
            canonicalTarget = lines[0]
        } else {
            if (lines.size != 2) throw PathGuardException.CannotResolve(lexical)
            canonicalRoot = lines[0]
            canonicalTarget = lines[1]
        }

        if (canonicalRoot == UNRESOLVED_MARKER || canonicalRoot.isEmpty()) {
            throw PathGuardException.CannotResolve(lexicalRoot)
        }
        if (canonicalTarget == UNRESOLVED_MARKER || canonicalTarget.isEmpty()) {
            throw PathGuardException.CannotResolve(lexical)
        }
        if (canonicalTarget != canonicalRoot && !canonicalTarget.startsWith("$canonicalRoot/")) {
            throw PathGuardException.EscapesWorkspace(canonicalTarget)
        }
        if (isSensitivePath(canonicalTarget)) {
            throw PathGuardException.SensitiveFile(canonicalTarget)
        }
        return canonicalTarget
    }

    /**
     * 解析一个**尚不存在**的路径(供 create_file 使用)。
     *
     * `realpath` 对不存在的路径行为因平台而异,所以这里改为:校验父目录的真实路径在
     * 工作区内,再把文件名拼回去。父目录必须已存在是刻意的——让边界校验只依赖一个
     * 确实存在、能被 realpath 证实的目录,而不是去推断一串还不存在的路径段。
     */
    suspend fun resolveCanonicalForNewFile(rawPath: String?, ssh: SshRunner): String {
        val lexical = resolve(rawPath)
        val lexicalRoot = resolve(null)
        if (lexical == lexicalRoot) throw PathGuardException.NotAFilePath(lexical)

        val parent = lexical.substringBeforeLast("/", missingDelimiterValue = "")
        val filename = lexical.substringAfterLast("/")
        if (filename.isEmpty() || parent.isEmpty()) {
            throw PathGuardException.NotAFilePath(lexical)
        }

        val canonicalParent = resolveCanonical(parent, ssh)
        val target = canonicalParent.removeSuffix("/") + "/" + filename
        if (isSensitivePath(target)) throw PathGuardException.SensitiveFile(target)
        return target
    }
}
