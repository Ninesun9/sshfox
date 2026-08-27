package dev.ninesun.sshfox.core

/**
 * 命令执行结果。stdout/stderr 已在远端合并,带真实退出码。
 */
data class CommandResult(val output: String, val exitCode: Int) {
    val succeeded: Boolean get() = exitCode == 0
}

/**
 * SSH 抽象。core 模块只依赖这个接口——具体实现(app 模块里的 sshj)不进来。
 *
 * 与 iOS 端的 `SSHService` 协议一一对应,是为了让两边的命令层保持逐条可比:
 * 同一条命令、同一套解析,行为漂移时两边的测试会先叫。
 */
interface SshRunner {
    suspend fun run(command: String, cwd: String? = null, timeoutSeconds: Long = 60): CommandResult
}

/**
 * Shell 单引号安全转义。
 *
 * 与 iOS 端 `shellQuoted` 完全一致:整体套单引号,内部的单引号拆成 `'\''`。
 * 所有把用户或模型给的字符串放进命令的地方都必须过这里。
 */
fun shellQuoted(s: String): String = "'" + s.replace("'", "'\\''") + "'"
