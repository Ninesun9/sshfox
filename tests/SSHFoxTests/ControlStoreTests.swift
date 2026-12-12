#if os(macOS)
import XCTest
@testable import SSHFoxMac

/// 每个测试只用独立的临时 HOME，走和 SSH 上一致的 shell 命令，不依赖用户的服务器。
final class ControlStoreTests: XCTestCase {
    private final class IsolatedSSH: SSHService {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("relay ' " + UUID().uuidString)
        let local = LocalExecService()
        let channel = String(repeating: "ab", count: 32)
        var store: ControlStore { .init(ssh: self, channel: channel) }

        init() throws {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        }
        deinit { try? FileManager.default.removeItem(at: home) }
        func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult {
            try await local.run("export HOME=\(shellQuoted(home.path)) && (\n\(command)\n)", cwd: cwd, timeout: timeout)
        }
        func runTerminal(inputs: AsyncStream<TerminalInput>, onOutput: @escaping @Sendable (Data) async -> Void) async throws {}
        func disconnect() async {}
        func directory(_ id: UUID) -> URL {
            home.appendingPathComponent(".sshfox/control-v1/\(channel)/\(id.uuidString)")
        }
    }

    func testRelayAndOwnershipChanges() async throws {
        let service = try IsolatedSSH()
        let store = service.store
        let id = UUID(), run = UUID(), revision = UUID(), next = UUID()
        let initial = try await store.read(id)
        XCTAssertNil(initial)
        try await store.claim(id, previous: nil, run: run, revision: revision, bytes: Data([0, 255, 128]))
        let ids = try await store.list()
        XCTAssertEqual(ids, [id])
        let entry = try await store.read(id)
        XCTAssertEqual(entry?.bytes, Data([0, 255, 128]))
        XCTAssertEqual(entry?.active, true)
        let live = Data(repeating: 0xff, count: 32 * 1024)
        let message = Data("确认".utf8)
        try await store.command(id, run: run, bytes: message)
        for _ in 0..<2 {
            let reply = try await store.pulse(id, run: run, live: live)
            XCTAssertEqual(reply, message)
        }
        let watched = try await store.watch(id)
        XCTAssertEqual(watched?.live, live)
        XCTAssertEqual(watched?.revision, revision)
        try await store.publish(id, run: run, revision: next, bytes: Data([1]), release: true)
        let released = try await store.watch(id)
        XCTAssertEqual(released?.active, false)
        do {
            try await store.claim(id, previous: revision, run: UUID(), revision: UUID(), bytes: Data([2]))
            XCTFail("旧版检查点不能接管")
        } catch ControlStore.Failure.lost {}
        let newRun = UUID()
        try await store.claim(id, previous: next, run: newRun, revision: UUID(), bytes: Data([2]))
        let reset = try await store.watch(id)
        XCTAssertNil(reset?.live)
        let staleCommand = try await store.pulse(id, run: newRun, live: Data([3]))
        XCTAssertNil(staleCommand)
        do {
            try await store.command(id, run: run, bytes: message)
            XCTFail("接管后不能再对旧轮次发指令")
        } catch ControlStore.Failure.lost {}
    }

    func testOnlyOneConcurrentClaimAndExpiredRunCannotRenew() async throws {
        let service = try IsolatedSSH()
        let store = service.store
        let id = UUID(), revision = UUID()
        let winners = try await withThrowingTaskGroup(of: UUID?.self) { group in
            for _ in 0..<3 {
                group.addTask {
                    let run = UUID()
                    do {
                        try await store.claim(id, previous: nil, run: run, revision: revision, bytes: Data([1]))
                        return run
                    } catch ControlStore.Failure.lost { return nil }
                }
            }
            var result: [UUID] = []
            for try await winner in group { if let winner { result.append(winner) } }
            return result
        }
        XCTAssertEqual(winners.count, 1)
        let winner = try XCTUnwrap(winners.first)
        // 不让单测睡满一个租期，直接把服务端时钟记录拨回过去。
        try "\(revision.uuidString) \(winner.uuidString) 1 1\n".write(
            to: service.directory(id).appendingPathComponent("head"), atomically: true, encoding: .utf8)
        do {
            _ = try await store.pulse(id, run: winner, live: Data([1]))
            XCTFail("到期的执行端不能复活")
        } catch ControlStore.Failure.lost {}
        try await store.claim(id, previous: revision, run: UUID(), revision: UUID(), bytes: Data([2]))
        do {
            try await store.publish(id, run: winner, revision: UUID(), bytes: Data([3]), release: false)
            XCTFail("旧执行端不能盖掉新结果")
        } catch ControlStore.Failure.lost {}
    }

    func testLargeEncryptedCheckpointAndFailedPublishCleanup() async throws {
        let ssh = try IsolatedSSH()
        let store = ssh.store
        let bytes = Data((0..<201_123).map { UInt8(truncatingIfNeeded: $0) })
        let id = UUID(), run = UUID(), revision = UUID()
        try await store.claim(id, previous: nil, run: run, revision: revision, bytes: bytes)
        do {
            try await store.publish(id, run: UUID(), revision: UUID(), bytes: bytes, release: false)
            XCTFail("不得覆盖另一个执行端的检查点")
        } catch ControlStore.Failure.lost {}
        let record = try await store.read(id)
        XCTAssertEqual(record?.revision, revision)
        XCTAssertEqual(record?.bytes, bytes)
        let files = try FileManager.default.contentsOfDirectory(atPath: ssh.directory(id).path)
        XCTAssertEqual(Set(files), ["head", "checkpoint-\(revision.uuidString)"])
    }

    func testConcurrentHeartbeatCannotRollBackPublishedVersion() async throws {
        let ssh = try IsolatedSSH()
        let store = ssh.store
        let id = UUID(), run = UUID(), next = UUID()
        try await store.claim(id, previous: nil, run: run, revision: UUID(), bytes: Data([1]))
        let message = Data([3])
        try await store.command(id, run: run, bytes: message)
        async let heartbeat = store.pulse(id, run: run, live: Data([4]))
        try await store.publish(id, run: run, revision: next, bytes: Data([2]), release: false)
        let reply = try await heartbeat
        XCTAssertEqual(reply, message)
        let actual = try await store.read(id)
        XCTAssertEqual(actual?.revision, next)
        XCTAssertEqual(actual?.bytes, Data([2]))
        XCTAssertEqual(actual?.active, true)
    }

    /// 真实配对密钥、真实密文和真实 shell；只替换服务器 HOME，不接入任何外部模型。
    func testPairedApprovalAndOfflineTakeover() async throws {
        let ssh = try IsolatedSSH()
        var mac = SSHHost(name: "主机", hostname: "relay.invalid", username: "dev")
        mac.hostPublicKeys = ["测试服务器公钥"]
        var phone = mac
        phone.id = UUID()
        let a = try ControlPair.Invitation(host: mac)
        let b = try ControlPair.Invitation(host: phone)
        let sender = try a.match(b.code), recipient = try b.match(a.code)
        let desktop = ControlLink(pair: sender, store: ControlStore(ssh: ssh, channel: sender.channel), hostID: mac.id)
        let mobile = ControlLink(pair: recipient, store: ControlStore(ssh: ssh, channel: recipient.channel), hostID: phone.id)
        let id = UUID(), cwd = "/srv/project"
        let arguments = #"{"command":"git status"}"#
        let call = ToolCallPayload(id: "call-a", function: .init(name: "run_command", arguments: arguments))
        let record = RemoteTaskStore.Record(
            taskID: id, title: "查询项目状态", status: TaskStatus.paused.rawValue,
            workspacePath: cwd, workspaceName: "项目", updatedAt: Date(), deviceLabel: "Mac",
            messages: [.user("查看改动"), .assistant(nil, toolCalls: [call])]
        )
        var initial = ControlFrame(owner: sender.localID, record: record)
        initial.approval = ApprovalRequest(id: call.id, toolName: call.function.name, preview: "git status",
                                          cwd: cwd, risk: .medium, reason: "运行命令需要审批")
        initial.arguments = arguments
        let sealed = try initial.encoded(sender)
        XCTAssertNil(sealed.range(of: Data("git status".utf8)))
        try await desktop.store.claim(id, previous: nil, run: initial.run, revision: initial.revision, bytes: sealed)
        let snapshot = try await mobile.read(id)
        let received = try XCTUnwrap(snapshot)
        XCTAssertFalse(received.mine)
        XCTAssertEqual(received.approval?.preview, "git status")
        let approval = ControlMessage(frame: received, action: .approve)
        try await mobile.store.command(id, run: received.run, bytes: mobile.seal(approval))
        let live = try sender.seal(Data("进度".utf8), context: "live/1/\(id)/\(initial.run)")
        let packet = try await desktop.store.pulse(id, run: initial.run, live: live)
        let command = try XCTUnwrap(packet)
        let verified = try desktop.open(command, for: initial)
        XCTAssertTrue(verified.matches(initial, now: Date()))
        var altered = initial
        altered.arguments = #"{"command":"git diff"}"#
        XCTAssertFalse(verified.matches(altered, now: Date()))
        altered.record.taskID = UUID()
        XCTAssertThrowsError(try desktop.open(command, for: altered))

        // 模拟原设备断网直至到期，手机基于亲自核对的同一版本接管。
        let head = ssh.home.appendingPathComponent(".sshfox/control-v1/\(sender.channel)/\(id.uuidString)/head")
        try "\(initial.revision) \(initial.run) 1 \(sealed.count)\n".write(to: head, atomically: true, encoding: .utf8)
        var next = received
        next.owner = recipient.localID
        next.run = UUID()
        next.revision = UUID()
        try await mobile.store.claim(id, previous: received.revision, run: next.run,
                                     revision: next.revision, bytes: next.encoded(recipient))
        XCTAssertFalse(verified.matches(next, now: Date()))
        do {
            _ = try await desktop.store.pulse(id, run: initial.run, live: live)
            XCTFail("过期的原设备不能复活")
        } catch ControlStore.Failure.lost {}
        let restored = try await desktop.read(id)
        XCTAssertEqual(restored?.owner, recipient.localID)
        XCTAssertEqual(restored?.record.messages, record.messages)
    }

    func testRejectsBadChannelOversizeAndSymlinks() async throws {
        let ssh = try IsolatedSSH()
        let store = ssh.store
        let id = UUID(), run = UUID()
        do {
            _ = try await ControlStore(ssh: ssh, channel: "../x").list()
            XCTFail("应拒绝非法频道")
        } catch ControlStore.Failure.invalid {}
        do {
            try await store.command(id, run: run, bytes: Data(repeating: 1, count: 32 * 1024 + 1))
            XCTFail("应拒绝超长指令")
        } catch ControlStore.Failure.tooLarge {}
        let fm = FileManager.default
        let target = ssh.home.appendingPathComponent("private")
        try Data([1, 2]).write(to: target)
        let folder = ssh.home.appendingPathComponent(".sshfox")
        try fm.createSymbolicLink(at: folder, withDestinationURL: ssh.home)
        do {
            _ = try await store.list()
            XCTFail("不能跟随目录链接")
        } catch ControlStore.Failure.unavailable {}
        try fm.removeItem(at: folder)
        try await store.claim(id, previous: nil, run: run, revision: UUID(), bytes: Data([1]))
        try fm.createSymbolicLink(at: ssh.directory(id).appendingPathComponent("command"), withDestinationURL: target)
        do {
            try await store.command(id, run: run, bytes: Data([2]))
            XCTFail("不能跟随指令文件链接")
        } catch ControlStore.Failure.invalid {}
        XCTAssertEqual(try Data(contentsOf: target), Data([1, 2]))
    }
}
#endif
