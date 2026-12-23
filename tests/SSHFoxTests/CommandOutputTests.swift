import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 退出码标记解析 + Host Key 解析 + 上下文裁剪,都是纯逻辑。
final class CommandOutputTests: XCTestCase {

    // MARK: - 退出码解析

    private let marker = "__SSHFOX_EXIT_abc123:"

    func testMultibyteOutputRespectsByteLimitIncludingNotice() {
        let source = String(repeating: "中👩‍💻", count: 20_000)
        let output = CommandResult.captured(source, exitCode: 0).output
        let notice = "\n…[输出过长,已截断]"
        XCTAssertLessThanOrEqual(output.utf8.count, CommandResult.maxOutputBytes)
        XCTAssertTrue(output.hasSuffix(notice))
        let prefix = String(output.dropLast(notice.count))
        XCTAssertFalse(prefix.isEmpty)
        XCTAssertTrue(source.hasPrefix(prefix))
    }

    func testOutputLimitAppliesAfterRemovingOneNewline() throws {
        let text = String(repeating: "a", count: CommandResult.maxOutputBytes)
        XCTAssertEqual(CommandResult.captured(text + "\n", exitCode: 0).output, text)
        XCTAssertEqual(CommandResult.captured("a\n\n", exitCode: 0).output, "a\n")
        let remote = try CitadelSSHService.parse(raw: text + "多\n\(marker)2__", marker: marker)
        XCTAssertEqual(remote.exitCode, 2)
        XCTAssertEqual(remote.output, String(text.prefix(text.count / 2)) + "\n…[输出过长,已截断]")
    }

    func testParsesExitCodeAndStripsMarker() throws {
        let result = try CitadelSSHService.parse(raw: "hello\n\(marker)0__", marker: marker)
        XCTAssertEqual(result.output, "hello")
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.succeeded)
    }

    func testParsesNonZeroExitCode() throws {
        let result = try CitadelSSHService.parse(raw: "boom\n\(marker)127__", marker: marker)
        XCTAssertEqual(result.output, "boom")
        XCTAssertEqual(result.exitCode, 127)
        XCTAssertFalse(result.succeeded)
    }

    func testEmptyOutput() throws {
        let result = try CitadelSSHService.parse(raw: "\n\(marker)0__", marker: marker)
        XCTAssertEqual(result.output, "")
        XCTAssertEqual(result.exitCode, 0)
    }

    /// 命令自身输出里含有其它 nonce 的标记时,不能被误解析。
    func testForeignMarkerInOutputIsNotParsed() throws {
        let raw = "grep 命中: __SSHFOX_EXIT_deadbeef:42__\n\(marker)0__"
        let result = try CitadelSSHService.parse(raw: raw, marker: marker)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(result.output.contains("deadbeef"))
    }

    /// 输出里出现同 nonce 标记时,以最后一个(真正的尾部标记)为准。
    func testLastMarkerWins() throws {
        let raw = "echo \(marker)1__\n\(marker)0__"
        XCTAssertEqual(try CitadelSSHService.parse(raw: raw, marker: marker).exitCode, 0)
    }

    func testMissingMarkerIsRejected() {
        XCTAssertThrowsError(
            try CitadelSSHService.parse(raw: "连接中断的半截输出", marker: marker)
        )
    }

    func testMalformedExitCodeIsRejected() {
        XCTAssertThrowsError(
            try CitadelSSHService.parse(raw: "输出\n\(marker)__", marker: marker)
        )
    }

    // MARK: - Host Key 解析

    func testParsesOpenSSHPublicKeyLine() throws {
        let blob = Data(repeating: 0xAB, count: 32).base64EncodedString()
        let key = try XCTUnwrap(
            HostKeyUtil.parse(publicKeyLine: "ssh-ed25519 \(blob) root@server")
        )
        XCTAssertEqual(key.keyType, "ssh-ed25519")
        XCTAssertEqual(key.normalizedLine, "ssh-ed25519 \(blob)")  // 注释被去掉
        XCTAssertTrue(key.fingerprint.hasPrefix("SHA256:"))
        XCTAssertFalse(key.fingerprint.contains("="))  // 与 ssh-keygen 一致,去掉 padding
    }

    func testRejectsMalformedKeyLines() {
        XCTAssertNil(HostKeyUtil.parse(publicKeyLine: ""))
        XCTAssertNil(HostKeyUtil.parse(publicKeyLine: "ssh-ed25519"))
        XCTAssertNil(HostKeyUtil.parse(publicKeyLine: "ssh-ed25519 !!!不是base64!!!"))
    }

    /// 必须能一次拿到全部类型的主机公钥,否则握手协商到别的算法时会误报身份变化。
    func testParseAllCollectsEveryKeyAndDeduplicates() {
        let a = Data(repeating: 0x01, count: 32).base64EncodedString()
        let b = Data(repeating: 0x02, count: 32).base64EncodedString()
        let text = """
        ssh-ed25519 \(a) root@h
        ecdsa-sha2-nistp256 \(b) root@h
        坏行,应被忽略
        ssh-ed25519 \(a) 重复行
        """
        let keys = HostKeyUtil.parseAll(text)
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys.map(\.keyType), ["ssh-ed25519", "ecdsa-sha2-nistp256"])
    }

    func testTrustedHostKeysIgnoreUnsupportedRSAWhenSupportedKeysRemain() {
        let ed25519 = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJfkNV4OS33ImTXvorZr72q4v5XhVEQKfvqsxOEJ/XaR"
        let ecdsa = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBIZS1APJofiPeoATC/VC4kKi7xRPdz934nSkFLTc0whYi3A8hEKHAOX9edgL1UWxRqRGQZq2wvvAIjAO9kCeiQA="
        let unsupportedRSA = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDFakeLegacyKey"

        XCTAssertEqual(
            CitadelSSHService.parsableTrustedHostKeyCount([ed25519, ecdsa, unsupportedRSA]),
            2
        )
    }

    func testTrustedHostKeysFailClosedWhenNoneAreParsable() {
        XCTAssertEqual(
            CitadelSSHService.parsableTrustedHostKeyCount([
                "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDFakeLegacyKey",
                "损坏的数据",
            ]),
            0
        )
    }

    // MARK: - 主机信任字段的向后兼容

    func testTrustedKeysFallBackToLegacySingleKeyField() {
        var host = SSHHost(name: "h", hostname: "h", username: "u")
        XCTAssertFalse(host.hasTrustedHostKey)

        host.hostPublicKey = "ssh-ed25519 AAAA"
        host.hostKeyFingerprint = "SHA256:xxx"
        XCTAssertEqual(host.trustedPublicKeys, ["ssh-ed25519 AAAA"])
        XCTAssertEqual(host.displayFingerprints, ["SHA256:xxx"])

        host.hostPublicKeys = ["ssh-ed25519 AAAA", "ecdsa-sha2-nistp256 BBBB"]
        XCTAssertEqual(host.trustedPublicKeys.count, 2)
    }

    // MARK: - 上下文裁剪

    private func toolMessage(_ text: String) -> ProviderMessage {
        .toolResult(callID: UUID().uuidString, name: "read_file", output: text)
    }

    func testShortTranscriptIsNotPruned() {
        let messages = [ProviderMessage.user("hi"), toolMessage(String(repeating: "x", count: 5000))]
        XCTAssertEqual(AgentRuntime.pruneForRequest(messages).count, messages.count)
        XCTAssertEqual(AgentRuntime.pruneForRequest(messages)[1].content?.count, 5000)
    }

    func testOldToolResultsAreTruncatedButKept() {
        let long = String(repeating: "x", count: 5000)
        var messages: [ProviderMessage] = [.user("开始")]
        for _ in 0..<10 { messages.append(toolMessage(long)) }

        let pruned = AgentRuntime.pruneForRequest(messages)

        // 结构必须完整保留:少一条 tool 结果会让整轮请求被 API 拒绝。
        XCTAssertEqual(pruned.count, messages.count)
        XCTAssertEqual(pruned.filter { $0.role == "tool" }.count, 10)

        // 最近 6 条保持原样,更早的被压缩。
        let toolContents = pruned.filter { $0.role == "tool" }.compactMap(\.content)
        XCTAssertEqual(toolContents.suffix(AgentRuntime.fullToolResultWindow).filter { $0.count == 5000 }.count,
                       AgentRuntime.fullToolResultWindow)
        for content in toolContents.prefix(10 - AgentRuntime.fullToolResultWindow) {
            XCTAssertLessThan(content.count, 5000)
            XCTAssertTrue(content.contains("已省略"))
        }
    }

    func testNonToolMessagesAreNeverTouched() {
        var messages: [ProviderMessage] = [.system("sys"), .user("目标")]
        for _ in 0..<10 { messages.append(toolMessage(String(repeating: "x", count: 5000))) }
        messages.append(.assistant("总结"))

        let pruned = AgentRuntime.pruneForRequest(messages)
        XCTAssertEqual(pruned.first?.content, "sys")
        XCTAssertEqual(pruned[1].content, "目标")
        XCTAssertEqual(pruned.last?.content, "总结")
    }

    // MARK: - 工具调用转录完整性

    func testRepairsEveryMissingParallelToolResultBeforeNextUserMessage() {
        let calls = [
            ToolCallPayload(
                id: "call-a",
                function: FunctionCallPayload(name: "read_file", arguments: "{}")
            ),
            ToolCallPayload(
                id: "call-b",
                function: FunctionCallPayload(name: "git_status", arguments: "{}")
            ),
        ]
        let messages: [ProviderMessage] = [
            .assistant(nil, toolCalls: calls),
            .toolResult(callID: "call-a", name: "read_file", output: "ok"),
            .user("继续"),
        ]

        let repaired = AgentRuntime.repairingDanglingToolCalls(messages)

        XCTAssertEqual(repaired.count, 4)
        XCTAssertEqual(repaired[1].toolCallID, "call-a")
        XCTAssertEqual(repaired[2].toolCallID, "call-b")
        XCTAssertEqual(repaired[3].role, "user")
    }

    func testCompleteToolCallRoundIsNotChanged() {
        let call = ToolCallPayload(
            id: "call-a",
            function: FunctionCallPayload(name: "read_file", arguments: "{}")
        )
        let messages: [ProviderMessage] = [
            .assistant(nil, toolCalls: [call]),
            .toolResult(callID: "call-a", name: "read_file", output: "ok"),
            .assistant("完成"),
        ]

        let repaired = AgentRuntime.repairingDanglingToolCalls(messages)

        XCTAssertEqual(repaired.map(\.id), messages.map(\.id))
    }
}
