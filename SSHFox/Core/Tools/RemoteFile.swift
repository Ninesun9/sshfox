import Foundation

/// 远端文本文件读取的共用实现。
///
/// 为什么要单独抽出来:`read_file`、`apply_patch` 的读回、工作区 skill 加载
/// 原本各写一遍「先 `wc -c` 看大小,再 `base64` 取内容」,每次两趟 SSH。
/// 蜂窝网下一趟就是几百毫秒,而这三个入口都在用户等待路径上。
/// 合并成一条命令后是一趟,而且大小上限的判定逻辑只有一份。
enum RemoteFile {
    /// 大小行前缀。用哨兵而不是靠退出码,是为了在一次往返里区分
    /// 「读不到」「太大」「正常」三种结果。
    static let sizeMarker = "__SSHFOX_SIZE__:"

    enum ReadOutcome {
        /// 成功解出 UTF-8 文本。
        case text(String, size: Int)
        /// 文件存在但超过上限,没有传输内容。
        case tooLarge(size: Int)
        /// 不是合法 UTF-8(二进制文件)。
        case notUTF8(size: Int)
        /// 读不到:不存在、没权限等。附远端输出便于排查。
        case unreadable(String)
    }

    /// 组装读取命令(纯字符串,便于单测)。
    ///
    /// `wc -c` 失败(文件不存在/无权限)时直接退出,不再尝试 base64;
    /// 超过上限时只回大小、不传内容,避免把几十 MB 拽过手机网络。
    /// ⚠️ `| tr -d ' '` 不能省。BSD 的 `wc` 会把数字右对齐补空格
    /// (macOS 上 `wc -c < f` 输出 `"       5"`),GNU 的不补。
    /// 少了它,连 Mac mini 时 `read_file` / `apply_patch` / `load_skill`
    /// 会全部误报「无法读取文件」——而 Mac mini 恰恰是这个产品的头号目标机器。
    /// 真机 shell 测试(`tests/shell/run_tests.sh` 第 10 组)会守住这一条。
    static func readCommand(path: String, maxBytes: Int) -> String {
        let quoted = shellQuoted(path)
        return "sz=$(wc -c < \(quoted) | tr -d ' ') || exit 1; "
            + "echo \"\(sizeMarker)$sz\"; "
            + "if [ \"$sz\" -le \(maxBytes) ]; then base64 < \(quoted); fi"
    }

    static func readText(
        path: String,
        maxBytes: Int,
        ssh: SSHService,
        timeout: TimeInterval = 60
    ) async throws -> ReadOutcome {
        let result = try await ssh.run(
            readCommand(path: path, maxBytes: maxBytes), cwd: nil, timeout: timeout
        )
        guard result.succeeded else {
            return .unreadable(result.output)
        }
        return parse(output: result.output, maxBytes: maxBytes)
    }

    /// 解析远端输出(纯逻辑,便于单测)。
    static func parse(output: String, maxBytes: Int) -> ReadOutcome {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let markerRange = trimmed.range(of: sizeMarker) else {
            return .unreadable(trimmed)
        }
        // 命令里已经 tr 掉空格了,这里再宽容一次:不同实现的 wc 对齐方式不一样,
        // 解析层不该因为多几个空格就把整份文件判成读不出来。
        let afterMarker = trimmed[markerRange.upperBound...].drop { $0 == " " || $0 == "\t" }
        let digits = afterMarker.prefix { $0.isNumber }
        guard let size = Int(digits) else {
            return .unreadable(trimmed)
        }
        guard size <= maxBytes else {
            return .tooLarge(size: size)
        }

        let bodyStart = afterMarker.index(afterMarker.startIndex, offsetBy: digits.count)
        let base64 = afterMarker[bodyStart...]
            .split(separator: "\n")
            .joined()
            .trimmingCharacters(in: .whitespaces)

        // 空文件是合法的:base64 段本来就为空。
        if base64.isEmpty {
            return size == 0 ? .text("", size: 0) : .notUTF8(size: size)
        }
        guard let data = Data(base64Encoded: base64),
              let text = String(data: data, encoding: .utf8)
        else {
            return .notUTF8(size: size)
        }
        return .text(text, size: size)
    }

    // MARK: - 写入

    /// 单条命令携带的 base64 上限。
    ///
    /// 整个文件的 base64 曾经作为一个 shell 变量塞进单条命令,
    /// 256 KB 文件会产生约 350 KB 的命令行,已经逼近部分系统的 ARG_MAX,
    /// 且远端 shell 对单行长度也有实现相关的限制。改为分块追加写入临时文件。
    static let uploadChunkChars = 48_000

    /// 提交阶段的三种结局哨兵。远端一次性判完,客户端只负责识别。
    static let commitOK = "__SSHFOX_WROTE_OK__"
    static let commitDecodeFailed = "__SSHFOX_DECODE_FAILED__"
    static let commitSizeMismatch = "__SSHFOX_SIZE_MISMATCH__:"

    enum WriteError: LocalizedError {
        case step(String, String)
        case sizeMismatch(expected: Int, actual: Int)

        var errorDescription: String? {
            switch self {
            case .step(let stage, let detail):
                return "\(stage)失败:\(detail.prefix(200))"
            case .sizeMismatch(let expected, let actual):
                return "上传校验不通过(期望 \(expected) 字节,实际 \(actual) 字节),已放弃写入。"
            }
        }
    }

    /// 解码 → 校验字节数 → 覆盖目标 → 清理临时文件,全部在一条命令里完成。
    ///
    /// 为什么必须合成一条:分成四趟的话,中间任何一次连接抖动都可能让
    /// 「校验通过」和「实际写入」错开——校验过了但写入那趟断了,或者反过来。
    /// 一条命令里 `if` 判完再 `cat`,远端要么整件事做完要么没做。
    ///
    /// 用 `cat >` 而不是 `mv`:保留目标文件原有的权限与属主。
    /// 也正因为 `cat >` 会顺着符号链接写,目标是链接时直接拒绝,
    /// 不让链接把写入带到 PathGuard 校验过的路径之外。
    static func commitCommand(
        b64Path: String, binPath: String, target: String, expectedBytes: Int
    ) -> String {
        let b64 = shellQuoted(b64Path)
        let bin = shellQuoted(binPath)
        let dst = shellQuoted(target)
        return """
        if base64 -d < \(b64) > \(bin) 2>/dev/null || base64 -D < \(b64) > \(bin) 2>/dev/null; then
          actual=$(wc -c < \(bin) | tr -d ' ')
          if [ "$actual" != "\(expectedBytes)" ]; then
            echo "\(commitSizeMismatch)$actual"
          elif [ -L \(dst) ]; then
            echo "目标是符号链接,已拒绝写入"
          elif cat \(bin) > \(dst); then
            echo '\(commitOK)'
          else
            echo "写入目标文件失败"
          fi
        else
          echo '\(commitDecodeFailed)'
        fi
        rm -f \(b64) \(bin) 2>/dev/null
        """
    }

    /// 把文本分块 base64 上传并原子性地覆盖远端 path。
    static func write(text: String, to path: String, ssh: SSHService) async throws {
        try await write(data: Data(text.utf8), to: path, ssh: ssh)
    }

    static func write(data: Data, to path: String, ssh: SSHService, scratch: String = "/tmp") async throws {
        let token = UUID().uuidString
        let b64Path = "\(scratch)/sshfox-upload-\(token).b64"
        let binPath = "\(scratch)/sshfox-upload-\(token).bin"
        let b64 = data.base64EncodedString()

        func cleanup() async {
            _ = try? await ssh.run(
                "rm -f \(shellQuoted(b64Path)) \(shellQuoted(binPath))", cwd: nil, timeout: 15
            )
        }

        var index = b64.startIndex
        var isFirstChunk = true
        while index < b64.endIndex {
            let end = b64.index(index, offsetBy: uploadChunkChars, limitedBy: b64.endIndex)
                ?? b64.endIndex
            let chunk = String(b64[index..<end])
            index = end

            let redirect = isFirstChunk ? ">" : ">>"
            isFirstChunk = false
            let result = try await ssh.run(
                "printf '%s' \(shellQuoted(chunk)) \(redirect) \(shellQuoted(b64Path))",
                cwd: nil, timeout: 60
            )
            guard result.succeeded else {
                await cleanup()
                throw WriteError.step("上传数据块", result.output)
            }
        }
        // 空内容也要走一趟,把 b64 临时文件建出来,否则 base64 -d 读不到文件。
        if isFirstChunk {
            let result = try await ssh.run(
                ": > \(shellQuoted(b64Path))", cwd: nil, timeout: 30
            )
            guard result.succeeded else {
                throw WriteError.step("创建临时文件", result.output)
            }
        }

        let result = try await ssh.run(
            commitCommand(
                b64Path: b64Path, binPath: binPath, target: path, expectedBytes: data.count
            ),
            cwd: nil, timeout: 120
        )
        let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if output.contains(commitOK) { return }
        if let range = output.range(of: commitSizeMismatch) {
            let digits = output[range.upperBound...].prefix { $0.isNumber }
            throw WriteError.sizeMismatch(expected: data.count, actual: Int(digits) ?? -1)
        }
        if output.contains(commitDecodeFailed) {
            throw WriteError.step("远端 base64 解码", output)
        }
        throw WriteError.step("写入目标文件", output)
    }
}

extension RemoteFile {
    /// 任务快照可达 2 MB，超过单次 exec 输出上限。每块单独解码再拼接，避免截断多字节字符。
    static func readInChunks(path: String, expectedCount: Int, ssh: SSHService) async throws -> Data {
        let chunk = 96 * 1024
        let file = shellQuoted(path)
        var data = Data()
        while data.count < expectedCount {
            try Task.checkCancellation()
            let command = "dd if=\(file) bs=\(chunk) skip=\(data.count / chunk) count=1 2>/dev/null | base64"
            let result = try await ssh.run(command, cwd: nil, timeout: 30)
            let body = result.output.filter { !$0.isWhitespace }
            guard result.succeeded, let block = Data(base64Encoded: body) else {
                throw WriteError.step("读取服务器记录", "数据不完整")
            }
            guard block.count == min(expectedCount - data.count, chunk) else {
                throw WriteError.sizeMismatch(expected: expectedCount, actual: data.count + block.count)
            }
            data.append(block)
        }
        return data
    }
}
