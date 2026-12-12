import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 命令执行与超时的赛跑。
///
/// 真实顺序是:超时任务关掉底层连接 → 执行侧被解除阻塞、抢先返回半截输出(或传输错误)
/// → 超时任务抛出的 `commandTimedOut` 被任务组收尾时吞掉。模型于是看到「未收到退出状态」
/// 或「连接中断,请重试」,无意义地重试一条注定超时的命令(硬约束 5c 记录过的级联)。
final class ExecTimeoutRaceTests: XCTestCase {
    private struct Boom: Error {}

    /// 超时已触发、执行侧抢先返回半截输出:必须报超时。
    func testTimeoutWinsEvenWhenExecReturnsFirst() async throws {
        let gate = Gate()
        let race = try await ExecTimeoutRace.run(
            timeout: 0.05,
            exec: { await gate.wait(); return "半截输出" },
            // 放行之后再等一会儿,确保执行侧一定先被任务组排到。
            onTimeout: { gate.open(); try? await Task.sleep(for: .milliseconds(50)) }
        )
        switch race {
        case .timedOut:
            break
        case .value(let value):
            XCTFail("超时已经触发,执行侧抢先返回的「\(value)」不能顶掉超时")
        }
    }

    /// 超时已触发、执行侧抛的是传输错误:必须报超时,不能当成「连接中断」丢连接。
    func testTimeoutWinsEvenWhenExecThrows() async throws {
        let gate = Gate()
        do {
            let race = try await ExecTimeoutRace.run(
                timeout: 0.05,
                exec: { await gate.wait(); throw Boom() },
                onTimeout: { gate.open(); try? await Task.sleep(for: .milliseconds(50)) }
            )
            guard case .timedOut = race else {
                return XCTFail("超时已经触发,必须报超时")
            }
        } catch {
            XCTFail("超时已经触发,不能把执行侧的错当成连接中断:\(error)")
        }
    }

    func testValueWhenExecFinishesBeforeTimeout() async throws {
        let race = try await ExecTimeoutRace.run(
            timeout: 10,
            exec: { "ok" },
            onTimeout: { XCTFail("没超时就不该触发 onTimeout") }
        )
        guard case .value(let value) = race else { return XCTFail("没超时就应该拿到执行结果") }
        XCTAssertEqual(value, "ok")
    }

    func testExecErrorBeforeTimeoutPropagates() async throws {
        do {
            _ = try await ExecTimeoutRace.run(timeout: 10, exec: { throw Boom() }, onTimeout: {})
            XCTFail("执行侧的错应当原样抛出")
        } catch is Boom {}
    }
}

/// 赛跑结果落成 `CommandResult`:超时就报超时,不要伪装成「响应不完整」。
final class ExecSettleTests: XCTestCase {
    private let marker = "__SSHFOX_EXIT_abc123:"
    private let command = "sleep 100"

    func testValueParsesNormally() throws {
        let result = try CitadelSSHService.settle(.value("hi\n\(marker)0__"), marker: marker, command: command)
        XCTAssertEqual(result.output, "hi")
        XCTAssertEqual(result.exitCode, 0)
    }

    func testValueWithPartialOutputIsIncompleteResponse() {
        XCTAssertThrowsError(
            try CitadelSSHService.settle(.value("半截"), marker: marker, command: command)
        ) { error in
            guard case SSHServiceError.invalidCommandResponse = error else {
                return XCTFail("没超时却缺标记,才该是响应不完整:\(error)")
            }
        }
    }

    func testTimedOutWithoutOutputReportsTimeout() {
        assertTimeout { try CitadelSSHService.settle(.timedOut(nil), marker: marker, command: command) }
    }

    func testTimedOutWithPartialOutputReportsTimeout() {
        assertTimeout { try CitadelSSHService.settle(.timedOut("半截"), marker: marker, command: command) }
    }

    /// 超时那一刻命令其实已经跑完(输出带着退出标记):如实返回,不要报假超时让模型重试。
    func testTimedOutWithCompleteOutputKeepsTheResult() throws {
        let result = try CitadelSSHService.settle(.timedOut("done\n\(marker)0__"), marker: marker, command: command)
        XCTAssertEqual(result.output, "done")
        XCTAssertEqual(result.exitCode, 0)
    }

    private func assertTimeout(
        _ body: () throws -> CommandResult, file: StaticString = #filePath, line: UInt = #line
    ) {
        do {
            _ = try body()
            XCTFail("应当报超时", file: file, line: line)
        } catch SSHServiceError.commandTimedOut {
        } catch {
            XCTFail("应当报超时,实际是:\(error)", file: file, line: line)
        }
    }
}

/// 单次命令响应体必须有上限。
final class ExecResponseLimitTests: XCTestCase {
    func testResponseBodyIsBounded() {
        XCTAssertLessThanOrEqual(
            CitadelSSHService.maxExecResponseBytes, 32 << 20,
            "响应体必须有上限:整条输出是先全量进内存、之后才截断的,没有上限时一条大输出命令就能把手机内存撑爆"
        )
        XCTAssertGreaterThan(
            CitadelSSHService.maxExecResponseBytes, CitadelSSHService.maxOutputBytes * 8,
            "上限要远大于截断阈值,否则原本只是被截断的输出会变成失败"
        )
    }
}

/// 异步闸门:测试里用来控制两个子任务的先后。
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var opened = false

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if opened { continuation.resume() } else { waiters.append(continuation) }
            }
        }
    }

    func open() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            opened = true
            let pending = waiters
            waiters = []
            return pending
        }
        for continuation in pending { continuation.resume() }
    }
}
