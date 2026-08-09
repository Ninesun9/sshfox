import Foundation

/// 远程后台 Job:长命令用 nohup 转入后台,日志/退出码/PID 落盘远端,
/// 手机断线、锁屏甚至 App 被杀后,凭 job_id 都能恢复查询。
/// job_id 通过对话转录持久化,重进任务后模型可以继续用 read_job_log 查询。
enum JobTools {
    static let jobRoot = "/tmp/sshfox-jobs"
    static let defaultTailBytes = 4_000
    static let maxTailBytes = 20_000

    static func startBackgroundJob(args: [String: Any], context: ToolContext) async throws -> String {
        guard let command = args["command"] as? String, !command.isEmpty else {
            throw ToolError.badArguments("start_background_job 需要 command")
        }
        let cwd = try await context.pathGuard.resolveCanonical(
            args["cwd"] as? String, ssh: context.ssh
        )

        let jobID = String(UUID().uuidString.lowercased().prefix(8))
        let dir = "\(jobRoot)/\(jobID)"
        let inner = "\(command); echo $? > \(shellQuoted(dir + "/exit-code"))"
        // 注意花括号:后台化范围必须只包住 nohup,否则 mkdir 会一起进后台,
        // 前台的 echo $! 与 mkdir 产生竞争且捕获错误的 PID(已在真实 shell 中验证)。
        let launch = "mkdir -p \(shellQuoted(dir))"
            + " && cd \(shellQuoted(cwd))"
            + " && { nohup sh -c \(shellQuoted(inner)) > \(shellQuoted(dir + "/stdout.log")) 2>&1 &"
            + " echo $! > \(shellQuoted(dir + "/pid")); }; cat \(shellQuoted(dir + "/pid"))"

        let result = try await context.ssh.run(launch, cwd: nil, timeout: 30)
        guard result.succeeded else {
            return "启动后台 Job 失败:\(result.output)"
        }
        let pid = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        return """
        后台 Job 已启动。
        job_id: \(jobID)
        pid: \(pid)
        工作目录: \(cwd)
        用 read_job_log 查询进度与退出码;手机断开连接后 Job 仍会继续运行。
        """
    }

    static func readJobLog(args: [String: Any], context: ToolContext) async throws -> String {
        guard let rawID = args["job_id"] as? String else {
            throw ToolError.badArguments("read_job_log 需要 job_id")
        }
        let jobID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        // 防注入:job_id 只允许字母数字与连字符。
        guard !jobID.isEmpty, jobID.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
            throw ToolError.badArguments("job_id 格式无效:\(jobID)")
        }
        var tailBytes = args["tail_bytes"] as? Int ?? defaultTailBytes
        tailBytes = min(max(tailBytes, 200), maxTailBytes)

        let dir = "\(jobRoot)/\(jobID)"
        // 进程存活判断用 ps 状态列并排除僵尸(Z):kill -0 会把僵尸进程误判为存活。
        let script = """
        if [ ! -d \(shellQuoted(dir)) ]; then
          echo 'NO_SUCH_JOB'
        else
          if [ -f \(shellQuoted(dir + "/exit-code")) ]; then
            echo "STATUS: finished (exit $(cat \(shellQuoted(dir + "/exit-code"))))"
          else
            _p=$(cat \(shellQuoted(dir + "/pid")) 2>/dev/null)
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
          tail -c \(tailBytes) \(shellQuoted(dir + "/stdout.log")) 2>/dev/null
        fi
        """
        let result = try await context.ssh.run(script, cwd: nil, timeout: 30)
        if result.output.hasPrefix("NO_SUCH_JOB") {
            return "没有找到 job_id 为 \(jobID) 的后台 Job(/tmp 可能已被清理)。"
        }
        return result.output
    }

    static func killJob(args: [String: Any], context: ToolContext) async throws -> String {
        guard let rawID = args["job_id"] as? String else {
            throw ToolError.badArguments("kill_job 需要 job_id")
        }
        let jobID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !jobID.isEmpty, jobID.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else {
            throw ToolError.badArguments("job_id 格式无效:\(jobID)")
        }
        let pidFile = "\(jobRoot)/\(jobID)/pid"
        let script = "p=$(cat \(shellQuoted(pidFile)) 2>/dev/null); "
            + "if [ -n \"$p\" ]; then pkill -TERM -P \"$p\" 2>/dev/null; kill \"$p\" 2>/dev/null; echo '已发送终止信号'; else echo '找不到 PID'; fi"
        let result = try await context.ssh.run(script, cwd: nil, timeout: 15)
        return result.output
    }
}
