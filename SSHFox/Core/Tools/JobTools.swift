import Foundation

/// 远程后台 Job:长命令用 nohup 转入后台,日志/退出码/PID 落盘远端,
/// 手机断线、锁屏甚至 App 被杀后,凭 job_id 都能恢复查询。
///
/// ## 为什么在 `~/.sshfox/jobs` 而不是 `/tmp`
///
/// 这类 Job 的全部意义就是"活得比这次连接久"。放 `/tmp` 与这个目的相抵:
/// 重启会清空,发行版自带的 tmp 清理器几天就会把日志扫掉,
/// 而且多用户机器上 `/tmp` 是共享的——构建输出对别人可读。
/// 家目录能 `chmod 700`,也不会被系统当垃圾扫掉。
///
/// 路径用 `"$HOME/..."` 双引号让远端 shell 展开:客户端从不需要家目录的字面值,
/// 所以不必为了拼路径多跑一趟往返。job_id 由本地生成、且经过字符白名单校验,
/// 拼进双引号字符串没有注入面。
enum JobTools {
    static let defaultTailBytes = 4_000
    static let maxTailBytes = 20_000

    /// 远端路径表达式(含引号,直接嵌进命令)。
    static func remotePath(_ jobID: String, _ suffix: String = "") -> String {
        "\"$HOME/.sshfox/jobs/\(jobID)\(suffix)\""
    }

    /// job_id 白名单:只允许字母数字与连字符。
    ///
    /// 这一条是**安全边界**:id 会被直接拼进双引号 shell 字符串,
    /// 放进 `$(...)` 或反引号就能执行任意命令。而 id 是模型给的参数。
    static func isValidJobID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 64 && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
    }

    private static func validated(_ raw: String?) throws -> String {
        let jobID = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidJobID(jobID) else {
            throw ToolError.badArguments("job_id 格式无效:\(jobID)")
        }
        return jobID
    }

    // MARK: - 启动

    static func startBackgroundJob(args: [String: Any], context: ToolContext) async throws -> String {
        guard let command = args["command"] as? String, !command.isEmpty else {
            throw ToolError.badArguments("start_background_job 需要 command")
        }
        let cwd = try await context.pathGuard.resolveCanonical(
            args["cwd"] as? String, ssh: context.ssh
        )

        let jobID = String(UUID().uuidString.lowercased().prefix(8))
        let dir = remotePath(jobID)
        // ⚠️ 命令必须包在子 shell 里。写成 `cmd; echo $? > ...` 的话,
        // 任何以 `exit` 结尾的命令(`pytest || exit 1`、脚本末尾的 `exit 0`)
        // 都会直接终止这个 shell,`echo $?` 根本没机会执行——退出码永远不落盘,
        // Job 就永久停在「状态未知」。套一层 `( )`,exit 只退出子 shell,
        // 外层照样能把退出码写下来。真机 shell 测试(第 14 组)守住这一条。
        //
        // 命令前后必须是换行,不能写成同一行的 `( cmd )`:命令里只要带 `#` 注释,
        // 就会把后面的 `); echo $?` 一起注释掉,整段语法错误,退出码永远不落盘。
        let inner = "(\n\(command)\n); echo $? > \(remotePath(jobID, "/exit-code"))"
        // 注意花括号:后台化范围必须只包住 nohup,否则 mkdir 会一起进后台,
        // 前台的 echo $! 与 mkdir 产生竞争且捕获错误的 PID(已在真实 shell 中验证)。
        //
        // 单独 chmod 一次父目录:`mkdir -p -m` 只作用于最后一级,
        // 中间的 .sshfox / jobs 会拿默认权限。
        let launch = "mkdir -p -m 700 \(dir)"
            + " && chmod 700 \"$HOME/.sshfox\" \"$HOME/.sshfox/jobs\""
            + " && cd \(shellQuoted(cwd))"
            + " && { nohup sh -c \(shellQuoted(inner)) > \(remotePath(jobID, "/stdout.log")) 2>&1 &"
            + " echo $! > \(remotePath(jobID, "/pid")); }; cat \(remotePath(jobID, "/pid"))"

        let result = try await context.ssh.run(launch, cwd: nil, timeout: 30)
        guard result.succeeded else {
            return "启动后台 Job 失败:\(result.output)"
        }
        let pid = result.output.trimmingCharacters(in: .whitespacesAndNewlines)

        // 通知上层登记。工具层不认识数据库,谁构造 ToolContext 谁负责落库。
        context.onJobStarted?(
            JobLaunch(jobID: jobID, command: command, cwd: cwd, pid: pid.isEmpty ? nil : pid)
        )

        return """
        后台 Job 已启动。
        job_id: \(jobID)
        pid: \(pid)
        工作目录: \(cwd)
        用 read_job_log 查询进度与退出码;手机断开连接后 Job 仍会继续运行。
        """
    }

    // MARK: - 查询单个

    static func readJobLog(args: [String: Any], context: ToolContext) async throws -> String {
        let jobID = try validated(args["job_id"] as? String)
        var tailBytes = args["tail_bytes"] as? Int ?? defaultTailBytes
        tailBytes = min(max(tailBytes, 200), maxTailBytes)

        let dir = remotePath(jobID)
        // 进程存活判断用 ps 状态列并排除僵尸(Z):kill -0 会把僵尸进程误判为存活。
        let script = """
        if [ ! -d \(dir) ]; then
          echo 'NO_SUCH_JOB'
        else
          if [ -f \(remotePath(jobID, "/exit-code")) ]; then
            echo "STATUS: finished (exit $(cat \(remotePath(jobID, "/exit-code"))))"
          else
            _p=$(cat \(remotePath(jobID, "/pid")) 2>/dev/null)
            if [ -n "$_p" ] && kill -0 "$_p" 2>/dev/null; then
              _st=$(ps -o stat= -p "$_p" 2>/dev/null)
              case "$_st" in
                Z*) echo 'STATUS: unknown(进程已成为僵尸且没有退出码)' ;;
                *) echo 'STATUS: running' ;;
              esac
            else
              echo 'STATUS: unknown(进程不在且没有退出码,可能被系统终止)'
            fi
          fi
          echo '--- 日志末尾 ---'
          tail -c \(tailBytes) \(remotePath(jobID, "/stdout.log")) 2>/dev/null
        fi
        """
        let result = try await context.ssh.run(script, cwd: nil, timeout: 30)
        if result.output.hasPrefix("NO_SUCH_JOB") {
            return "没有找到 job_id 为 \(jobID) 的后台 Job(记录可能已被清理)。"
        }
        return result.output
    }

    // MARK: - 终止

    static func killJob(args: [String: Any], context: ToolContext) async throws -> String {
        let jobID = try validated(args["job_id"] as? String)
        let result = try await context.ssh.run(killScript(jobID: jobID), cwd: nil, timeout: 15)
        return result.output
    }

    /// 杀掉 Job 的**整棵**进程树。
    ///
    /// 只 kill 父进程的话,真正干活的那个(make / pytest / npm)会被 init 收养后继续跑。
    /// 原来的 `pkill -P` 只够得着直接子进程,而启动时为了保住退出码多包了一层 `( )`,
    /// 干活的进程变成了孙进程,于是「终止」之后它照样在跑。
    ///
    /// 先把整棵树的 PID 收齐再**一次性**发信号:逐层杀的话,杀掉 `make` 之后
    /// 子 shell 会趁间隙接着执行下一条命令(`make; make install`)。
    /// `pgrep -P` 在 Linux(procps)和 macOS 上都有。
    static func killScript(jobID: String) -> String {
        "p=$(cat \(remotePath(jobID, "/pid")) 2>/dev/null); "
            + "if [ -n \"$p\" ]; then "
            + "_tree() { echo \"$1\"; for _c in $(pgrep -P \"$1\" 2>/dev/null); do _tree \"$_c\"; done; }; "
            + "kill -TERM $(_tree \"$p\") 2>/dev/null; echo '已发送终止信号'; else echo '找不到 PID'; fi"
    }

    // MARK: - 批量状态(供 UI 刷新)

    /// 一条命令查回这台机器上**所有** Job 的状态。
    ///
    /// 与 skill 扫描同样的理由:逐个 job 查会变成 N 次往返。
    /// 输出每行 `<id> <state> <exitCode|->`,本地切分。
    static let statusCommand = """
    for d in "$HOME"/.sshfox/jobs/*/; do
      [ -d "$d" ] || continue
      id=$(basename "$d")
      if [ -f "$d/exit-code" ]; then
        printf '%s finished %s\\n' "$id" "$(cat "$d/exit-code" 2>/dev/null | tr -d ' \\n')"
      else
        p=$(cat "$d/pid" 2>/dev/null)
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
          st=$(ps -o stat= -p "$p" 2>/dev/null)
          case "$st" in
            Z*) printf '%s zombie -\\n' "$id" ;;
            *) printf '%s running -\\n' "$id" ;;
          esac
        else
          printf '%s unknown -\\n' "$id"
        fi
      fi
    done 2>/dev/null
    """

    /// 解析批量状态输出(纯逻辑,便于单测)。
    static func parseStatusOutput(_ output: String) -> [String: (state: JobState, exitCode: Int?)] {
        var result: [String: (state: JobState, exitCode: Int?)] = [:]
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: " ").map(String.init)
            guard parts.count >= 2, isValidJobID(parts[0]) else { continue }
            guard let state = JobState(rawValue: parts[1]) else { continue }
            // gone 是本地推断出来的("查询没提到它"),远端不会主动上报。
            guard state != .gone else { continue }
            let exitCode = parts.count >= 3 ? Int(parts[2]) : nil
            result[parts[0]] = (state, exitCode)
        }
        return result
    }

    static func fetchStatuses(ssh: SSHService) async throws -> [String: (state: JobState, exitCode: Int?)] {
        let result = try await ssh.run(statusCommand, cwd: nil, timeout: 30)
        // 目录不存在时循环没有任何输出,退出码也可能非 0——那只代表"还没起过 Job"。
        return parseStatusOutput(result.output)
    }
}

/// 刚启动的 Job。工具层用它通知上层去落库,不直接依赖持久化。
struct JobLaunch: Sendable {
    let jobID: String
    let command: String
    let cwd: String
    let pid: String?
}
