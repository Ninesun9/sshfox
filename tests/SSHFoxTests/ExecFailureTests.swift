import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 命令失败分类的测试。
///
/// 这组测试是对着一次**真实的失败级联**写的:一条正常退出码 2 的命令被报成"连接中断",
/// 连接被丢弃,重连后又断在命令中途,28 分钟后整个任务死掉。根因是 `run()` 的 catch-all
/// 把四类错误当成一类,其中三类连接其实是好的。
///
/// 所以每条断言都盯着两件事:**给模型的信息对不对**,以及**该不该丢连接**。
/// 后者尤其要紧——错误地丢弃健康连接,就是那次级联的放大器。
final class ExecFailureTests: XCTestCase {

    // MARK: - 取消

    /// 取消是用户切屏或退出页面,连接完好。绝不能报成连接故障,也绝不能丢连接。
    func testCancellationIsNotAFailure() {
        let outcome = ExecFailureClassifier.classify(CancellationError())
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertFalse(outcome.shouldDropConnection, "取消不该丢弃健康连接")
    }

    // MARK: - 命令非零退出

    /// 命令跑完了、以非零码退出,这是**命令的结果**,不是连接的问题。
    func testNonZeroExitIsReportedAsCommandResult() {
        let outcome = ExecFailureClassifier.classify(StubExit(reportedExitCode: 2))
        XCTAssertEqual(outcome, .commandExited(2))
        XCTAssertFalse(outcome.shouldDropConnection, "非零退出码不该丢弃健康连接")
    }

    /// 退出码要如实传递,不能被归一成某个固定值——模型会据它判断下一步。
    func testExitCodeIsPreserved() {
        for code in [1, 2, 126, 127, 130, 255] {
            XCTAssertEqual(
                ExecFailureClassifier.classify(StubExit(reportedExitCode: code)),
                .commandExited(code)
            )
        }
    }

    // MARK: - 输出过大

    func testOutputTooLargeDoesNotDropConnection() {
        let outcome = ExecFailureClassifier.classify(StubTooLarge())
        XCTAssertEqual(outcome, .outputTooLarge)
        XCTAssertFalse(outcome.shouldDropConnection, "输出过大是命令的问题,连接是好的")
    }

    // MARK: - 真正的传输故障

    /// 只有这一类该丢连接。丢得太少会让后续命令都打在一条死连接上。
    func testTransportFailureDropsConnection() {
        struct Boom: Error {}
        let outcome = ExecFailureClassifier.classify(Boom())
        XCTAssertEqual(outcome, .transport("Boom()"))
        XCTAssertTrue(outcome.shouldDropConnection, "真故障必须丢连接,否则会一直打在死连接上")
    }

    /// 兜底分类要保留原始错误的描述,否则真出故障时无从排查。
    func testTransportFailureKeepsOriginalDescription() {
        struct Detailed: Error, CustomStringConvertible {
            var description: String { "channelFailure(reason: 42)" }
        }
        guard case .transport(let detail) = ExecFailureClassifier.classify(Detailed()) else {
            return XCTFail("应该归到 transport")
        }
        XCTAssertEqual(detail, "channelFailure(reason: 42)")
    }

    // MARK: - 分类优先级

    /// 取消要优先于其他判断。一个既可取消又带退出码的类型,应该按取消处理——
    /// 因为"这次运行已经不要结果了",退出码是多少都不重要。
    func testCancellationTakesPrecedence() {
        XCTAssertEqual(ExecFailureClassifier.classify(CancellationError()), .cancelled)
    }

    /// 只有 `.transport` 会丢连接。这条是整组测试的核心不变式,
    /// 单独钉一遍,避免将来新增 case 时顺手把它带成 true。
    func testOnlyTransportDropsConnection() {
        let cases: [ExecFailure] = [
            .cancelled, .commandExited(0), .commandExited(2), .outputTooLarge,
        ]
        for c in cases {
            XCTAssertFalse(c.shouldDropConnection, "\(c) 不该丢连接")
        }
        XCTAssertTrue(ExecFailure.transport("x").shouldDropConnection)
    }

    // MARK: - 辅助
    //
    // 刻意不 import Citadel:分类逻辑定义在不依赖 Citadel 的 `SSHService.swift`,
    // 就是为了能这样用自造类型测。Citadel 具体类型到协议的映射在
    // `CitadelSSHService` 里,只有一行。

    private struct StubExit: Error, CommandExitReporting {
        let reportedExitCode: Int
    }

    private struct StubTooLarge: Error, OutputTooLargeReporting {}
}
