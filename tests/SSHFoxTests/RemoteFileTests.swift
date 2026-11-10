import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// `RemoteFile` 是唯一会**覆写用户文件**的代码路径,值得穷举。
final class RemoteFileTests: XCTestCase {
    private let path = "/home/dev/project/a.txt"

    // MARK: - 读取命令与解析

    /// 大小判定与内容读取必须在一条命令里,否则每次读文件都是两趟 SSH。
    func testReadIsOneRoundTrip() async throws {
        let ssh = FakeSSHService()
        ssh.stubRead(path: path, maxBytes: 1000, content: "hello")
        _ = try await RemoteFile.readText(path: path, maxBytes: 1000, ssh: ssh)
        XCTAssertEqual(ssh.executed.count, 1)
    }

    func testReadCommandCarriesSizeGuard() {
        let command = RemoteFile.readCommand(path: path, maxBytes: 4096)
        XCTAssertTrue(command.contains("wc -c"))
        XCTAssertTrue(command.contains("base64"))
        XCTAssertTrue(command.contains("4096"), "上限必须进命令,由远端决定要不要传内容")
    }

    /// BSD 的 wc 会把数字右对齐补空格(macOS 上 `wc -c < f` 输出 `"       5"`),
    /// GNU 的不补。命令里必须 tr 掉,否则连 Mac mini 时每次读文件都会误报读不出来。
    func testReadCommandStripsWcPadding() {
        XCTAssertTrue(
            RemoteFile.readCommand(path: path, maxBytes: 4096).contains("tr -d ' '"),
            "少了这一步,BSD wc 的前导空格会让大小解析失败"
        )
    }

    /// 解析层也要能吃下带空格的大小行——真机上被这个坑过一次。
    func testParsesSizeLineWithBSDPadding() {
        let content = "hello"
        let output = "\(RemoteFile.sizeMarker)       5\n"
            + Data(content.utf8).base64EncodedString()
        guard case .text(let text, let size) = RemoteFile.parse(output: output, maxBytes: 1000) else {
            return XCTFail("带前导空格的大小行必须能解析")
        }
        XCTAssertEqual(text, content)
        XCTAssertEqual(size, 5)
    }

    func testParsesNormalText() {
        let content = "line1\nline2\n"
        let output = "\(RemoteFile.sizeMarker)\(content.utf8.count)\n"
            + Data(content.utf8).base64EncodedString()
        guard case .text(let text, let size) = RemoteFile.parse(output: output, maxBytes: 1000) else {
            return XCTFail("应解析为文本")
        }
        XCTAssertEqual(text, content)
        XCTAssertEqual(size, content.utf8.count)
    }

    /// base64 被远端按行折行(GNU coreutils 默认 76 列)时也要能拼回来。
    func testParsesWrappedBase64() {
        let content = String(repeating: "abcdefgh", count: 60)
        var b64 = Data(content.utf8).base64EncodedString()
        var wrapped = ""
        while !b64.isEmpty {
            let end = b64.index(b64.startIndex, offsetBy: 76, limitedBy: b64.endIndex) ?? b64.endIndex
            wrapped += b64[b64.startIndex..<end] + "\n"
            b64 = String(b64[end...])
        }
        let output = "\(RemoteFile.sizeMarker)\(content.utf8.count)\n" + wrapped
        guard case .text(let text, _) = RemoteFile.parse(output: output, maxBytes: 10_000) else {
            return XCTFail("折行的 base64 应该能解析")
        }
        XCTAssertEqual(text, content)
    }

    func testEmptyFileIsText() {
        let output = "\(RemoteFile.sizeMarker)0"
        guard case .text(let text, let size) = RemoteFile.parse(output: output, maxBytes: 1000) else {
            return XCTFail("空文件是合法的")
        }
        XCTAssertEqual(text, "")
        XCTAssertEqual(size, 0)
    }

    /// 超限时远端不传内容,只回大小——不能因为"没有 base64 段"就误判成二进制。
    func testTooLargeReportsSizeWithoutBody() {
        let output = "\(RemoteFile.sizeMarker)999999"
        guard case .tooLarge(let size) = RemoteFile.parse(output: output, maxBytes: 1000) else {
            return XCTFail("应报告过大")
        }
        XCTAssertEqual(size, 999_999)
    }

    func testNonUTF8IsDetected() {
        let bytes = Data([0xFF, 0xFE, 0xFD])
        let output = "\(RemoteFile.sizeMarker)3\n" + bytes.base64EncodedString()
        guard case .notUTF8 = RemoteFile.parse(output: output, maxBytes: 1000) else {
            return XCTFail("二进制内容不应被当作文本发给模型")
        }
    }

    /// 命令失败(文件不存在)时不能把 stderr 当成文件内容。
    func testUnreadableFileDoesNotBecomeContent() async throws {
        let ssh = FakeSSHService()  // 未登记 → exit 1
        guard case .unreadable = try await RemoteFile.readText(
            path: path, maxBytes: 1000, ssh: ssh
        ) else {
            return XCTFail("读不到时必须报 unreadable")
        }
    }

    func testMissingSizeMarkerIsUnreadable() {
        guard case .unreadable = RemoteFile.parse(output: "wc: no such file", maxBytes: 1000) else {
            return XCTFail("没有大小标记说明输出不可信")
        }
    }

    // MARK: - 写入

    /// 解码 / 校验 / 覆盖 / 清理必须在同一条命令里完成。
    /// 拆开的话,连接抖动会让「校验通过」与「实际写入」错开。
    func testCommitCommandVerifiesBeforeWriting() {
        let command = RemoteFile.commitCommand(
            b64Path: "/tmp/x.b64", binPath: "/tmp/x.bin", target: path, expectedBytes: 42
        )
        let verifyIndex = try? XCTUnwrap(command.range(of: "\"42\""))
        let writeIndex = try? XCTUnwrap(command.range(of: "cat '/tmp/x.bin' > '\(path)'"))
        XCTAssertNotNil(verifyIndex)
        XCTAssertNotNil(writeIndex)
        if let verifyIndex, let writeIndex {
            XCTAssertTrue(
                verifyIndex.lowerBound < writeIndex.lowerBound,
                "字节数校验必须在 cat 覆盖之前"
            )
        }
        XCTAssertTrue(command.contains("rm -f"), "临时文件要在同一条命令里清掉")
        XCTAssertFalse(command.contains("mv "), "必须用 cat 覆盖以保留目标文件的权限与属主")
    }

    func testWriteSucceedsAndCleansUp() async throws {
        let ssh = RecordingSSHService(commitReply: RemoteFile.commitOK)
        try await RemoteFile.write(text: "hello", to: path, ssh: ssh)
        XCTAssertTrue(ssh.executed.contains { $0.contains("printf '%s'") }, "内容应分块上传")
        XCTAssertTrue(ssh.executed.contains { $0.contains("rm -f") })
    }

    func testWriteFailsOnSizeMismatch() async {
        let ssh = RecordingSSHService(commitReply: "\(RemoteFile.commitSizeMismatch)7")
        do {
            try await RemoteFile.write(text: "hello", to: path, ssh: ssh)
            XCTFail("字节数对不上必须失败,不能当成写入成功")
        } catch let error as RemoteFile.WriteError {
            guard case .sizeMismatch(let expected, let actual) = error else {
                return XCTFail("应为 sizeMismatch,实际 \(error)")
            }
            XCTAssertEqual(expected, 5)
            XCTAssertEqual(actual, 7)
        } catch {
            XCTFail("意外错误 \(error)")
        }
    }

    func testWriteFailsOnDecodeFailure() async {
        let ssh = RecordingSSHService(commitReply: RemoteFile.commitDecodeFailed)
        do {
            try await RemoteFile.write(text: "hello", to: path, ssh: ssh)
            XCTFail("解码失败必须抛错")
        } catch {
            // 预期
        }
    }

    /// 超过单条命令上限的内容必须分多块,否则会逼近 ARG_MAX。
    func testLargeContentIsChunked() async throws {
        let ssh = RecordingSSHService(commitReply: RemoteFile.commitOK)
        let big = String(repeating: "x", count: RemoteFile.uploadChunkChars)
        try await RemoteFile.write(text: big, to: path, ssh: ssh)
        let chunks = ssh.executed.filter { $0.contains("printf '%s'") }
        XCTAssertGreaterThan(chunks.count, 1, "大文件必须分块")
        XCTAssertEqual(chunks.filter { $0.contains(" > ") }.count, 1, "只有第一块用 > 覆盖")
    }

    func testWritingEmptyContentStillCreatesFile() async throws {
        let ssh = RecordingSSHService(commitReply: RemoteFile.commitOK)
        try await RemoteFile.write(text: "", to: path, ssh: ssh)
        XCTAssertTrue(
            ssh.executed.contains { $0.hasPrefix(": >") },
            "空内容也要先把临时文件建出来,否则 base64 -d 读不到文件"
        )
    }
}

/// 写入流程的替身:分块命令一律成功,提交命令返回预设结局。
private final class RecordingSSHService: SSHService, @unchecked Sendable {
    private(set) var executed: [String] = []
    private let commitReply: String

    init(commitReply: String) {
        self.commitReply = commitReply
    }

    func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult {
        executed.append(command)
        if command.contains("base64 -d") {
            return CommandResult(output: commitReply, exitCode: 0)
        }
        return CommandResult(output: "", exitCode: 0)
    }

    func runTerminal(
        inputs: AsyncStream<TerminalInput>,
        onOutput: @escaping @Sendable (Data) async -> Void
    ) async throws {}

    func disconnect() async {}
}
