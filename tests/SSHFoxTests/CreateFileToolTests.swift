import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

final class CreateFileToolTests: XCTestCase {
    private let root = "/home/dev/project"

    /// 走完整链路:解析父目录 → 确认不存在 → 写入 → 回 diff。
    private func makeSSH(
        newFile: String,
        parent: String,
        exists: Bool = false
    ) -> ScriptedSSHService {
        let ssh = ScriptedSSHService()
        ssh.stubCanonicalizeCommand(
            PathGuard.canonicalizeCommand(root: root, target: parent),
            reply: parent == root ? root : "\(root)\n\(parent)"
        )
        ssh.existenceReply = exists ? "EXISTS" : "FREE"
        _ = newFile
        return ssh
    }

    /// 悬空符号链接对 `[ -e ]` 返回假,而后面的 `cat >` 会顺着链接写到工作区外面。
    func testExistenceProbeTreatsSymlinkAsExisting() async throws {
        let ssh = makeSSH(newFile: "\(root)/a.txt", parent: root)
        let context = ToolContext(ssh: ssh, workspaceRoot: root)
        _ = try await CreateFileTool.createFile(
            args: ["path": "a.txt", "content": "x"], context: context
        )
        let probe = try XCTUnwrap(ssh.executed.first { $0.contains("EXISTS") })
        XCTAssertTrue(probe.contains("[ -L '\(root)/a.txt' ]"), "符号链接也要算作已存在")
    }

    func testCreatesFileInWorkspace() async throws {
        let ssh = makeSSH(newFile: "\(root)/src/New.swift", parent: "\(root)/src")
        let context = ToolContext(ssh: ssh, workspaceRoot: root)
        let output = try await CreateFileTool.createFile(
            args: ["path": "src/New.swift", "content": "import Foundation\n"],
            context: context
        )
        XCTAssertTrue(output.contains("已创建 /home/dev/project/src/New.swift"))
        XCTAssertTrue(ssh.executed.contains { $0.contains("printf '%s'") }, "内容应被上传")
    }

    /// 不能覆盖已有文件——覆盖要走 apply_patch,那条路会留备份并校验 old_string。
    func testRefusesToOverwriteExistingFile() async throws {
        let ssh = makeSSH(newFile: "\(root)/a.txt", parent: root, exists: true)
        let context = ToolContext(ssh: ssh, workspaceRoot: root)
        let output = try await CreateFileTool.createFile(
            args: ["path": "a.txt", "content": "x"], context: context
        )
        XCTAssertTrue(output.contains("已存在"))
        XCTAssertTrue(output.contains("apply_patch"), "应引导到正确的工具")
        XCTAssertFalse(ssh.executed.contains { $0.contains("printf '%s'") }, "不应写入任何内容")
    }

    /// 越界路径在写入之前就要被拦住。
    func testRejectsPathOutsideWorkspace() async {
        let ssh = ScriptedSSHService()
        ssh.stubCanonicalizeCommand(
            PathGuard.canonicalizeCommand(root: root, target: "\(root)/link"),
            reply: "\(root)\n/etc"
        )
        let context = ToolContext(ssh: ssh, workspaceRoot: root)
        do {
            _ = try await CreateFileTool.createFile(
                args: ["path": "link/evil.sh", "content": "x"], context: context
            )
            XCTFail("父目录越界时必须拒绝")
        } catch {
            XCTAssertFalse(ssh.executed.contains { $0.contains("printf '%s'") })
        }
    }

    /// 敏感文件名不能通过 create_file 绕开 PathGuard。
    func testRejectsSensitiveFilename() async {
        let ssh = ScriptedSSHService()
        let context = ToolContext(ssh: ssh, workspaceRoot: root)
        for name in [".env", "id_ed25519", "certs/server.key"] {
            do {
                _ = try await CreateFileTool.createFile(
                    args: ["path": name, "content": "x"], context: context
                )
                XCTFail("不应允许创建 \(name)")
            } catch {
                // 预期
            }
        }
        XCTAssertFalse(ssh.executed.contains { $0.contains("printf '%s'") })
    }

    func testRejectsOversizedContent() async throws {
        let ssh = ScriptedSSHService()
        let context = ToolContext(ssh: ssh, workspaceRoot: root)
        let big = String(repeating: "x", count: CreateFileTool.maxContentBytes + 1)
        let output = try await CreateFileTool.createFile(
            args: ["path": "big.txt", "content": big], context: context
        )
        XCTAssertTrue(output.contains("内容过大"))
        XCTAssertTrue(ssh.executed.isEmpty, "超限判定应在任何 SSH 往返之前")
    }

    func testMissingPathIsRejected() async {
        let ssh = ScriptedSSHService()
        let context = ToolContext(ssh: ssh, workspaceRoot: root)
        do {
            _ = try await CreateFileTool.createFile(args: ["content": "x"], context: context)
            XCTFail("缺少 path 应报错")
        } catch {
            // 预期
        }
    }

    // MARK: - 注册与策略

    func testToolIsRegisteredWithSchema() {
        let schema = ToolRouter.toolSchemas.first { ($0["name"] as? String) == "create_file" }
        let unwrapped = try? XCTUnwrap(schema)
        XCTAssertNotNil(unwrapped)
        let params = unwrapped?["parameters"] as? [String: Any]
        let required = params?["required"] as? [String]
        XCTAssertEqual(required?.sorted(), ["content", "path"])
    }

    /// 写入类工具一律需要审批,不能因为"只是新建"就自动放行。
    func testCreateFileRequiresApproval() {
        let decision = PolicyEngine().evaluate(
            toolName: "create_file",
            arguments: ["path": "a.txt"],
            workspaceRoot: "/home/dev/project"
        )
        guard case .ask(let risk, _) = decision else {
            return XCTFail("create_file 必须需要用户批准")
        }
        XCTAssertEqual(risk, .medium)
        XCTAssertFalse(PolicyEngine.readOnlyTools.contains("create_file"))
    }
}

/// 可脚本化的替身:canonical 解析按命令登记,存在性探测与写入分别给固定回答。
final class ScriptedSSHService: SSHService, @unchecked Sendable {
    private(set) var executed: [String] = []
    private var canonicalReplies: [String: String] = [:]
    var existenceReply = "FREE"

    func stubCanonicalizeCommand(_ command: String, reply: String) {
        canonicalReplies[command] = reply
    }

    func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult {
        executed.append(command)
        if let reply = canonicalReplies[command] {
            return CommandResult(output: reply, exitCode: 0)
        }
        if command.contains("EXISTS") {
            return CommandResult(output: existenceReply, exitCode: 0)
        }
        if command.contains("base64 -d") {
            return CommandResult(output: RemoteFile.commitOK, exitCode: 0)
        }
        if command.contains("git ") {
            return CommandResult(output: "", exitCode: 0)
        }
        return CommandResult(output: "", exitCode: 0)
    }

    func runTerminal(
        inputs: AsyncStream<TerminalInput>,
        onOutput: @escaping @Sendable (Data) async -> Void
    ) async throws {}

    func disconnect() async {}
}
