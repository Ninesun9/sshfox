import XCTest
@testable import SSHFoxMac

final class RemoteCodexTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func node(_ name: String, cores: Int, load: Double, disk: Double, busy: Bool = false) -> RemoteCodex.Node {
        let host = SSHHost(name: name, hostname: name, username: "user")
        let workspace = Workspace(hostID: host.id, name: "项目", remotePath: "/srv/project")
        return RemoteCodex.Node(host: host, workspace: workspace, cwd: workspace.remotePath, version: "test",
            sample: CapacitySample(date: now, cores: cores, load: load, freeGiB: disk, memoryGiB: 4), busy: busy)
    }

    func testAllocationAndLimits() {
        let cpu = node("CPU", cores: 16, load: 1, disk: 40)
        let storage = node("存储", cores: 4, load: 3, disk: 500)
        let busy = node("忙", cores: 100, load: 1, disk: 4000, busy: true)
        let hosts = [busy, storage, cpu]
        var profiles = [cpu.id: ResourceProfile(mbps: 20), storage.id: ResourceProfile(mbps: 500, trafficGiB: 20)]
        func pick(_ use: ResourceUse, _ size: Int, auto: Bool = true) -> UUID? {
            RemoteCodex.best(hosts, profiles: profiles, use: use, size: size, automatic: auto, now: now)?.id
        }
        XCTAssertEqual(pick(.compute, 0), cpu.id)
        XCTAssertEqual(pick(.compute, 50), storage.id)
        XCTAssertEqual(pick(.archive, 10), storage.id)
        XCTAssertEqual(pick(.download, 1), storage.id)
        XCTAssertEqual(pick(.download, 30), cpu.id)
        profiles[cpu.id]?.excluded = true
        profiles[storage.id]?.expiry = now
        XCTAssertNil(pick(.compute, 1))
        XCTAssertEqual(pick(.compute, 1, auto: false), cpu.id)
        XCTAssertNil(RemoteCodex.best(hosts, profiles: [:], use: .compute, size: 0, automatic: true, now: now.addingTimeInterval(601)))
    }

    func testNoArbitraryProjectSelection() {
        let n = node("VPS", cores: 2, load: 0, disk: 40)
        let other = Workspace(hostID: n.id, name: "另一个", remotePath: "/app")
        let both = [n.workspace, other]
        XCTAssertNil(RemoteCodex.target(n.host, spaces: both, profile: ResourceProfile(), selected: nil))
        XCTAssertEqual(RemoteCodex.target(n.host, spaces: both, profile: ResourceProfile(inboxWorkspaceID: other.id), selected: nil), other)
        XCTAssertEqual(RemoteCodex.target(n.host, spaces: both, profile: ResourceProfile(), selected: n.workspace.id), n.workspace)
    }

    func testStandaloneCLICheckDoesNotRequireWorkspace() throws {
        XCTAssertEqual(try RemoteCodex.cliVersion("欢迎\nSSHFoxCLI|codex-cli 1.2.3\n"), "codex-cli 1.2.3")
        XCTAssertThrowsError(try RemoteCodex.cliVersion("SSHFOX_NO_LOGIN"))
        XCTAssertFalse(RemoteCodex.checkCLI.contains("df -Pk"))
        XCTAssertFalse(RemoteCodex.checkCLI.contains("tmux"))
    }

    func testMalformedInputsAndLogs() throws {
        let n = node("VPS", cores: 2, load: 0, disk: 40)
        for text in [" ", "a\0b", String(repeating: "你", count: 6000)] {
            let plan = RemoteCodex.Plan(node: n, prompt: text, access: .read, reason: "", use: .compute, size: 0, automatic: true)
            XCTAssertThrowsError(try RemoteCodex.launch(plan))
        }
        XCTAssertThrowsError(try RemoteCodex.logCommand("codex-../../etc"))
        XCTAssertThrowsError(try RemoteCodex.parseLog("finished abc"))
        let (state, code, log) = try RemoteCodex.parseLog("finished 12\nerror\nfinished 0")
        XCTAssertEqual(state, .finished)
        XCTAssertEqual(code, 12)
        XCTAssertEqual(log, "error\nfinished 0")
        for text in ["SSHFOX_NO_CODEX", "SSHFOX_NO_LOGIN", "SSHFOX_OLD_CODEX", "SSHFoxCLI|codex 1"] {
            XCTAssertThrowsError(try RemoteCodex.parse(text, marker: "tag", host: n.host, workspace: n.workspace, cwd: n.cwd, now: now))
        }
    }
}

extension RemoteCodexTests {
    func testFlowAssignmentAndDependencies() throws {
        let cpu = node("A", cores: 16, load: 1, disk: 80)
        let peer = node("B", cores: 4, load: 1, disk: 32)
        let stages = [CodexStage(instruction: "计算"), CodexStage(role: "下载", instruction: "下载")]
        let profiles = [cpu.id: ResourceProfile(mbps: 1000)]
        XCTAssertNil(CodexFlow.match(stages, nodes: [cpu], profiles: profiles, parallel: true, now: now))
        var flow = try XCTUnwrap(CodexFlow.match(stages, nodes: [cpu,peer], profiles: profiles, parallel: false, now: now))
        XCTAssertEqual(flow.slots.map { $0.host.id }, [peer.id,cpu.id])
        XCTAssertTrue(flow.eligible(0, jobs: []))
        XCTAssertFalse(flow.eligible(1, jobs: []))
        flow.parallel = true
        XCTAssertTrue(flow.eligible(1, jobs: []))
        flow.parallel = false
        var job = JobRecord(id: "a", taskID: UUID(), workspaceID: peer.workspace.id, command: "", cwd: peer.cwd)
        flow.slots[0].job = job.id
        flow = try JSONDecoder().decode(CodexFlow.self, from: JSONEncoder().encode(flow))
        XCTAssertFalse(flow.eligible(0, jobs: []))
        XCTAssertFalse(flow.eligible(1, jobs: [job]))
        job.state = .finished
        job.exitCode = 17
        XCTAssertFalse(flow.eligible(1, jobs: [job]))
        job.exitCode = 0
        XCTAssertTrue(flow.eligible(1, jobs: [job]))
    }

    func testFlowArtifactNames() {
        for name in ["../foo", "/etc/passwd", ".env", "a/b", ".git", "x\n"] {
            XCTAssertFalse(CodexStage(instruction: "汇总", output: name).valid)
        }
        XCTAssertTrue(CodexStage(instruction: "汇总", output: "report-001.zip").valid)
    }
}


extension RemoteCodexTests {
    func testDeskPagesAndSampleAge() {
        XCTAssertEqual(Set(DeskPage.allCases.map(\.id)).count, 4)
        for page in DeskPage.allCases { XCTAssertEqual(DeskPage.find(page.id), page) }
        let n = node("HK-01", cores: 4, load: 3, disk: 50)
        let row = DeskNode(host: n.host, profile: ResourceProfile(sample: n.sample))
        XCTAssertEqual(row.pressure, 0.75)
        XCTAssertTrue(row.matches("hk"))
        XCTAssertTrue(row.fresh(now))
        XCTAssertFalse(row.fresh(now.addingTimeInterval(600)))
        XCTAssertFalse(DeskNode(host: n.host, profile: ResourceProfile(sample: n.sample, failed: true)).fresh(now))
    }

    func testDeskDraftIsReadOnly() throws {
        let stages = try XCTUnwrap(CodexStage.draft("下载数据 -> 清洗数据 → 归档报告"))
        XCTAssertEqual(stages.map(\.use), [.download,.compute,.archive])
        XCTAssertTrue(stages.allSatisfy { !$0.write && $0.output.isEmpty })
        XCTAssertNil(CodexStage.draft("下载→ →归档"))
        XCTAssertNil(CodexStage.draft("一→二→三→四"))
    }
}

extension RemoteCodexTests {
    func testFleetEndpointGrouping() {
        let hosts = ["1.1.1.1","1.1.1.1","github.com","192.168.1.2","192.168.1.2","8.8.8.8","9.9.9.9","9.9.9.9","4.4.4.4","3.3.3.3"].enumerated().map {
            SSHHost(name: "入口", hostname: $0.element, username: "user-\($0.offset)")
        }
        let pool = FleetEndpoint.pool(hosts, profiles: [:], spaces: [])
        XCTAssertEqual(pool.count, 5)
        XCTAssertFalse(pool.contains(hosts[2]))
        let chosen = FleetEndpoint.pool(hosts, profiles: [hosts[1].id:ResourceProfile(fleetMember:true), hosts[3].id:ResourceProfile(fleetMember:true)], spaces: [])
        XCTAssertEqual(chosen.count,6)
        XCTAssertTrue(chosen.contains(hosts[1]))
        XCTAssertFalse(chosen.contains(hosts[0]))
    }
}

extension RemoteCodexTests {
    func testChatMentionNeverFallsThroughToPool() throws {
        let a = SSHHost(name: "香港", hostname: "one.test", username: "ops")
        let b = SSHHost(name: "东京", hostname: "two.test", username: "ops")
        let both = [a,b]
        for text in ["@未知 安装", "@香港", "@香港 @东京 安装", "安装 @东京", "@", "＠香港安装"] {
            XCTAssertThrowsError(try ChatRoute.parse(text, hosts: both, pinned: nil))
        }
        XCTAssertThrowsError(try ChatRoute.parse("@东京 查询", hosts: both, pinned: a.id))
        XCTAssertThrowsError(try ChatRoute.parse("查询", hosts: [a], pinned: b.id))
        let route = try ChatRoute.parse("＠香港 安装 nginx", hosts: both, pinned: nil)
        XCTAssertEqual(route.host, a)
        XCTAssertEqual(route.body, "安装 nginx")
        XCTAssertEqual(try ChatRoute.parse("检查日志", hosts: both, pinned: b.id).host, b)
        XCTAssertNil(try ChatRoute.parse("查找 user@example.org", hosts: both, pinned: nil).host)
        var alias = b
        alias.name = a.name
        XCTAssertThrowsError(try ChatRoute.parse("@香港 查询", hosts: [a,alias], pinned: nil))
    }

    func testChatRankingAndLockedTargetRoundTrip() throws {
        let node = node("生产", cores: 8, load: 1, disk: 80)
        var h = node.host
        h.hostPublicKeys = ["sample"]
        let profile = ResourceProfile(sample: node.sample)
        let selection = ChatSelection(use: .compute, size: 0, now: now)
        XCTAssertEqual(selection.rank([h], profiles: [h.id: profile]).first { $0.score != nil }?.host, h)
        var excluded = profile
        excluded.excluded = true
        XCTAssertNil(selection.rank([h], profiles: [h.id: excluded]).first { $0.score != nil })
        var task = TaskRecord(workspaceID: node.workspace.id,title:"检查")
        task.lockedConnection = h
        let saved = try JSONEncoder().encode(task)
        XCTAssertEqual(try JSONDecoder().decode(TaskRecord.self,from:saved).lockedConnection,h)
    }
}


extension RemoteCodexTests {
    func testDisabledEndpointStaysOutAfterAliasImport() {
        let a = SSHHost(name: "主连接", hostname: "203.0.113.9", username: "ops")
        let b = SSHHost(name: "新别名", hostname: a.hostname, username: "admin")
        XCTAssertEqual(FleetEndpoint.pool([a,b], profiles: [:], spaces: []).count, 1)
        XCTAssertTrue(FleetEndpoint.pool([a,b], profiles: [a.id: ResourceProfile(fleetMember: false)], spaces: []).isEmpty)
    }

    func testSelectionSampleBoundary() {
        var host = SSHHost(name: "归档", hostname: "archive.example.com", username: "ops")
        let selection = ChatSelection(use: .archive, size: 100, now: now)
        XCTAssertFalse(selection.needsSample(host, ResourceProfile()))
        host.hostPublicKeys = ["sample"]
        for age in [-1, 0, 59, 60] {
            let sample = CapacitySample(date: now.addingTimeInterval(-Double(age)), cores: 4, load: 1, freeGiB: 200, memoryGiB: 8)
            XCTAssertEqual(selection.needsSample(host, ResourceProfile(sample: sample)), age < 0 || age >= 60)
            XCTAssertTrue(selection.needsSample(host, ResourceProfile(sample: sample, failed: true)))
        }
        XCTAssertFalse(ChatSelection(use: .download, size: 100, now: now).needsSample(host, ResourceProfile()))
    }
}
