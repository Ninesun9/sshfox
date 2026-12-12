import Foundation

// MARK: - 采集结果

/// 一台主机在某一刻的运行态快照:后台 Job、tmux 会话、跑在 tmux 里的外部 AI agent。
///
/// 这是**最后已知**状态,不是实时的——真实状态在服务器上,连上去才知道。
/// 由「运行中」看板落盘与展示(docs/CONTROL_PLANE.md §3–4)。新增字段只能是 Optional(硬约束 2)。
struct ProbeSnapshot: Codable, Hashable {
    var checkedAt: Date
    var jobs: [JobStatusEntry]
    /// 主机上有没有 tmux。没有的话 sessions / agents 必然为空,UI 据此给出不同的空状态。
    var tmuxAvailable: Bool
    var sessions: [TmuxSessionInfo]
    var agents: [ExternalAgentInfo]
    /// 输出里见到了结束标记。为 false 说明输出被截断(超时、连接中途断开),
    /// 上面的列表可能不全——UI 不能据此判断「某个 Job 已经没了」。
    var complete: Bool
}

struct JobStatusEntry: Codable, Hashable {
    var id: String
    var state: JobState
    var exitCode: Int?
}

struct TmuxSessionInfo: Codable, Hashable, Identifiable {
    var name: String
    var windows: Int
    /// 当前 attach 着的客户端数。>0 说明有人(可能是另一台设备)正开着它。
    var attachedClients: Int
    var lastActivity: Date?

    var id: String { name }
    /// SSHFox 自己开的会话(iPhone 的 `sshfox-main` / `sshfox-ws-*`,Mac 的 `sshfox-mac-N`)。
    var isSSHFox: Bool { name.hasPrefix("sshfox-") }
}

/// 认得出的外部 CLI agent。
///
/// ⚠️ 与 `RemoteProbe.script` 里 capture 那一行的 `case` 模式**手工同步**:
/// shell 那边只是粗筛(决定抓不抓屏),准确识别在 `RemoteProbe.detectAgent`。
/// 这里加了一个而 shell 没加,结果是认出来了但没有屏幕内容、状态永远是 unknown。
enum ExternalAgentKind: String, Codable, CaseIterable {
    case claude
    case codex
    case gemini
    case aider
    case opencode

    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .gemini: return "Gemini CLI"
        case .aider: return "Aider"
        case .opencode: return "OpenCode"
        }
    }
}

/// 外部 agent 的状态。**由屏幕末尾文字猜出来的**,只是提示,不是事实(同硬约束 4 的精神):
/// UI 文案不能写成「等待你确认」这种笃定的话,要写「看起来在等输入」。
enum ExternalAgentState: String, Codable {
    /// 屏幕上有「按 Esc 中断」之类的执行中提示。
    case working
    /// 屏幕上像是一个确认 / 选择提示。
    case waitingInput
    /// 识别出了 agent,但两种提示都没有——多半停在输入框等你下一句话。
    case idle
    /// 没抓到屏幕内容。
    case unknown

    var displayName: String {
        switch self {
        case .working: return "看起来在执行"
        case .waitingInput: return "看起来在等输入"
        case .idle: return "看起来空闲"
        case .unknown: return "状态未知"
        }
    }
}

struct ExternalAgentInfo: Codable, Hashable, Identifiable {
    /// tmux 的 pane id(`%12`),在一个 tmux server 的生命周期内唯一。
    var paneID: String
    var sessionName: String
    /// `窗口.窗格`,例如 `0.1`。
    var paneIndex: String
    var kind: ExternalAgentKind
    var state: ExternalAgentState
    /// 屏幕末尾的非空行(最多 `RemoteProbe.captureLines` 行),给 UI 预览用。
    var screenTail: [String]

    var id: String { paneID }
}

// MARK: - 采集

/// **一条** SSH 命令采回一台主机的全部运行态。
///
/// 与 `JobTools.statusCommand`、`SkillCatalog.discoverWorkspaceSkills` 同一个理由:
/// 逐项查询是 N 次往返,蜂窝网下一趟几百毫秒。看板要同时刷好几台主机,这一点更要紧。
///
/// 输出按段组织,每段以 `@@<标记> <段名> …` 开头。标记里带每次随机的 nonce,
/// 抓下来的屏幕内容里就算出现 `@@` 也伪造不了段头。
///
/// ⚠️ `script` 与 `tests/shell/run_tests.sh` 里 `SSHFOX_PROBE_EOF` 那段**逐字一致**,
/// 由 `RemoteProbeTests.testShellTestUsesExactScript` 守着。改这里必须同步改那边,
/// shell 测试才验得到真实形态(两个平台都要跑,见 AGENTS.md「构建与测试」)。
enum RemoteProbe {
    static let captureLines = 20
    static let maxPanes = 200

    static func command(marker: String) -> String {
        "M=\(marker)\n" + script
    }

    static func makeMarker() -> String {
        "SSHFOXPROBE" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
    }

    /// 字段分隔有两种,都是踩出来的:
    /// - **tmux 自己输出的**(`-F` 格式串)用制表符。tmux 会把格式输出里的控制字符转义成字面的
    ///   `\037` 四个字符(tmux 3.4 实测),0x1F 根本传不出来。制表符是 IFS 空白字符、连续的空字段
    ///   会被 `read` 合并,所以唯一可能为空的前台命令名放在**最后**一个字段。
    /// - **我们自己打印的** pane 行用 ASCII 单元分隔符(0x1F):进程参数可能为空、可能带制表符。
    ///
    /// jobs 段与 `JobTools.statusCommand` 逐字相同(测试守着),这样两边解析共用 `parseStatusOutput`。
    ///
    /// 进程识别看三样:tmux 报的前台命令名、窗格进程的完整参数、它第一个子进程的完整参数。
    /// 只看命令名不够:Claude Code 会把进程标题改成版本号,在 tmux 里显示成 `2.0.14`;
    /// Aider 显示成 `python3`。
    static let script = #"""
    _sec() { printf '\n@@%s %s\n' "$M" "$*"; }
    _sec jobs
    for d in "$HOME"/.sshfox/jobs/*/; do
      [ -d "$d" ] || continue
      id=$(basename "$d")
      if [ -f "$d/exit-code" ]; then
        printf '%s finished %s\n' "$id" "$(cat "$d/exit-code" 2>/dev/null | tr -d ' \n')"
      else
        p=$(cat "$d/pid" 2>/dev/null)
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
          st=$(ps -o stat= -p "$p" 2>/dev/null)
          case "$st" in
            Z*) printf '%s zombie -\n' "$id" ;;
            *) printf '%s running -\n' "$id" ;;
          esac
        else
          printf '%s unknown -\n' "$id"
        fi
      fi
    done 2>/dev/null
    if command -v tmux >/dev/null 2>&1; then
      T=$(printf '\037')
      TAB=$(printf '\t')
      _sec tmux ok
      tmux list-sessions -F "#{session_name}${TAB}#{session_windows}${TAB}#{session_attached}${TAB}#{session_activity}" 2>/dev/null
      tmux list-panes -a -F "#{pane_id}${TAB}#{window_index}.#{pane_index}${TAB}#{pane_pid}${TAB}#{session_name}${TAB}#{pane_current_command}" 2>/dev/null | head -n 200 |
      while IFS="$TAB" read -r pid idx ppid sess cmd; do
        a0=$(ps -o args= -p "$ppid" 2>/dev/null | head -n 1)
        c=$(pgrep -P "$ppid" 2>/dev/null | head -n 1)
        a1=""
        [ -n "$c" ] && a1=$(ps -o args= -p "$c" 2>/dev/null | head -n 1)
        _sec pane
        printf '%s\n' "$pid$T$sess$T$idx$T$cmd$T$a0$T$a1"
        case "$cmd $a0 $a1" in
          *claude*|*codex*|*gemini*|*aider*|*opencode*)
            tmux capture-pane -p -t "$pid" </dev/null 2>/dev/null | sed '/^[[:space:]]*$/d' | tail -n 20 ;;
        esac
      done
    else
      _sec tmux absent
    fi
    _sec end
    """#

    static func fetch(ssh: SSHService) async throws -> ProbeSnapshot {
        let marker = makeMarker()
        let result = try await ssh.run(command(marker: marker), cwd: nil, timeout: 20)
        // 不看退出码:没起过 Job、没开 tmux server 都会让中间某条命令非零退出,
        // 那只代表「没有」,段落照样完整。是否完整由结束标记判断。
        return parse(result.output, marker: marker, checkedAt: Date())
    }

    // MARK: - 解析(纯逻辑)

    static func parse(_ output: String, marker: String, checkedAt: Date) -> ProbeSnapshot {
        var snapshot = ProbeSnapshot(
            checkedAt: checkedAt, jobs: [], tmuxAvailable: false,
            sessions: [], agents: [], complete: false
        )
        let prefix = "@@\(marker) "
        var sections: [(header: [String], body: [String])] = []
        // ⚠️ 不能只按 "\n" 切:Swift 把 "\r\n" 当成**一个**字符,按 "\n" 根本切不开,
        // 带 CRLF 的输出(PTY、某些登录横幅)会整段粘成一行、所有段头都认不出来。
        let lines = output.split(
            omittingEmptySubsequences: false,
            whereSeparator: { $0 == "\n" || $0 == "\r\n" }
        )
        for rawLine in lines {
            let line = String(rawLine).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.hasPrefix(prefix) {
                let header = line.dropFirst(prefix.count).split(separator: " ").map(String.init)
                sections.append((header, []))
            } else if !sections.isEmpty {
                sections[sections.count - 1].body.append(line)
            }
            // 第一个段头之前的内容(登录横幅、motd)直接丢掉。
        }

        // tmux 段的正文是会话列表;每个 pane 段自带字段行与抓屏。
        for (header, body) in sections {
            switch header.first {
            case "jobs":
                let parsed = JobTools.parseStatusOutput(body.joined(separator: "\n"))
                snapshot.jobs = parsed
                    .map { JobStatusEntry(id: $0.key, state: $0.value.state, exitCode: $0.value.exitCode) }
                    .sorted { $0.id < $1.id }
            case "tmux":
                snapshot.tmuxAvailable = header.dropFirst().first == "ok"
                snapshot.sessions = body.compactMap(parseSession)
            case "pane":
                if let agent = parsePane(body) { snapshot.agents.append(agent) }
            case "end":
                snapshot.complete = true
            default:
                continue
            }
        }
        return snapshot
    }

    static let fieldSeparator: Character = "\u{1F}"

    /// 会话行直接来自 tmux 的 `-F` 输出,用制表符分隔(见 `script` 的注释)。
    static func parseSession(_ line: String) -> TmuxSessionInfo? {
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard fields.count >= 4, !fields[0].isEmpty else { return nil }
        return TmuxSessionInfo(
            name: fields[0],
            windows: Int(fields[1]) ?? 0,
            attachedClients: Int(fields[2]) ?? 0,
            lastActivity: TimeInterval(fields[3]).map { Date(timeIntervalSince1970: $0) }
        )
    }

    /// pane 段:第一行是字段,其余是抓下来的屏幕(只有粗筛命中的 pane 才有)。
    /// 不是 agent 的 pane 返回 nil——看板只关心 agent,普通 shell 窗格已经体现在会话列表里。
    static func parsePane(_ body: [String]) -> ExternalAgentInfo? {
        guard let first = body.first else { return nil }
        let fields = first.split(separator: fieldSeparator, omittingEmptySubsequences: false).map(String.init)
        guard fields.count >= 4, fields[0].hasPrefix("%") else { return nil }
        let args = Array(fields.dropFirst(4))
        guard let kind = detectAgent(command: fields[3], args: args) else { return nil }
        let tail = body.dropFirst()
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .suffix(captureLines)
        return ExternalAgentInfo(
            paneID: fields[0],
            sessionName: fields[1],
            paneIndex: fields[2],
            kind: kind,
            state: guessState(Array(tail)),
            screenTail: Array(tail)
        )
    }

    /// 解释器:前台进程是它们时,真正的程序名在第二个参数里(`node /usr/bin/claude`)。
    static let interpreters: Set<String> = ["node", "nodejs", "bun", "deno", "python", "python3"]

    /// 按命令名 / 参数认出是哪个 agent。
    ///
    /// 只看参数的**前两个词**,不在整行里搜子串:`vim claude.md`、`grep codex` 不能算。
    static func detectAgent(command: String, args: [String]) -> ExternalAgentKind? {
        var names = [basename(command)]
        for arg in args {
            let tokens = arg.split(separator: " ").map(String.init)
            guard let head = tokens.first else { continue }
            let program = basename(head)
            names.append(program)
            if isInterpreter(program), tokens.count >= 2 {
                names.append(basename(tokens[1]))
            }
        }
        for name in names {
            for kind in ExternalAgentKind.allCases {
                // codex 的 npm 包装会落成 `codex-x86_64-unknown-linux-musl` 这种名字。
                if name == kind.rawValue || name.hasPrefix(kind.rawValue + "-") {
                    return kind
                }
            }
        }
        return nil
    }

    private static func isInterpreter(_ name: String) -> Bool {
        if interpreters.contains(name) { return true }
        // python3.12 之类。
        return name.hasPrefix("python3.")
    }

    private static func basename(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        // 登录 shell 的 argv[0] 带前导 `-`(`-bash`)。
        let name = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
        return name.hasPrefix("-") ? String(name.dropFirst()) : name
    }

    /// 等输入的特征。只看屏幕最后几行:上面滚动区里的旧提示不算数。
    static let waitingPatterns = [
        "do you want to", "would you like to", "(y/n)", "[y/n]",
        "allow once", "allow always", "approve", "press enter to",
    ]
    /// 执行中的特征(Claude Code / Codex 是「esc to interrupt」,Gemini CLI 是「esc to cancel」)。
    static let workingPatterns = ["esc to interrupt", "esc to cancel", "ctrl+c to interrupt"]

    static func guessState(_ tail: [String]) -> ExternalAgentState {
        guard !tail.isEmpty else { return .unknown }
        let recent = tail.suffix(8).joined(separator: "\n").lowercased()
        if waitingPatterns.contains(where: recent.contains) { return .waitingInput }
        if workingPatterns.contains(where: recent.contains) { return .working }
        return .idle
    }
}

/// `probes.json` 的一行。字典的键是 UUID 时 Codable 会编成扁平数组,读写都别扭,所以显式包一层。
struct HostProbeRecord: Codable {
    var hostID: UUID
    var snapshot: ProbeSnapshot
}
