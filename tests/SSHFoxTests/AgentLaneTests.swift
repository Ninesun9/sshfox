import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 任务专属 exec 通道(docs/CONTROL_PLANE.md §2)。
///
/// 只验证「谁和谁共用一条连接」——构造 service 不发网络请求。
/// 守的是:并行任务不能共用同一条 exec 连接(否则 A 超时 close() 会掐断 B),
/// 凭据变更(硬约束 4b)必须连任务通道一起丢。
final class AgentLaneTests: XCTestCase {

    private func host(_ hostname: String = "10.0.0.2") -> SSHHost {
        SSHHost(name: "box", hostname: hostname, username: "dev")
    }

    func testHostAndTaskWithSameIDRemainIndependent() async {
        let manager = SSHSessionManager()
        let box = host()
        let shared = await manager.service(for: box, secret: "pw")
        let files = await manager.fileService(for: box, secret: "pw")
        let lane = await manager.agentService(for: box, secret: "pw", taskID: box.id)
        XCTAssertTrue(shared === files)
        XCTAssertFalse(shared === lane)
        await manager.releaseAgentService(taskID: box.id)
        let retained = await manager.service(for: box, secret: "pw")
        XCTAssertTrue(retained === shared)
        await manager.dropSession(hostID: box.id)
        let cached = await manager.hasSession(hostID: box.id)
        XCTAssertFalse(cached)
    }

    func testSameTaskReusesItsLane() async {
        let manager = SSHSessionManager()
        let box = host()
        let task = UUID()
        let first = await manager.agentService(for: box, secret: "pw", taskID: task)
        let second = await manager.agentService(for: box, secret: "pw", taskID: task)
        XCTAssertTrue(first as AnyObject === second as AnyObject)
    }

    func testParallelTasksGetSeparateLanes() async {
        let manager = SSHSessionManager()
        let box = host()
        let a = await manager.agentService(for: box, secret: "pw", taskID: UUID())
        let b = await manager.agentService(for: box, secret: "pw", taskID: UUID())
        let shared = await manager.service(for: box, secret: "pw")
        XCTAssertFalse(a as AnyObject === b as AnyObject, "两个任务不能共用一条 exec 连接")
        XCTAssertFalse(a as AnyObject === shared as AnyObject, "任务通道不能和指标/终端共用")
    }

    func testSecretChangeRebuildsLane() async {
        let manager = SSHSessionManager()
        let box = host()
        let task = UUID()
        let old = await manager.agentService(for: box, secret: "old", taskID: task)
        let new = await manager.agentService(for: box, secret: "new", taskID: task)
        XCTAssertFalse(old as AnyObject === new as AnyObject, "换了凭据必须重建")
    }

    func testDropSessionAlsoDropsTaskLanes() async {
        let manager = SSHSessionManager()
        let box = host()
        let other = host("10.0.0.9")
        let task = UUID()
        let otherTask = UUID()
        let before = await manager.agentService(for: box, secret: "pw", taskID: task)
        let otherBefore = await manager.agentService(for: other, secret: "pw", taskID: otherTask)

        await manager.dropSession(hostID: box.id)

        let after = await manager.agentService(for: box, secret: "pw", taskID: task)
        let otherAfter = await manager.agentService(for: other, secret: "pw", taskID: otherTask)
        XCTAssertFalse(before as AnyObject === after as AnyObject, "dropSession 必须连任务通道一起丢(硬约束 4b)")
        XCTAssertTrue(otherBefore as AnyObject === otherAfter as AnyObject, "别的主机不受影响")
    }

    func testReleaseClosesLane() async {
        let manager = SSHSessionManager()
        let box = host()
        let task = UUID()
        let before = await manager.agentService(for: box, secret: "pw", taskID: task)
        await manager.releaseAgentService(taskID: task)
        let after = await manager.agentService(for: box, secret: "pw", taskID: task)
        XCTAssertFalse(before as AnyObject === after as AnyObject)
    }
}
