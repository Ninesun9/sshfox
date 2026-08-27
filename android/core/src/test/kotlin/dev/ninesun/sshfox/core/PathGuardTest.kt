package dev.ninesun.sshfox.core

import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * 与 iOS 端 `tests/SSHFoxTests/PathGuardTests.swift` 逐条对应。
 *
 * 两边测同一组用例是刻意的:PathGuard 是安全边界,一边宽松了就是真实的越权。
 * 加用例请两边一起加。
 */
class PathGuardTest {

    private val guard = PathGuard("/home/dev/project")
    private val root = "/home/dev/project"

    /** 按生产代码的命令构造器登记响应,命令形态变化时测试自动跟随。 */
    private class FakeSsh(private val responses: MutableMap<String, String> = mutableMapOf()) : SshRunner {
        val executed = mutableListOf<String>()

        fun stubCanonicalize(root: String, target: String, canonicalRoot: String? = null, canonicalTarget: String) {
            val command = PathGuard.canonicalizeCommand(root, target)
            responses[command] =
                if (target == root) canonicalTarget else "${canonicalRoot ?: root}\n$canonicalTarget"
        }

        fun stubRaw(command: String, output: String) { responses[command] = output }

        override suspend fun run(command: String, cwd: String?, timeoutSeconds: Long): CommandResult {
            executed += command
            return responses[command]?.let { CommandResult(it, 0) }
                ?: CommandResult("no such response: $command", 1)
        }
    }

    // MARK: 词法解析

    @Test fun emptyPathResolvesToRoot() {
        assertEquals(root, guard.resolve(null))
        assertEquals(root, guard.resolve(""))
        assertEquals(root, guard.resolve("."))
    }

    @Test fun relativePathIsResolvedAgainstRoot() {
        assertEquals("$root/src/main.kt", guard.resolve("src/main.kt"))
        assertEquals("$root/src/a.txt", guard.resolve("./src/./a.txt"))
    }

    @Test fun innerDotDotIsAllowedWhenStillInsideRoot() {
        assertEquals("$root/lib/a.kt", guard.resolve("src/../lib/a.kt"))
    }

    @Test fun dotDotEscapeIsRejected() {
        for (path in listOf("../secrets", "src/../../etc/passwd", "/home/dev/other", "/etc/passwd")) {
            runCatching { guard.resolve(path) }
                .onSuccess { error("应拒绝越界路径 $path") }
        }
    }

    /** 前缀相同但不是子目录的兄弟目录必须被拒绝。 */
    @Test fun siblingDirectoryWithSharedPrefixIsRejected() {
        runCatching { guard.resolve("/home/dev/project-secrets/a.txt") }
            .onSuccess { error("应拒绝兄弟目录") }
    }

    @Test fun trailingSlashRootIsNormalized() {
        val g = PathGuard("/home/dev/project/")
        assertEquals("$root/a.txt", g.resolve("a.txt"))
        runCatching { g.resolve("../a.txt") }.onSuccess { error("应拒绝越界") }
    }

    // MARK: 敏感文件

    @Test fun sensitiveFilesAreRejected() {
        val paths = listOf(
            ".env", ".env.production", "config/app.pem", "certs/server.key",
            "id_rsa", "id_ed25519", ".ssh/config", "sub/.aws/credentials",
        )
        for (path in paths) {
            runCatching { guard.resolve(path) }.onSuccess { error("应拒绝敏感文件 $path") }
        }
    }

    @Test fun ordinaryFilesAreAllowed() {
        for (path in listOf("README.md", "src/environment.kt", "keys.md", "docs/.envoy.txt")) {
            guard.resolve(path) // 不抛即通过
        }
    }

    @Test fun isSensitivePathCoversEnvAndKeys() {
        assertTrue(PathGuard.isSensitivePath("$root/.env"))
        assertTrue(PathGuard.isSensitivePath("config/.env.local"))
        assertTrue(PathGuard.isSensitivePath("certs/server.pem"))
        assertTrue(PathGuard.isSensitivePath(".ssh/id_ed25519"))
        assertTrue(PathGuard.isSensitivePath("sub/.aws/credentials"))
        assertFalse(PathGuard.isSensitivePath("src/environment.kt"))
        assertFalse(PathGuard.isSensitivePath("docs/keys.md"))
    }

    /** grep 输出里即使扫到 .env,本地也必须丢掉,不能进模型上下文。 */
    @Test fun filterGrepOutputDropsSensitiveHits() {
        val raw = """
            src/main.kt:1:val x = 1
            .env:2:API_KEY=super-secret
            config/.env.production:1:TOKEN=abc
            README.md:3:hello
            .ssh/config:1:Host *
        """.trimIndent()
        val filtered = PathGuard.filterGrepOutput(raw)
        assertTrue(filtered.contains("src/main.kt:1:val x = 1"))
        assertTrue(filtered.contains("README.md:3:hello"))
        assertFalse(filtered.contains("API_KEY"))
        assertFalse(filtered.contains(".env"))
        assertFalse(filtered.contains(".ssh"))
    }

    @Test fun grepExcludeArgumentsIncludeSensitiveRules() {
        val args = PathGuard.grepExcludeArguments
        assertTrue(args.contains("--exclude-dir=.ssh"))
        assertTrue(args.contains("--exclude-dir=.aws"))
        assertTrue(args.contains("--exclude-dir=.sshfox"))
        assertTrue(args.contains("--exclude=.env"))
        assertTrue(args.contains("--exclude=*.pem"))
        assertTrue(args.contains("--exclude=id_ed25519*"))
    }

    // MARK: 符号链接(canonical)

    @Test fun canonicalResolutionRejectsSymlinkEscape() = runTest {
        val ssh = FakeSsh()
        ssh.stubCanonicalize(root, "$root/link", canonicalTarget = "/etc")
        runCatching { guard.resolveCanonical("link", ssh) }
            .onSuccess { error("指向工作区外的符号链接必须被拒绝") }
    }

    @Test fun canonicalResolutionAcceptsInsideSymlink() = runTest {
        val ssh = FakeSsh()
        ssh.stubCanonicalize(root, "$root/link", canonicalTarget = "$root/real/file.txt")
        assertEquals("$root/real/file.txt", guard.resolveCanonical("link", ssh))
    }

    /** 工作区根本身是符号链接时,应以解析后的真实根为准。 */
    @Test fun canonicalResolutionUsesCanonicalRoot() = runTest {
        val ssh = FakeSsh()
        ssh.stubCanonicalize(
            root, "$root/a.txt",
            canonicalRoot = "/mnt/data/project", canonicalTarget = "/mnt/data/project/a.txt"
        )
        assertEquals("/mnt/data/project/a.txt", guard.resolveCanonical("a.txt", ssh))
    }

    @Test fun canonicalResolutionRejectsSymlinkToSensitiveFile() = runTest {
        val ssh = FakeSsh()
        ssh.stubCanonicalize(root, "$root/notes.txt", canonicalTarget = "$root/.env")
        runCatching { guard.resolveCanonical("notes.txt", ssh) }
            .onSuccess { error("指向敏感文件的符号链接必须被拒绝") }
    }

    /** 根与目标必须在一条命令里解析完,否则每个文件工具的往返次数翻倍。 */
    @Test fun canonicalResolutionUsesOneRoundTrip() = runTest {
        val ssh = FakeSsh()
        ssh.stubCanonicalize(root, "$root/a.txt", canonicalTarget = "$root/a.txt")
        guard.resolveCanonical("a.txt", ssh)
        assertEquals(1, ssh.executed.size)
    }

    @Test fun canonicalResolutionOfRootResolvesOnlyOnce() = runTest {
        val ssh = FakeSsh()
        ssh.stubCanonicalize(root, root, canonicalTarget = root)
        assertEquals(root, guard.resolveCanonical(null, ssh))
        assertEquals(1, ssh.executed.size)
        assertFalse(PathGuard.canonicalizeCommand(root, root).contains(";"))
    }

    @Test fun unresolvedMarkerIsRejected() = runTest {
        val ssh = FakeSsh()
        ssh.stubRaw(
            PathGuard.canonicalizeCommand(root, "$root/ghost"),
            "$root\n${PathGuard.UNRESOLVED_MARKER}"
        )
        runCatching { guard.resolveCanonical("ghost", ssh) }
            .onSuccess { error("解析失败的路径必须报错") }
    }

    /** 输出行数对不上(连接中断截断了输出)时必须报错而不是猜。 */
    @Test fun truncatedCanonicalOutputIsRejected() = runTest {
        val ssh = FakeSsh()
        ssh.stubRaw(PathGuard.canonicalizeCommand(root, "$root/a.txt"), root)
        runCatching { guard.resolveCanonical("a.txt", ssh) }
            .onSuccess { error("输出不完整时不能推断路径") }
    }

    /** 工作区根选成 "/" 时必须给出可操作的报错,而且不该为此发出任何 SSH 命令。 */
    @Test fun rootWorkspaceIsRejectedWithActionableError() = runTest {
        val g = PathGuard("/")
        val ssh = FakeSsh()
        val error = runCatching { g.resolveCanonical("a.txt", ssh) }.exceptionOrNull()
        assertTrue(error is PathGuard.PathGuardException.InvalidWorkspaceRoot)
        assertTrue(ssh.executed.isEmpty())
    }

    // MARK: 新建文件的路径解析

    @Test fun newFilePathResolvesAgainstCanonicalParent() = runTest {
        val ssh = FakeSsh()
        ssh.stubCanonicalize(root, "$root/src", canonicalTarget = "$root/src")
        assertEquals("$root/src/New.kt", guard.resolveCanonicalForNewFile("src/New.kt", ssh))
    }

    @Test fun newFileRejectsParentOutsideWorkspace() = runTest {
        val ssh = FakeSsh()
        ssh.stubCanonicalize(root, "$root/link", canonicalTarget = "/etc")
        runCatching { guard.resolveCanonicalForNewFile("link/passwd", ssh) }
            .onSuccess { error("父目录越界时必须拒绝") }
    }

    @Test fun newFileRejectsSensitiveFilename() = runTest {
        val ssh = FakeSsh()
        ssh.stubCanonicalize(root, root, canonicalTarget = root)
        for (name in listOf(".env", "id_rsa", "server.key")) {
            runCatching { guard.resolveCanonicalForNewFile(name, ssh) }
                .onSuccess { error("不应允许创建敏感文件 $name") }
        }
    }

    @Test fun newFileRejectsWorkspaceRootItself() = runTest {
        val ssh = FakeSsh()
        runCatching { guard.resolveCanonicalForNewFile(".", ssh) }
            .onSuccess { error("工作区根不是可创建的文件路径") }
    }
}
