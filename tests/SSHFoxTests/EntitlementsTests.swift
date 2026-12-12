import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 付费墙门槛:免费额度的边界、以及后台 Job 在工具层的开关。
final class EntitlementsTests: XCTestCase {
    func testHostLimit() {
        XCTAssertTrue(Entitlements.canAddHost(isPro: false, currentCount: 0))
        XCTAssertFalse(Entitlements.canAddHost(isPro: false, currentCount: 1))
        XCTAssertTrue(Entitlements.canAddHost(isPro: true, currentCount: 5))
    }

    func testWorkspaceLimit() {
        let limit = Entitlements.freeWorkspaceLimit
        XCTAssertTrue(Entitlements.canAddWorkspace(isPro: false, currentCount: limit - 1))
        XCTAssertFalse(Entitlements.canAddWorkspace(isPro: false, currentCount: limit))
        XCTAssertTrue(Entitlements.canAddWorkspace(isPro: true, currentCount: limit + 10))
    }

    private func names(_ router: ToolRouter) -> Set<String> {
        Set(router.schemas.compactMap { $0["name"] as? String })
    }

    func testFreeTierHidesOnlyStartJob() {
        var context = ToolContext(ssh: FakeSSHService(), workspaceRoot: "/p")
        context.backgroundJobsEnabled = false
        let tools = names(ToolRouter(context: context))
        XCTAssertFalse(tools.contains("start_background_job"))
        // 已有 Job 必须仍能查询和终止。
        XCTAssertTrue(tools.contains("read_job_log"))
        XCTAssertTrue(tools.contains("kill_job"))
    }

    func testProExposesAllTools() {
        var context = ToolContext(ssh: FakeSSHService(), workspaceRoot: "/p")
        context.mail = MailBridge(recipients: { [] }, send: { _ in "" })
        let router = ToolRouter(context: context)
        XCTAssertEqual(router.schemas.count, ToolRouter.toolSchemas.count)
    }

    func testFreeTierRejectsStartJobCall() async {
        var context = ToolContext(ssh: FakeSSHService(), workspaceRoot: "/p")
        context.backgroundJobsEnabled = false
        do {
            _ = try await ToolRouter(context: context)
                .execute(name: "start_background_job", argumentsJSON: #"{"command":"make"}"#)
            XCTFail("免费版不应能启动后台 Job")
        } catch ToolError.requiresPro {
        } catch {
            XCTFail("错误类型不对:\(error)")
        }
    }

    func testSystemPromptMatchesJobAvailability() {
        let host = SSHHost(name: "h", hostname: "h", username: "u")
        let ws = Workspace(hostID: host.id, name: "p", remotePath: "/p", gitRoot: nil)
        XCTAssertTrue(SystemPrompt.build(workspace: ws, host: host).contains("start_background_job 启动"))
        XCTAssertFalse(SystemPrompt.build(workspace: ws, host: host, backgroundJobs: false)
            .contains("start_background_job"))
    }
}
