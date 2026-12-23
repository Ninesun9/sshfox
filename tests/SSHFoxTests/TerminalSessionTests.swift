import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// `TerminalSession` 引导命令的构造测试。
///
/// 这段字符串会被原样喂进远端 shell,拼错的后果不是编译失败而是**终端打不开**,
/// 而且只在真机上才看得见。所以这里逐条钉死它的形状。
final class TerminalSessionTests: XCTestCase {

    @MainActor
    func testCancelledSessionIgnoresOutputFromIndependentTask() async {
        let started = AsyncStream<Void>.makeStream()
        let run = TerminalSession.start(
            service: EchoTerminal(started: started.continuation), inputs: AsyncStream.makeStream(),
            bootstrap: "", endMessage: "结束",
            onOutput: { _ in XCTFail("会话取消后仍收到输出") },
            onDisconnect: { _ in XCTFail("会话取消后仍收到断线提示") }
        )
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        run.cancel()
        await run.value
    }

    @MainActor
    func testSharedTerminalQueuesResizeBeforeBootstrapAndReportsExit() async {
        let inputs = AsyncStream<TerminalInput>.makeStream()
        inputs.continuation.yield(.resize(columns: 80, rows: 24))
        var events: [String] = []
        let run = TerminalSession.start(
            service: EchoTerminal(), inputs: inputs, bootstrap: "接入", endMessage: "结束",
            onOutput: { events.append(String(decoding: $0, as: UTF8.self)) },
            onDisconnect: { events.append($0) }
        )
        inputs.continuation.finish()
        await run.value
        XCTAssertEqual(events, ["80x24", "接入", "结束"])
    }

    @MainActor
    func testTerminalCancellationDoesNotReportDisconnect() async {
        let inputs = AsyncStream<TerminalInput>.makeStream()
        let run = TerminalSession.start(
            service: EchoTerminal(), inputs: inputs, bootstrap: "", endMessage: "结束",
            onOutput: { _ in XCTFail("不应收到输出") },
            onDisconnect: { _ in XCTFail("主动停止不应报断线") }
        )
        run.cancel()
        await run.value
    }

    func testRemoteLinksOnlyAllowWebSchemes() {
        for link in ["https://example.org", "HTTP://example.org"] {
            XCTAssertEqual(RemoteTerminalOutput.webURL(link), URL(string: link))
        }
        for link in ["file:///tmp/log", "ssh://example.org", "custom:open", "/relative"] {
            XCTAssertNil(RemoteTerminalOutput.webURL(link))
        }
    }

    // MARK: - 会话名

    func testWorkspaceSessionNameIsShortAndStable() {
        let id = UUID(uuidString: "3F2B1A0C-1111-2222-3333-444455556666")!
        XCTAssertEqual(TerminalSession.name(workspaceID: id), "sshfox-ws-3f2b1a0c")
        // 同一个工作区必须每次都算出同一个名字,否则重连会开出一个新会话,
        // 上一次跑的命令就找不回来了——那正是这个功能要解决的问题。
        XCTAssertEqual(
            TerminalSession.name(workspaceID: id),
            TerminalSession.name(workspaceID: id)
        )
    }

    func testDifferentWorkspacesGetDifferentSessions() {
        let a = TerminalSession.name(workspaceID: UUID())
        let b = TerminalSession.name(workspaceID: UUID())
        XCTAssertNotEqual(a, b)
    }

    func testNoWorkspaceFallsBackToSharedSession() {
        XCTAssertEqual(TerminalSession.name(workspaceID: nil), "sshfox-main")
    }

    /// tmux 不允许会话名里出现 `.` 和 `:`。UUID 去掉连字符后是纯十六进制,
    /// 但这条断言要留着——将来有人改成用工作区名字当会话名,这里会立刻拦住。
    func testSessionNameHasNoTmuxReservedCharacters() {
        for _ in 0..<50 {
            let name = TerminalSession.name(workspaceID: UUID())
            XCTAssertFalse(name.contains("."), "会话名不能含 '.':\(name)")
            XCTAssertFalse(name.contains(":"), "会话名不能含 ':':\(name)")
            XCTAssertFalse(name.contains(" "), "会话名不能含空格:\(name)")
        }
    }

    // MARK: - 引导命令

    func testBootstrapAttachesOrCreatesNamedSession() {
        let cmd = TerminalSession.bootstrapCommand(sessionName: "sshfox-main", startDirectory: nil)

        // `-A`:有就接上、没有就新建。少了它,第二次进来会因为同名会话已存在而失败。
        XCTAssertTrue(cmd.contains("new-session -A -s 'sshfox-main'"), cmd)
        // `exec`:让 tmux 顶替登录 shell,退出 tmux 时连接干净结束。
        XCTAssertTrue(cmd.contains("exec tmux"), cmd)
        // `-u`:服务器 locale 不是 UTF-8 时中文和框线字符不花。
        XCTAssertTrue(cmd.contains("tmux -u"), cmd)
        // 鼠标模式:进 tmux 后滚动由它接管,不开的话滑动滚屏会失灵。
        XCTAssertTrue(cmd.contains("set -g mouse on"), cmd)
        // 必须以换行结尾,否则这行命令只是被打进提示符、不会执行。
        XCTAssertTrue(cmd.hasSuffix("\n"), "引导命令必须以换行结尾")
    }

    /// 没装 tmux 的机器要落回普通 shell,不能把终端搞成打不开。
    func testBootstrapDegradesWhenTmuxMissing() {
        let cmd = TerminalSession.bootstrapCommand(sessionName: "sshfox-main", startDirectory: nil)
        XCTAssertTrue(cmd.contains("command -v tmux"), cmd)
        // 降级路径末尾要 clear,擦掉 shell 回显的这行命令。
        XCTAssertTrue(cmd.contains("; fi; clear"), cmd)
    }

    func testStartDirectoryIsPassedOnlyWhenPresent() {
        let without = TerminalSession.bootstrapCommand(sessionName: "s", startDirectory: nil)
        XCTAssertFalse(without.contains(" -c "), without)

        let with = TerminalSession.bootstrapCommand(sessionName: "s", startDirectory: "/srv/app")
        XCTAssertTrue(with.contains("-c '/srv/app'"), with)

        // 空字符串等同于没有,不能拼出一个 `-c ''`——那会让 tmux 以为要用空目录。
        let empty = TerminalSession.bootstrapCommand(sessionName: "s", startDirectory: "")
        XCTAssertFalse(empty.contains(" -c "), empty)
    }

    /// 路径里的空格和单引号是最容易拼炸的地方。
    /// `/srv/my app` 不加引号会被 shell 拆成两个参数,tmux 直接报错。
    func testPathsWithSpacesAndQuotesAreQuoted() {
        let spaced = TerminalSession.bootstrapCommand(
            sessionName: "s", startDirectory: "/srv/my app"
        )
        XCTAssertTrue(spaced.contains("-c '/srv/my app'"), spaced)

        let quoted = TerminalSession.bootstrapCommand(
            sessionName: "s", startDirectory: "/srv/it's here"
        )
        // 单引号串里的单引号要转义成 '\'' 才能闭合再续上。
        XCTAssertTrue(quoted.contains(#"-c '/srv/it'\''s here'"#), quoted)
    }

    /// 从 Workspace 直接算的那条便捷入口,要和分开传参的结果一致。
    func testWorkspaceConvenienceMatchesExplicitArguments() {
        let workspace = Workspace(
            hostID: UUID(), name: "demo", remotePath: "/srv/demo", gitRoot: nil
        )
        XCTAssertEqual(
            TerminalSession.bootstrapCommand(workspace: workspace),
            TerminalSession.bootstrapCommand(
                sessionName: TerminalSession.name(workspaceID: workspace.id),
                startDirectory: "/srv/demo"
            )
        )
    }
}

private final class EchoTerminal: SSHService {
    let started: AsyncStream<Void>.Continuation?
    init(started: AsyncStream<Void>.Continuation? = nil) { self.started = started }

    func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult {
        throw SSHServiceError.notConnected
    }

    func runTerminal(inputs: AsyncStream<TerminalInput>, onOutput: @escaping @Sendable (Data) async -> Void) async throws {
        if let started {
            started.yield(())
            do { try await Task.sleep(for: .seconds(5)) } catch {
                await Task.detached { await onOutput(Data("迟到".utf8)) }.value
            }
            return
        }
        for await input in inputs {
            switch input {
            case .resize(let columns, let rows): await onOutput(Data("\(columns)x\(rows)".utf8))
            case .data(let data): await onOutput(data)
            }
        }
    }

    func disconnect() async {}
}
