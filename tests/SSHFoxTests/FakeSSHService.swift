import Foundation
@testable import SSHFox

/// 测试替身:按命令原文返回预设输出,不涉及任何网络。
final class FakeSSHService: SSHService, @unchecked Sendable {
    /// 命令 → 标准输出。未命中的命令返回 exit code 1。
    var responses: [String: String]
    /// 记录收到的全部命令,便于断言调用行为。
    private(set) var executed: [String] = []

    init(responses: [String: String] = [:]) {
        self.responses = responses
    }

    func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult {
        executed.append(command)
        if let output = responses[command] {
            return CommandResult(output: output, exitCode: 0)
        }
        return CommandResult(output: "no such response: \(command)", exitCode: 1)
    }

    func runTerminal(
        inputs: AsyncStream<TerminalInput>,
        onOutput: @escaping @Sendable (Data) async -> Void
    ) async throws {}

    func disconnect() async {}
}
