import Foundation

/// 用户 SSH 账号里的密文信箱。只负责协调诚实客户端，不能把服务器返回的内容当成授权。
/// head 是唯一提交点。传输检查点期间不持锁；比较版本、更新租约与提交只跨一条命令。
struct ControlStore: Sendable {
    struct Entry: Sendable {
        let revision: UUID
        let bytes: Data
        let active: Bool
    }

    struct Watch: Sendable {
        let revision: UUID
        let active: Bool
        let live: Data?
    }

    enum Failure: LocalizedError {
        case lost, invalid, busy, unavailable, tooLarge

        var errorDescription: String? {
            switch self {
            case .lost: return "任务版本或执行权已变化，请刷新后再操作。"
            case .invalid: return "远端控制记录不完整或格式不正确，操作已停止。"
            case .busy: return "另一台设备正在更新任务，请稍后重试。"
            case .unavailable: return "无法访问远端控制目录，请检查连接、权限与磁盘空间。"
            case .tooLarge: return "控制消息或任务检查点超过传输上限。"
            }
        }
    }

    private let ssh: SSHService
    private let channel: String
    private static let packetLimit = 32 * 1024
    private static let checkpointLimit = 4 * 1024 * 1024
    private static let leaseSeconds = 45

    init(ssh: SSHService, channel: String) {
        self.ssh = ssh
        self.channel = channel
    }

    func list() async throws -> [UUID] {
        let output = try await execute(nil, """
        for d in ????????-????-????-????-????????????; do
          case "$d" in *[!A-F0-9-]*) continue;; esac
          [ -d "$d" ] && [ ! -L "$d" ] && [ -f "$d/head" ] && [ ! -L "$d/head" ] || continue
          printf '%s\\n' "$d"
        done
        """)
        return try output.split(separator: "\n").map {
            guard let id = UUID(uuidString: String($0)) else { throw Failure.invalid }
            return id
        }
    }

    /// 小检查点一趟取回。大检查点按不可变版本名分块读取，任何一次换版都要放弃旧结果。
    func read(_ id: UUID) async throws -> Entry? {
        let output = try await execute(id, """
        [ -n "$rev" ] || exit 0
        file="checkpoint-$rev"
        regular "$file" && [ -f "$file" ] || exit 72
        printf '%s %s %s\\n' "$rev" "$active" "$count"
        if [ "$count" -le \(Self.packetLimit) ]; then base64 < "$file" || exit 72; fi
        """)
        if output.isEmpty { return nil }
        let fields = output.split(separator: "\n", maxSplits: 1)
        guard let header = fields.first else { throw Failure.invalid }
        let parts = header.split(separator: " ")
        guard parts.count == 3, let revision = UUID(uuidString: String(parts[0])),
              ["0", "1"].contains(parts[1]), let size = Int(parts[2]), (1...Self.checkpointLimit).contains(size)
        else { throw Failure.invalid }
        if size <= Self.packetLimit {
            guard fields.count == 2, let bytes = try Self.packet(String(fields[1])), bytes.count == size else {
                throw Failure.invalid
            }
            return Entry(revision: revision, bytes: bytes, active: parts[1] == "1")
        }
        let name = "checkpoint-" + revision.uuidString
        let scope = try directory(id) + "\n[ -f \(name) ] && [ ! -L \(name) ] || exit 72\n"
        let bytes = try await RemoteFile.readInChunks(path: name, expectedCount: size, ssh: ScopedSSH(ssh, scope))
        let state = try await execute(id, """
        [ "$rev" = '\(revision.uuidString)' ] || exit 71
        printf '%s' "$active"
        """)
        guard state == "0" || state == "1" else { throw Failure.invalid }
        return Entry(revision: revision, bytes: bytes, active: state == "1")
    }

    func watch(_ id: UUID) async throws -> Watch? {
        let output = try await execute(id, """
        [ -n "$rev" ] || exit 0
        printf '%s %s\\n' "$rev" "$active"
        if [ "$active" = 1 ]; then packet live; fi
        """)
        if output.isEmpty { return nil }
        let parts = output.split(whereSeparator: \.isWhitespace)
        guard (2...3).contains(parts.count), let revision = UUID(uuidString: String(parts[0])),
              ["0", "1"].contains(parts[1]) else { throw Failure.invalid }
        return Watch(revision: revision, active: parts[1] == "1",
                     live: parts.count == 3 ? try Self.packet(String(parts[2])) : nil)
    }

    func claim(_ id: UUID, previous: UUID?, run: UUID, revision: UUID, bytes: Data) async throws {
        let gate = """
        [ "$active" = 0 ] && [ "$rev" = '\(previous?.uuidString ?? "")' ] || exit 71
        regular live && regular command && rm -f live command || exit 72
        """
        try await commit(id, run: run, revision: revision, bytes: bytes, release: false, gate: gate)
    }

    func publish(_ id: UUID, run: UUID, revision: UUID, bytes: Data, release: Bool) async throws {
        try await commit(id, run: run, revision: revision, bytes: bytes, release: release, gate: Self.owns(run))
    }

    /// 一趟 SSH 完成续租、提交动态输出和接收最新指令。指令由执行端按签名和随机数去重。
    func pulse(_ id: UUID, run: UUID, live: Data) async throws -> Data? {
        let output = try await execute(id, """
        \(Self.owns(run))
        \(try Self.putPacket(live, file: "live"))
        publish "$rev" "$owner" "$((now + \(Self.leaseSeconds)))" "$count"
        packet command
        """)
        return try Self.packet(output)
    }

    func command(_ id: UUID, run: UUID, bytes: Data) async throws {
        _ = try await execute(id, """
        \(Self.owns(run))
        \(try Self.putPacket(bytes, file: "command"))
        """)
    }

    // MARK: - 提交

    private static func owns(_ run: UUID) -> String {
        "[ \"$active\" = 1 ] && [ \"$owner\" = '\(run.uuidString)' ] || exit 71"
    }

    private static func packet(_ text: String) throws -> Data? {
        if text.isEmpty { return nil }
        guard let bytes = Data(base64Encoded: text.filter { !$0.isWhitespace }),
              !bytes.isEmpty, bytes.count <= packetLimit else { throw Failure.invalid }
        return bytes
    }

    private static func putPacket(_ bytes: Data, file: String) throws -> String {
        guard !bytes.isEmpty, bytes.count <= packetLimit else { throw Failure.tooLarge }
        return """
        regular \(file) || exit 72
        printf '%s' '\(bytes.base64EncodedString())' > "$temp" && mv -f "$temp" \(file) || exit 70
        """
    }

    private func commit(_ id: UUID, run: UUID, revision: UUID, bytes: Data, release: Bool, gate: String) async throws {
        guard !bytes.isEmpty, bytes.count <= Self.checkpointLimit else { throw Failure.tooLarge }
        let stage = ".upload-" + UUID().uuidString
        let next = "checkpoint-" + revision.uuidString
        let large = bytes.count > Self.packetLimit
        let prepare: String
        if large {
            let base = try directory(id)
            prepare = """
            [ -d \(stage) ] && [ ! -L \(stage) ] && [ -f \(stage)/data ] && [ ! -L \(stage)/data ] || exit 72
            mv \(stage)/data "$temp" && rmdir \(stage) || exit 70
            """
            _ = try await execute(id, "mkdir -m 700 \(stage) || exit 70", locked: false)
            let scoped = ScopedSSH(ssh, base + "\n[ ! -L \(stage) ] && cd \(stage) || exit 72\n")
            do {
                try await RemoteFile.write(data: bytes, to: "data", ssh: scoped, scratch: ".")
            } catch {
                await cleanup(id, stage: stage)
                throw error
            }
        } else {
            prepare = """
            blob='\(bytes.base64EncodedString())'
            (printf '%s' "$blob" | base64 -d 2>/dev/null || printf '%s' "$blob" | base64 -D) > "$temp" || exit 70
            """
        }
        do {
            _ = try await execute(id, """
            [ "$rev" != '\(revision.uuidString)' ] && [ ! -e \(next) ] && [ ! -L \(next) ] || exit 71
            \(gate)
            \(prepare)
            [ "$(wc -c < "$temp" | tr -d ' ')" = '\(bytes.count)' ] || exit 72
            mv "$temp" \(next) || exit 70
            publish '\(revision.uuidString)' '\(run.uuidString)' "\(release ? "0" : "$((now + \(Self.leaseSeconds)))")" '\(bytes.count)'
            if [ -n "$rev" ]; then rm -f "checkpoint-$rev" 2>/dev/null || :; fi
            """)
        } catch {
            if large { await cleanup(id, stage: stage) }
            throw error
        }
    }

    private func cleanup(_ id: UUID, stage: String) async {
        _ = try? await execute(id, """
        if [ -d \(stage) ] && [ ! -L \(stage) ]; then rm -f \(stage)/data; rmdir \(stage); fi
        """, locked: false)
    }

    // MARK: - 远端目录与短锁

    private func directory(_ id: UUID?) throws -> String {
        guard channel.utf8.count == 64, channel.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw Failure.invalid }
        return """
        umask 077
        export LC_ALL=C
        unset CDPATH
        case "$HOME" in /*) ;; *) exit 70;; esac
        [ "$HOME" != / ] && cd "$HOME" || exit 70
        for component in .sshfox control-v1 \(channel) \(id?.uuidString ?? ""); do
          [ ! -L "$component" ] && { [ -d "$component" ] || mkdir -p -m 700 "$component"; } || exit 70
          [ ! -L "$component" ] && cd -P "$component" || exit 70
          if [ "$component" != .sshfox ]; then chmod 700 . || exit 70; fi
        done
        """
    }

    private static let lock = """
    retries=0
    until mkdir .lock 2>/dev/null; do
      retries=$((retries + 1))
      [ "$retries" -lt 20 ] || exit 73
      sleep 0.05
    done
    trap 'rm -f "$temp"; rmdir .lock' EXIT
    trap 'exit 70' HUP INT TERM
    set -C
    regular() { [ ! -L "$1" ] && { [ ! -e "$1" ] || [ -f "$1" ]; }; }
    packet() {
      regular "$1" || exit 72
      if [ -f "$1" ]; then
        [ -s "$1" ] && [ "$(wc -c < "$1")" -le 43692 ] && cat "$1" || exit 72
      fi
    }
    publish() {
      printf '%s %s %s %s\\n' "$1" "$2" "$3" "$4" > "$temp" && mv -f "$temp" head || exit 70
    }
    valid_id() {
      case "$1" in *[!0-9A-F-]*) return 1;; ????????-????-????-????-????????????) return 0;; *) return 1;; esac
    }
    now=$(date +%s) || exit 70
    rev='' owner='' active=0
    regular head || exit 72
    if [ -f head ]; then
      [ "$(wc -c < head)" -le 110 ] && read -r rev owner expiry count extra < head || exit 72
      valid_id "$rev" && valid_id "$owner" && [ -z "$extra" ] || exit 72
      case "$expiry$count" in *[!0-9]*) exit 72;; esac
      [ "$expiry" -ge 0 ] && [ "$count" -gt 0 ] && [ "$count" -le \(checkpointLimit) ] || exit 72
      [ -f "checkpoint-$rev" ] && [ ! -L "checkpoint-$rev" ] || exit 72
      if [ "$expiry" -gt "$now" ]; then active=1; fi
    fi
    """

    private func execute(_ id: UUID?, _ body: String, locked: Bool = true) async throws -> String {
        try Task.checkCancellation()
        let token = UUID().uuidString
        let script = """
        \(try directory(id))
        temp='.tmp-\(token)'
        \(id != nil && locked ? Self.lock : "")
        \(body)
        """
        // SSH 登录提示不能混进密文，空回复也必须有结束标记，截断不按“没有检查点”处理。
        let begin = "__BEGIN_\(token)__"
        let end = "__END_\(token)__"
        let command = "printf '%s' '\(begin)' && sh -c " + shellQuoted(script) + " && printf '%s' '\(end)'"
        let response = try await ssh.run(command, cwd: nil, timeout: 15)
        switch response.exitCode {
        case 0:
            guard let start = response.output.range(of: begin)?.upperBound,
                  response.output[start...].hasSuffix(end) else { throw Failure.invalid }
            return response.output[start...].dropLast(end.count).trimmingCharacters(in: .whitespacesAndNewlines)
        case 71: throw Failure.lost
        case 72: throw Failure.invalid
        case 73: throw Failure.busy
        default: throw Failure.unavailable
        }
    }

    /// 复用 RemoteFile，每个分块命令都重新核对路径，绝不把服务器回传的目录拼进命令。
    private final class ScopedSSH: SSHService {
        let base: SSHService
        let prefix: String
        init(_ base: SSHService, _ prefix: String) {
            self.base = base
            self.prefix = prefix
        }
        func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult {
            try Task.checkCancellation()
            return try await base.run("sh -c " + shellQuoted(prefix + command), cwd: nil, timeout: timeout)
        }
        func runTerminal(inputs: AsyncStream<TerminalInput>, onOutput: @escaping @Sendable (Data) async -> Void) async throws {
            throw Failure.invalid
        }
        func disconnect() async {}
    }
}
