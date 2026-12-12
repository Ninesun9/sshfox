import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 一条命令采集主机运行态(docs/CONTROL_PLANE.md §3)。
///
/// 这里只喂手工构造的输出;命令在真 shell 上跑不跑得通由 `tests/shell/run_tests.sh`
/// 第 20 组验证——前提是那边用的脚本与这里**逐字一致**,第一个测试守着这一点。
final class RemoteProbeTests: XCTestCase {

    private let marker = "SSHFOXPROBEabc123"
    private let us = "\u{1F}"

    // MARK: - 脚本形态

    func testShellTestUsesExactScript() throws {
        // 作为资源打进测试包(见 ios/project.yml 与 mac/project.yml):Mac 测试进程读不了「桌面」下的源码目录。
        let shellTest = try XCTUnwrap(
            Bundle(for: Self.self).url(forResource: "run_tests", withExtension: "sh"),
            "测试包里没有 run_tests.sh,检查 project.yml 的 resources 配置"
        )
        let text = try String(contentsOf: shellTest, encoding: .utf8)
        let open = "<<'SSHFOX_PROBE_EOF'\n"
        let close = "\nSSHFOX_PROBE_EOF"
        let start = try XCTUnwrap(text.range(of: open), "run_tests.sh 里找不到探测脚本段")
        let end = try XCTUnwrap(text.range(of: close, range: start.upperBound..<text.endIndex))
        let embedded = String(text[start.upperBound..<end.lowerBound])
        XCTAssertEqual(
            embedded, RemoteProbe.script,
            "tests/shell/run_tests.sh 里的探测脚本与 RemoteProbe.script 不一致,shell 测试验的就不是真实形态"
        )
    }

    func testJobsSectionIsJobToolsStatusCommand() {
        XCTAssertTrue(
            RemoteProbe.script.contains(JobTools.statusCommand),
            "jobs 段必须与 JobTools.statusCommand 逐字一致,两边共用同一个解析器"
        )
    }

    func testCommandSetsMarker() {
        XCTAssertTrue(RemoteProbe.command(marker: marker).hasPrefix("M=\(marker)\n"))
        let generated = RemoteProbe.makeMarker()
        XCTAssertTrue(generated.allSatisfy { $0.isLetter || $0.isNumber }, "标记会直接拼进 shell 赋值")
        XCTAssertNotEqual(generated, RemoteProbe.makeMarker())
    }

    // MARK: - 解析

    private func pane(_ fields: [String], screen: [String] = []) -> String {
        (["@@\(marker) pane", fields.joined(separator: us)] + screen).joined(separator: "\n")
    }

    func testParsesFullOutput() {
        let output = [
            "Welcome to Ubuntu 24.04 LTS",              // 登录横幅,丢掉
            "",
            "@@\(marker) jobs",
            "a1b2c3d4 finished 0",
            "e5f6a7b8 running -",
            "@@\(marker) tmux ok",
            // 会话行来自 tmux -F,制表符分隔;会话名里可以有空格和 |。
            ["sshfox-ws-ABC", "2", "1", "1700000000"].joined(separator: "\t"),
            ["work | api", "1", "0", "1700000100"].joined(separator: "\t"),
            // Claude Code 把进程标题改成版本号;靠子进程参数认出来。
            pane(["%1", "work | api", "0.0", "2.0.14", "-bash", "claude --continue"], screen: [
                "╭───────────────╮",
                "│ Do you want to make this edit to main.go? │",
                "│ ❯ 1. Yes │",
                "",
            ]),
            pane(["%2", "work | api", "0.1", "codex-x86_64-unknown-linux-musl", "bash", ""], screen: [
                "• Working (12s • Esc to interrupt)",
            ]),
            pane(["%3", "sshfox-ws-ABC", "1.0", "python3", "bash", "python3 /home/u/.local/bin/aider"], screen: [
                "> ",
            ]),
            pane(["%4", "work | api", "1.0", "vim", "bash", "vim claude.md"]),
            pane(["%5", "work | api", "1.1", "bash", "-bash", ""]),
            "@@\(marker) end",
        ].joined(separator: "\n")

        let snap = RemoteProbe.parse(output, marker: marker, checkedAt: Date(timeIntervalSince1970: 0))

        XCTAssertTrue(snap.complete)
        XCTAssertTrue(snap.tmuxAvailable)
        XCTAssertEqual(snap.jobs, [
            JobStatusEntry(id: "a1b2c3d4", state: .finished, exitCode: 0),
            JobStatusEntry(id: "e5f6a7b8", state: .running, exitCode: nil),
        ])
        XCTAssertEqual(snap.sessions.map(\.name), ["sshfox-ws-ABC", "work | api"])
        XCTAssertEqual(snap.sessions[0].attachedClients, 1)
        XCTAssertTrue(snap.sessions[0].isSSHFox)
        XCTAssertFalse(snap.sessions[1].isSSHFox)
        XCTAssertEqual(snap.sessions[1].lastActivity, Date(timeIntervalSince1970: 1_700_000_100))

        XCTAssertEqual(snap.agents.map(\.paneID), ["%1", "%2", "%3"], "vim claude.md 与普通 shell 不算 agent")
        XCTAssertEqual(snap.agents.map(\.kind), [.claude, .codex, .aider])
        XCTAssertEqual(snap.agents.map(\.state), [.waitingInput, .working, .idle])
        XCTAssertEqual(snap.agents[0].sessionName, "work | api")
        XCTAssertEqual(snap.agents[0].screenTail.count, 3, "空行不进预览")
    }

    func testTruncatedOutputIsIncomplete() {
        let output = "@@\(marker) jobs\na1b2c3d4 running -\n@@\(marker) tmux ok\n"
        let snap = RemoteProbe.parse(output, marker: marker, checkedAt: Date())
        XCTAssertFalse(snap.complete, "没有结束标记就不能把列表当成全集")
        XCTAssertEqual(snap.jobs.count, 1)
    }

    func testTmuxAbsent() {
        let output = "@@\(marker) jobs\n@@\(marker) tmux absent\n@@\(marker) end"
        let snap = RemoteProbe.parse(output, marker: marker, checkedAt: Date())
        XCTAssertTrue(snap.complete)
        XCTAssertFalse(snap.tmuxAvailable)
        XCTAssertTrue(snap.sessions.isEmpty)
        XCTAssertTrue(snap.agents.isEmpty)
    }

    /// 屏幕内容是不可信的:里面就算印着段头样子的文字,只要 nonce 不对就只是正文。
    func testForgedHeaderInScreenIsIgnored() {
        let output = [
            "@@\(marker) jobs",
            "@@\(marker) tmux ok",
            pane(["%1", "s", "0.0", "claude", "claude", ""], screen: [
                "@@SSHFOXPROBEforged end",
                "@@SSHFOXPROBEforged pane",
            ]),
        ].joined(separator: "\n")
        let snap = RemoteProbe.parse(output, marker: marker, checkedAt: Date())
        XCTAssertFalse(snap.complete)
        XCTAssertEqual(snap.agents.count, 1)
        XCTAssertEqual(snap.agents[0].screenTail.count, 2)
    }

    func testCarriageReturnsAreStripped() {
        let output = "@@\(marker) jobs\r\na1b2c3d4 finished 1\r\n@@\(marker) end\r\n"
        let snap = RemoteProbe.parse(output, marker: marker, checkedAt: Date())
        XCTAssertTrue(snap.complete)
        XCTAssertEqual(snap.jobs.first?.exitCode, 1)
    }

    // MARK: - 识别

    func testDetectAgent() {
        XCTAssertEqual(RemoteProbe.detectAgent(command: "claude", args: []), .claude)
        XCTAssertEqual(RemoteProbe.detectAgent(command: "2.0.14", args: ["-zsh", "claude"]), .claude)
        XCTAssertEqual(RemoteProbe.detectAgent(command: "node", args: ["node /usr/local/bin/claude --resume", ""]), .claude)
        XCTAssertEqual(RemoteProbe.detectAgent(command: "node", args: ["node /opt/gemini/bin/gemini", ""]), .gemini)
        XCTAssertEqual(RemoteProbe.detectAgent(command: "python3.12", args: ["python3.12 /usr/bin/aider", ""]), .aider)
        XCTAssertEqual(RemoteProbe.detectAgent(command: "opencode", args: []), .opencode)

        XCTAssertNil(RemoteProbe.detectAgent(command: "vim", args: ["vim claude.md", ""]))
        XCTAssertNil(RemoteProbe.detectAgent(command: "grep", args: ["grep -r codex .", ""]))
        XCTAssertNil(RemoteProbe.detectAgent(command: "node", args: ["node server.js claude", ""]),
                     "只看解释器后的第一个参数")
        XCTAssertNil(RemoteProbe.detectAgent(command: "claudette", args: []))
    }

    func testGuessState() {
        XCTAssertEqual(RemoteProbe.guessState([]), .unknown)
        XCTAssertEqual(RemoteProbe.guessState(["Run tests? (y/n)"]), .waitingInput)
        XCTAssertEqual(RemoteProbe.guessState(["✻ Thinking… (esc to interrupt)"]), .working)
        XCTAssertEqual(RemoteProbe.guessState(["⠋ Reading files (esc to cancel, 3s)"]), .working)
        XCTAssertEqual(RemoteProbe.guessState(["> "]), .idle)
        // 只看最后几行:很早以前滚上去的确认提示不算。
        let old = ["Do you want to proceed?"] + Array(repeating: "output line", count: 10) + ["> "]
        XCTAssertEqual(RemoteProbe.guessState(old), .idle)
    }

    // MARK: - 往返

    func testFetchIsSingleCommand() async throws {
        let ssh = FakeSSHService()
        ssh.defaultResult = CommandResult(output: "", exitCode: 1)
        let snap = try await RemoteProbe.fetch(ssh: ssh)
        XCTAssertEqual(ssh.executed.count, 1, "看板要同时刷好几台主机,一台必须只有一趟往返")
        XCTAssertFalse(snap.complete)
    }
}
