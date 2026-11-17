import Foundation
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 测试替身:按命令原文返回预设输出,不涉及任何网络。
final class FakeSSHService: SSHService, @unchecked Sendable {
    /// 命令 → 标准输出。未命中的命令返回 exit code 1。
    var responses: [String: String]
    /// 记录收到的全部命令,便于断言调用行为。
    private(set) var executed: [String] = []

    init(responses: [String: String] = [:]) {
        self.responses = responses
    }

    /// 未命中时的兜底结果。
    ///
    /// 有些命令含随机成分(比如后台 Job 的 id、上传用的临时文件名),
    /// 没法提前按原文登记。这时给一个兜底成功结果,让测试能走到后面的断言。
    var defaultResult: CommandResult?

    func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult {
        executed.append(command)
        if let output = responses[command] {
            return CommandResult(output: output, exitCode: 0)
        }
        if let defaultResult { return defaultResult }
        return CommandResult(output: "no such response: \(command)", exitCode: 1)
    }

    func runTerminal(
        inputs: AsyncStream<TerminalInput>,
        onOutput: @escaping @Sendable (Data) async -> Void
    ) async throws {}

    func disconnect() async {}

    // MARK: - 按生产代码的命令构造器登记响应
    //
    // 直接写命令字面量会让测试和实现的字符串拼接强耦合——改一个空格就要改一堆测试,
    // 而且改错了测试也只是"没命中"而不是报错。这里统一走生产代码的构造器,
    // 命令形状变化时测试自动跟随,只有构造器本身的行为需要单独测。

    /// 登记 `PathGuard.resolveCanonical` 的一次往返。
    /// `home` 非 nil 表示公共文件夹范围:命令多带一行 `$HOME`,输出第一行就是它。
    func stubCanonicalize(
        root: String,
        target: String,
        canonicalRoot: String? = nil,
        canonicalTarget: String,
        home: String? = nil
    ) {
        let command = PathGuard.canonicalizeCommand(root: root, target: target, includeHome: home != nil)
        let prefix = home.map { $0 + "\n" } ?? ""
        if target == root {
            responses[command] = prefix + canonicalTarget
        } else {
            responses[command] = prefix + "\(canonicalRoot ?? root)\n\(canonicalTarget)"
        }
    }

    /// 登记 `RemoteFile.readText` 的一次往返(正常读到文本)。
    func stubRead(path: String, maxBytes: Int, content: String) {
        let command = RemoteFile.readCommand(path: path, maxBytes: maxBytes)
        let size = Data(content.utf8).count
        responses[command] = "\(RemoteFile.sizeMarker)\(size)\n"
            + Data(content.utf8).base64EncodedString()
    }
}
