import Foundation

/// 远端 CLI 使用所在服务器的登录状态。用户输入只送入标准输入，不拼成待执行的命令。
enum RemoteCodex {
    enum Access: String, CaseIterable {
        case read = "只读"
        case write = "允许写入工作区"
        var sandbox: String { self == .read ? "read-only" : "workspace-write" }
        var invocation: String {
            "codex exec --ephemeral --skip-git-repo-check --sandbox " + sandbox + " --color never -"
        }
    }

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    struct Node: Identifiable, Sendable {
        let host: SSHHost
        let workspace: Workspace
        let cwd: String
        let version: String
        let sample: CapacitySample
        let busy: Bool
        var id: UUID { host.id }
    }

    struct Plan: Identifiable {
        let id = UUID()
        let node: Node
        let prompt: String
        let access: Access
        let reason: String
        let use: ResourceUse
        let size: Int
        let automatic: Bool
        var jobID: String { "codex-" + id.uuidString.lowercased() }
    }

    static func target(_ host: SSHHost, spaces: [Workspace], profile: ResourceProfile, selected: UUID?) -> Workspace? {
        let matches = spaces.filter { $0.hostID == host.id }
        let id = selected ?? profile.inboxWorkspaceID ?? (matches.count == 1 ? matches.first?.id : nil)
        return matches.first { $0.id == id }
    }

    static func score(_ node: Node, profile: ResourceProfile, use: ResourceUse, size: Int,
                      automatic: Bool, now: Date) -> (Double?, String) {
        guard !node.busy else { return (nil, "已有远端 Codex 作业在运行") }
        var current = profile
        current.sample = node.sample
        current.failed = false
        if !automatic { current.excluded = false }
        return current.assessment(use, size: size, now: now)
    }

    static func best(_ nodes: [Node], profiles: [UUID: ResourceProfile], use: ResourceUse,
                     size: Int, automatic: Bool, now: Date) -> Node? {
        nodes.compactMap { node -> (Node, Double)? in
            let (value, _) = score(node, profile: profiles[node.id] ?? ResourceProfile(),
                                   use: use, size: size, automatic: automatic, now: now)
            return value.map { (node, $0) }
        }.sorted {
            if $0.1 != $1.1 { return $0.1 > $1.1 }
            if $0.0.sample.memoryGiB != $1.0.sample.memoryGiB { return $0.0.sample.memoryGiB > $1.0.sample.memoryGiB }
            return $0.0.id.uuidString < $1.0.id.uuidString
        }.first?.0
    }

    static let setup = #"export PATH="$PATH:$HOME/.local/bin:$HOME/.npm-global/bin:/usr/local/bin:/opt/homebrew/bin""#

    static let checkCLI = """
        \(setup)
        cd "$HOME" || exit 1
        if ! command -v codex >/dev/null 2>&1; then echo SSHFOX_NO_CODEX; exit 1; fi
        codex login status >/dev/null 2>&1 || { echo SSHFOX_NO_LOGIN; exit 1; }
        codex exec --help 2>/dev/null | grep -q -- '--ephemeral' || { echo SSHFOX_OLD_CODEX; exit 1; }
        printf 'SSHFoxCLI|%s\\n' "$(codex --version 2>/dev/null | head -n 1)"
        """

    static func probe(cwd: String, marker: String) -> String {
        """
        \(checkCLI)
        \(CapacitySample.command(path: cwd))
        sh -c \(shellQuoted(RemoteProbe.command(marker: marker)))
        """
    }

    static func cliVersion(_ header: String) throws -> String {
        let lines = header.components(separatedBy: .newlines)
        if lines.contains("SSHFOX_NO_CODEX") { throw Failure("SSH 环境中找不到 codex") }
        if lines.contains("SSHFOX_NO_LOGIN") { throw Failure("请在该主机运行 codex login 并确认登录") }
        if lines.contains("SSHFOX_OLD_CODEX") { throw Failure("请升级 Codex CLI 以支持临时会话") }
        guard let version = lines.first(where: { $0.hasPrefix("SSHFoxCLI|") })?.dropFirst("SSHFoxCLI|".count),
              !version.isEmpty else { throw Failure("无法确认 Codex CLI 版本") }
        return String(version.prefix(64))
    }

    static func parse(_ output: String, marker: String, host: SSHHost, workspace: Workspace, cwd: String,
                      now: Date) throws -> (Node, ProbeSnapshot) {
        let header = String(output.components(separatedBy: "@@" + marker + " jobs")[0])
        let version = try cliVersion(header)
        let snapshot = RemoteProbe.parse(output, marker: marker, checkedAt: now)
        guard let sample = CapacitySample.parse(header, now: now), snapshot.complete else {
            throw Failure("未能完整读取 CLI、作业状态和工作区容量")
        }
        let busy = snapshot.jobs.contains { validID($0.id) && $0.state == .running }
        return (Node(host: host, workspace: workspace, cwd: cwd, version: version,
                     sample: sample, busy: busy), snapshot)
    }

    static func validID(_ id: String) -> Bool {
        id.hasPrefix("codex-") && UUID(uuidString: String(id.dropFirst(6))) != nil && JobTools.isValidJobID(id)
    }

    static func launch(_ plan: Plan) throws -> String {
        guard !plan.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !plan.prompt.contains("\0"), plan.prompt.utf8.count <= 16384 else { throw Failure("指令为空或超过 16 KiB") }
        let dir = JobTools.remotePath(plan.jobID)
        // 先打开私有输入文件再取消目录项，后台进程列表中只出现固定命令。
        let worker = """
        : > "$1/ready" || exit 1
        (
        \(plan.access.invocation)
        )
        code=$?
        printf '%s\\n' "$code" > "$1/exit-code"
        """
        // macOS 的 nohup 在无控制终端的 sshd 下可能无法脱离控制台。
        // 在派生前忽略 HUP，Darwin 直接继承信号处置，Linux 仍使用 nohup。
        let launch = """
        \(setup)
        umask 077
        cd \(shellQuoted(plan.node.cwd)) || exit 1
        [ "$(pwd -P)" = \(shellQuoted(plan.node.cwd)) ] || exit 1
        [ -n "$HOME" ] && [ ! -L "$HOME/.sshfox" ] && [ ! -L "$HOME/.sshfox/jobs" ] || exit 1
        mkdir -p "$HOME/.sshfox/jobs" && chmod 700 "$HOME/.sshfox" "$HOME/.sshfox/jobs" || exit 1
        dir=\(dir)
        mkdir -m 700 "$dir" || exit 1
        printf '%s' \(shellQuoted(plan.prompt)) > "$dir/input" || exit 1
        exec 3< "$dir/input" || exit 1
        unlink "$dir/input" || exit 1
        trap '' HUP
        case "$(uname -s)" in Darwin) set -- sh ;; *) set -- nohup sh ;; esac
        "$@" -c \(shellQuoted(worker)) sh "$dir" <&3 3<&- > "$dir/stdout.log" 2>&1 &
        child=$!
        exec 3<&-
        attempt=0
        while [ ! -f "$dir/ready" ]; do
          kill -0 "$child" 2>/dev/null && [ "$attempt" -lt 80 ] || exit 1
          sleep 0.05
          attempt=$((attempt+1))
        done
        printf '%s\\n' "$child" > "$dir/pid" && printf 'SSHFoxStarted|%s\\n' "$child"
        """
        return "sh -c " + shellQuoted(launch)
    }

    static func logCommand(_ id: String) throws -> String {
        guard validID(id) else { throw Failure("无效的 Codex 作业编号") }
        return """
        dir=\(JobTools.remotePath(id))
        if [ ! -d "$dir" ]; then echo gone
        elif [ -f "$dir/exit-code" ]; then printf 'finished %s\\n' "$(cat "$dir/exit-code")"
        else
          pid=$(cat "$dir/pid" 2>/dev/null)
          case "$pid" in
            ''|*[!0-9]*) echo unknown ;;
            *) if kill -0 "$pid" 2>/dev/null; then echo running; else echo unknown; fi ;;
          esac
        fi
        if [ -f "$dir/stdout.log" ]; then tail -c 24000 "$dir/stdout.log"; fi
        """
    }

    static func parseLog(_ output: String) throws -> (JobState, Int?, String) {
        let parts = output.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        let fields = parts[0].split(separator: " ")
        guard let raw = fields.first, let state = JobState(rawValue: String(raw)) else { throw Failure("无法识别远端状态") }
        let code = fields.count == 2 ? Int(fields[1]) : nil
        guard state != .finished || code != nil else { throw Failure("未读到完整退出码，请再次刷新") }
        return (state, code, parts.count > 1 ? String(parts[1]) : "")
    }
}
