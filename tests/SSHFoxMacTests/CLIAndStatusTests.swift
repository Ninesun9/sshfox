import XCTest
@testable import SSHFoxMac

final class CLIAndStatusTests: XCTestCase {
    func testBothCLIAdaptersUseStdinAndProposeWithoutExecuting() async throws {
        let program = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: program) }
        let stub = """
        #!/bin/sh
        case "$1" in exec|--print) ;; *) exit 1 ;; esac
        /usr/bin/grep -q '中文测试' || exit 2
        printf '%s' '{"tool":"run_command","arguments":{"command":"date"}}'
        """
        try Data(stub.utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        for cli in LocalCLI.allCases {
            let provider = LocalCLIProvider(command: cli, model: "", executableOverride: program)
            var count = 0
            for try await event in provider.stream(messages: [.user("中文测试")], tools: [["name": "run_command"]]) {
                guard case .toolCalls(let calls) = event else { return XCTFail("应向上层提议工具调用") }
                XCTAssertEqual(calls.first?.function.name, "run_command")
                count += 1
            }
            XCTAssertEqual(count, 1)
        }
    }

    func testProcessStdinAndEarlyCancellation() throws {
        let input = Data("中文参数，保留换行\n第二行".utf8)
        let cat = URL(fileURLWithPath: "/bin/cat")
        let run = CLIProcess()
        XCTAssertEqual(try run.invoke(cat, arguments: [], input: input), input)
        let stopped = CLIProcess()
        stopped.stop()
        XCTAssertThrowsError(try stopped.invoke(cat, arguments: [], input: input)) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testCLIRestrictsBuiltinsAndKeepsModelOneArgument() throws {
        let model = "demo; echo unexpected"
        let codex = LocalCLIProvider(command: .codex, model: model).arguments()
        XCTAssertTrue(codex.contains("--ignore-user-config"))
        XCTAssertTrue(codex.contains("read-only"))
        XCTAssertTrue(codex.contains("shell_tool"))
        XCTAssertTrue(codex.contains(model))
        let claude = LocalCLIProvider(command: .claude, model: "").arguments()
        XCTAssertTrue(claude.contains("--strict-mcp-config"))
        XCTAssertTrue(claude.contains("--safe-mode"))
        XCTAssertEqual(claude[try XCTUnwrap(claude.firstIndex(of: "--tools")) + 1], "")
        XCTAssertFalse(claude.contains("--model"))
    }

    func testOnlyStructuredProposalsForKnownToolsReachRuntime() throws {
        let input = Data(#"{"tool":"run_command","arguments":{"command":"date"}}"#.utf8)
        XCTAssertThrowsError(try LocalCLIProvider.decode(input, allowed: []))
        XCTAssertThrowsError(try LocalCLIProvider.decode(Data("date".utf8), allowed: ["run_command"]))
        let events = try LocalCLIProvider.decode(input, allowed: ["run_command"])
        guard case .toolCalls(let calls) = events.first else { return XCTFail("应交回运行时审批") }
        XCTAssertEqual(calls.first?.function.name, "run_command")
        XCTAssertEqual(calls.first?.function.arguments, #"{"command":"date"}"#)
        let text = try LocalCLIProvider.decode(Data(#"{"text":"已完成"}"#.utf8), allowed: [])
        guard case .delta(let answer) = text.first else { return XCTFail("应返回文本") }
        XCTAssertEqual(answer, "已完成")
    }

    func testMCPGrantRedactionAndImmediateRevocation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        func write<T: Encodable>(_ value: T, _ name: String) throws {
            try JSONEncoder().encode(value).write(to: dir.appendingPathComponent(name))
        }
        let host = SSHHost(name: "不能暴露", hostname: "不能暴露", username: "不能暴露")
        let ws = Workspace(hostID: host.id, name: "不能暴露", remotePath: "/不能暴露")
        let item = TaskRecord(workspaceID: ws.id, title: "不能暴露", status: .waitingApproval)
        let hidden = Workspace(hostID: SSHHost.localID, name: "隐藏", remotePath: "/")
        let second = TaskRecord(workspaceID: hidden.id, title: "隐藏")
        try write([host], "hosts.json")
        try write([ws, hidden], "workspaces.json")
        try write([item, second], "tasks.json")
        let info = ExternalAgentInfo(paneID: "1", sessionName: "不能暴露", paneIndex: "0.1",
                                     kind: .codex, state: .working, screenTail: ["不能暴露"])
        let probe = ProbeSnapshot(checkedAt: Date(), jobs: [], tmuxAvailable: true,
                                  sessions: [], agents: [info], complete: true)
        try write([HostProbeRecord(hostID: host.id, snapshot: probe)], "probes.json")
        var server = StatusMCP(directory: dir)
        func request(_ method: String, _ params: [String: Any]) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "method": method, "params": params
            ])
            let response = try XCTUnwrap(server.reply(to: data))
            return String(decoding: try JSONSerialization.data(withJSONObject: response), as: UTF8.self)
        }
        let call = ["name": "list_task_status"]
        XCTAssertTrue(try request("tools/list", [:]).contains("-32002"))
        XCTAssertTrue(try request("initialize", ["protocolVersion": "2025-11-25"]).contains("sshfox-status"))
        XCTAssertTrue(try request("tools/list", [:]).contains("list_task_status"))
        XCTAssertTrue(try request("tools/call", ["name": "run_command"]).contains("-32602"))
        XCTAssertFalse(try request("tools/call", call).contains(item.id.uuidString))
        try write([host.id], StatusMCP.grantsFile)
        let result = try request("tools/call", call)
        XCTAssertTrue(result.contains("waitingApproval"))
        XCTAssertTrue(result.contains(item.id.uuidString))
        XCTAssertFalse(result.contains(second.id.uuidString))
        XCTAssertFalse(result.contains("不能暴露"))
        let snapshots = try request("tools/call", ["name": "list_run_snapshots"])
        XCTAssertTrue(snapshots.contains("estimatedState"))
        XCTAssertFalse(snapshots.contains("不能暴露"))
        try write([UUID](), StatusMCP.grantsFile)
        XCTAssertFalse(try request("tools/call", call).contains(item.id.uuidString))
    }
}
