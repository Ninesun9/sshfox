import XCTest
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

final class ResourcePoolTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var profile: ResourceProfile {
        ResourceProfile(mbps: 800, trafficGiB: 50, sample: CapacitySample(date: now, cores: 8, load: 2, freeGiB: 100, memoryGiB: 2))
    }

    func testParseAndRejectIncompleteMeasurements() throws {
        let sample = try XCTUnwrap(CapacitySample.parse("欢迎\nSSHFoxCapacity|8|2.0|104857600|2097152\n", now: now))
        XCTAssertEqual(sample, profile.sample)
        for line in ["0|0|1|2", "1|nan|1|2", "1|2||4", "2|3|-1|2", "2|1|3"] {
            XCTAssertNil(CapacitySample.parse("SSHFoxCapacity|" + line))
        }
    }

    func testDownloadLimitsAndRanking() {
        var p = profile
        XCTAssertEqual(p.assessment(.download, size: 50, now: now).score, 800)
        XCTAssertNil(p.assessment(.download, size: 51, now: now).score)
        p.mbps = nil
        XCTAssertNil(p.assessment(.download, size: 1, now: now).score)
        XCTAssertEqual(p.assessment(.compute, size: 20, now: now).score, 6)
        XCTAssertEqual(p.assessment(.archive, size: 99, now: now).score, 100)
        XCTAssertNil(p.assessment(.archive, size: 101, now: now).score)
    }

    func testIgnoreStaleExcludedFailedAndExpired() {
        for use in ResourceUse.allCases {
            var p = profile
            XCTAssertNil(p.assessment(use, size: 0, now: now.addingTimeInterval(600)).score)
            p.excluded = true
            XCTAssertNil(p.assessment(use, size: 0, now: now).score)
            p.excluded = nil
            p.failed = true
            XCTAssertNil(p.assessment(use, size: 0, now: now).score)
            p.failed = nil
            p.expiry = now
            XCTAssertNil(p.assessment(use, size: 0, now: now).score)
        }
    }

    func testCoordinatorSeesCapacityWithoutProbeOrDirectory() {
        var p = profile
        p.path = "/private/project"
        let host = CoordinatorSnapshot.HostInfo(name: "归档机", checkedAt: nil, complete: false,
            tmuxAvailable: false, jobs: [], agents: [], sessionCount: 0, resource: p)
        let text = CoordinatorTools.runBoard(CoordinatorSnapshot(now: now, tasks: [], hosts: [host]))
        XCTAssertTrue(text.contains("800 Mbps"))
        XCTAssertTrue(text.contains("可用磁盘"))
        XCTAssertFalse(text.contains("/private/project"))
    }

    func testReminderAndRenewal() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let start = cal.startOfDay(for: now)
        var p = profile
        p.expiry = start.addingTimeInterval(10*86400)
        XCTAssertNil(p.reminder(now: now, calendar: cal))
        p.leadDays = 7
        XCTAssertEqual(p.reminder(now: now, calendar: cal), start.addingTimeInterval(3*86400 + 9*3600))
        p.expiry = start
        XCTAssertEqual(p.reminder(now: now, calendar: cal), now.addingTimeInterval(5))
        p.expiry = start.addingTimeInterval(-86400)
        XCTAssertNil(p.reminder(now: now, calendar: cal))
        XCTAssertEqual(try JSONDecoder().decode(ResourceProfile.self, from: JSONEncoder().encode(p)), p)
    }

    #if os(macOS)
    func testMacProbeAndQuotedPath() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("资源 ' $HOME " + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", CapacitySample.command(path: root.path)]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        XCTAssertNotNil(CapacitySample.parse(output), output)
    }
    #endif
}

final class FileExchangeTests: XCTestCase {
    func testAliasesQuotaAndRenewal() {
        let host = SSHHost(name: "源", hostname: "host", username: "user")
        let alias = SSHHost(name: "别名", hostname: "HOST", username: "user")
        let other = SSHHost(name: "目标", hostname: "other", username: "user")
        XCTAssertEqual(FileExchange.peers(of: host, among: [host, alias, other]), [other])
        let now = Date()
        var p = ResourceProfile(trafficGiB: 1)
        XCTAssertTrue(FileExchange.eligible(p, bytes: 1 << 30, now: now))
        XCTAssertFalse(FileExchange.eligible(p, bytes: (1 << 30) + 1, now: now))
        p.expiry = now
        XCTAssertFalse(FileExchange.eligible(p, bytes: 1, now: now))
        p.expiry = nil
        p.excluded = true
        XCTAssertFalse(FileExchange.eligible(p, bytes: 1, now: now))
    }

    func testCacheOnlyIncludesVisibleRegularFiles() {
        func entry(_ name: String, _ kind: RemoteFileEntry.Kind) -> RemoteFileEntry {
            RemoteFileEntry(name: name, path: "/cache/" + name, kind: kind, size: 1, modifiedAt: nil, permissions: nil)
        }
        let file = entry("A.txt", .file)
        let list = [file, entry(".private", .file), entry("link", .symlink), entry("dir", .directory), entry("../x", .file)]
        XCTAssertEqual(FileExchange.visible(list, query: ""), [file])
        XCTAssertEqual(FileExchange.visible(list, query: "a.TXT"), [file])
        XCTAssertEqual(FileExchange.visible(list, query: "bin"), [])
        XCTAssertEqual(FileExchange.freeBytes("banner\nSSHFoxFree|100\n"), 102400)
        XCTAssertNil(FileExchange.freeBytes("SSHFoxFree|18446744073709551615"))
        XCTAssertNil(FileBrowserModel.relayTotal(UInt64.max))
    }
}

extension ResourcePoolTests {
    @MainActor
    func testDelegationSkipsSenderAliasesAndExpiredMachines() {
        let source = SSHHost(name: "本项目", hostname: "a", username: "me")
        let alias = SSHHost(name: "同机", hostname: "a", username: "other")
        let old = SSHHost(name: "到期", hostname: "b", username: "me")
        let slow = SSHHost(name: "低带宽", hostname: "c", username: "me")
        let fast = SSHHost(name: "大带宽", hostname: "d", username: "me")
        let hosts = [source, alias, old, slow, fast]
        let spaces = hosts.map { Workspace(hostID: $0.id, name: "收件", remotePath: "/private/data") }
        var profiles = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, profile) })
        profiles[old.id]?.expiry = now
        profiles[slow.id]?.mbps = 10
        let answer = TaskMailCourier.recommendation(from: source, hosts: hosts, workspaces: spaces,
            profiles: profiles, use: .download, size: 10, now: now)
        XCTAssertTrue(answer.contains(spaces[4].id.uuidString))
        XCTAssertFalse(answer.contains("/private/data"))
        let extra = Workspace(hostID: fast.id, name: "另一个项目", remotePath: "/other")
        let multiple = spaces + [extra]
        let fallback = TaskMailCourier.recommendation(from: source, hosts: hosts, workspaces: multiple,
            profiles: profiles, use: .download, size: 10, now: now)
        XCTAssertTrue(fallback.contains(spaces[3].id.uuidString))
        profiles[fast.id]?.inboxWorkspaceID = extra.id
        let chosen = TaskMailCourier.recommendation(from: source, hosts: hosts, workspaces: multiple,
            profiles: profiles, use: .download, size: 10, now: now)
        XCTAssertTrue(chosen.contains(extra.id.uuidString))
        let none = TaskMailCourier.recommendation(from: source, hosts: hosts, workspaces: spaces,
            profiles: profiles, use: .download, size: 51, now: now)
        XCTAssertTrue(none.contains("暂无"))
    }
}
