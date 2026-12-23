import XCTest
@testable import SSHFoxMac

final class PaneLayoutTests: XCTestCase {
    private let a = UUID(), b = UUID(), c = UUID()

    func testSplitPutsNewPaneAfterTarget() {
        let tree = PaneNode.leaf(a).splitting(a, axis: .horizontal, newPane: b)
        XCTAssertEqual(tree.leaves, [a, b])
        guard case .split(_, let axis, let ratio, _, _) = tree else { return XCTFail() }
        XCTAssertEqual(axis, .horizontal)
        XCTAssertEqual(ratio, 0.5)
    }

    func testSplitOnlyTouchesTarget() {
        let tree = PaneNode.leaf(a)
            .splitting(a, axis: .horizontal, newPane: b)
            .splitting(b, axis: .vertical, newPane: c)
        XCTAssertEqual(tree.leaves, [a, b, c])
        // 对不存在的窗格分屏不改变树。
        XCTAssertEqual(tree.splitting(UUID(), axis: .vertical, newPane: UUID()), tree)
    }

    func testRemovingPromotesSibling() {
        let tree = PaneNode.leaf(a)
            .splitting(a, axis: .horizontal, newPane: b)
            .splitting(b, axis: .vertical, newPane: c)
        let removed = tree.removing(b)
        XCTAssertEqual(removed?.leaves, [a, c])
        XCTAssertEqual(removed?.removing(a), .leaf(c))
        XCTAssertNil(PaneNode.leaf(a).removing(a))
    }

    func testRatioIsClamped() {
        let splitID = UUID()
        let tree = PaneNode.leaf(a).splitting(a, axis: .horizontal, newPane: b, splitID: splitID)
        guard case .split(_, _, let low, _, _) = tree.settingRatio(-1, forSplit: splitID),
              case .split(_, _, let high, _, _) = tree.settingRatio(5, forSplit: splitID),
              case .split(_, _, let mid, _, _) = tree.settingRatio(0.3, forSplit: splitID)
        else { return XCTFail() }
        XCTAssertEqual(low, PaneNode.ratioRange.lowerBound)
        XCTAssertEqual(high, PaneNode.ratioRange.upperBound)
        XCTAssertEqual(mid, 0.3, accuracy: 1e-9)
    }
}

final class TmuxNamingTests: XCTestCase {
    func testSmallestFreeSlot() {
        XCTAssertEqual(TmuxNaming.nextFreeSlot(used: []), 1)
        XCTAssertEqual(TmuxNaming.nextFreeSlot(used: [1, 2]), 3)
        // 关掉 1 号之后,新开的应该接回 1 号会话,而不是继续往上编号。
        XCTAssertEqual(TmuxNaming.nextFreeSlot(used: [2, 3]), 1)
    }

    func testSessionNameIsTmuxSafe() {
        let name = TmuxNaming.sessionName(slot: 12)
        XCTAssertEqual(name, "sshfox-mac-12")
        XCTAssertFalse(name.contains(".") || name.contains(":"))
    }
}

final class SSHConfigParserTests: XCTestCase {
    private func parse(_ text: String) -> [SSHConfigEntry] {
        SSHConfigParser.parse(text, defaultUser: "me", homeDirectory: "/Users/me")
    }

    func testBasicEntryAndDefaults() {
        let entries = parse("""
        # 注释
        Host mini
            HostName 192.168.1.10
            User dev
            Port 2222
            IdentityFile ~/.ssh/id_ed25519

        Host bare
        """)
        XCTAssertEqual(entries, [
            SSHConfigEntry(alias: "mini", hostname: "192.168.1.10", user: "dev", port: 2222,
                           identityFile: "/Users/me/.ssh/id_ed25519"),
            SSHConfigEntry(alias: "bare", hostname: "bare", user: "me", port: 22, identityFile: nil),
        ])
    }

    /// 第一次出现的值生效:末尾的 `Host *` 只兜底,不覆盖前面具体写过的选项。
    func testFirstValueWinsAndWildcardSuppliesDefaults() {
        let entries = parse("""
        Host web
            User deploy
        Host *
            User fallback
            Port 2200
        """)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].user, "deploy")
        XCTAssertEqual(entries[0].port, 2200)
    }

    func testMultiplePatternsEqualsSyntaxQuotesAndNegation() {
        let entries = parse("""
        Host a b *.internal
            HostName=%h.example.com
            IdentityFile "/keys/my key"
        Host * !b
            User shared
        """)
        XCTAssertEqual(entries.map(\.alias), ["a", "b"])
        XCTAssertEqual(entries[0].hostname, "a.example.com")
        XCTAssertEqual(entries[0].identityFile, "/keys/my key")
        XCTAssertEqual(entries[0].user, "shared")
        XCTAssertEqual(entries[1].user, "me", "被 !b 排除的主机不应拿到该块的 User")
    }

    func testMatchBlocksAreSkipped() {
        let entries = parse("""
        Match host foo exec "true"
            User wrong
        Host foo
            HostName foo.example
        """)
        XCTAssertEqual(entries.first?.user, "me")
    }

    func testGlob() {
        XCTAssertTrue(SSHConfigParser.glob("*.example.com", "a.example.com"))
        XCTAssertTrue(SSHConfigParser.glob("web-?", "WEB-1"))
        XCTAssertFalse(SSHConfigParser.glob("web-?", "web-10"))
        XCTAssertTrue(SSHConfigParser.glob("*", "anything"))
    }
}

@MainActor
final class LocalPaneTests: XCTestCase {
    func testLocalSplitsAndRemoteSlotAllocation() {
        let workspace = TerminalWorkspace(hosts: HostStore(appState: AppState()))
        defer { workspace.closeAll() }
        workspace.openLocalTab()
        workspace.splitFocused(.horizontal, kind: .workspace(hostID: SSHHost.localID, workspaceID: UUID()))
        XCTAssertEqual(workspace.focusedPane?.kind, .local)
        workspace.splitFocused(.vertical, kind: .tmux(hostID: SSHHost.localID, session: "test"))
        XCTAssertEqual(workspace.focusedPane?.kind, .local)
        workspace.focusOrOpenSSH(hostID: SSHHost.localID)
        XCTAssertEqual(workspace.tabs.count, 1)
        let remote = UUID()
        workspace.openSSHTab(hostID: remote)
        workspace.splitFocused(.horizontal)
        XCTAssertEqual(workspace.focusedPane?.kind, .ssh(hostID: remote, slot: 2))
    }
}

@MainActor
final class TabRenameTests: XCTestCase {
    func testRenameTrimsAndBlankRestoresDefault() throws {
        let workspace = TerminalWorkspace(hosts: HostStore(appState: AppState()))
        workspace.openLocalTab()
        workspace.openLocalTab()
        let first = workspace.tabs[0].id, second = workspace.tabs[1].id
        workspace.renamingTabID = first
        workspace.renameTab(first, to: "  日志  ")
        XCTAssertEqual(workspace.tabs[0].customTitle, "日志")
        XCTAssertNil(workspace.tabs[1].customTitle, "改名只影响那一个标签页")
        XCTAssertNil(workspace.renamingTabID)
        workspace.renameTab(first, to: "   ")
        XCTAssertNil(workspace.tabs[0].customTitle)
        _ = second
        workspace.closeAll()
    }
}

final class IdentityFileLoaderTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("idload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func keygen(_ name: String, passphrase: String = "") throws -> String {
        let path = dir.appendingPathComponent(name).path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = ["-q", "-t", "ed25519", "-N", passphrase, "-f", path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return path
    }

    func testReadsUnencryptedKey() throws {
        let path = try keygen("id_ok")
        guard case .success(let text) = IdentityFileLoader.load(path: path) else {
            return XCTFail("应当读取成功")
        }
        XCTAssertTrue(text.contains("PRIVATE KEY"))
    }

    func testMissingFile() {
        let path = dir.appendingPathComponent("nope").path
        XCTAssertEqual(IdentityFileLoader.load(path: path), .failure(.missing(path)))
    }

    func testPublicKeyIsRejected() throws {
        let path = try keygen("id_pub") + ".pub"
        XCTAssertEqual(IdentityFileLoader.load(path: path), .failure(.invalid("指向的是公钥")))
    }

    func testPassphraseKeyIsRejectedWithReason() throws {
        let path = try keygen("id_enc", passphrase: "secret-pass")
        guard case .failure(.invalid(let reason)) = IdentityFileLoader.load(path: path) else {
            return XCTFail("带 passphrase 的私钥应当被拒绝")
        }
        XCTAssertTrue(reason.contains("passphrase"))
    }
}

final class LocalShellTests: XCTestCase {
    func testExitStatusDescription() {
        XCTAssertEqual(LocalShellSession.describeExit(status: 0), "shell 已退出。")
        XCTAssertEqual(LocalShellSession.describeExit(status: 3 << 8), "shell 已退出(退出码 3)。")
        XCTAssertEqual(LocalShellSession.describeExit(status: 1), "shell 被信号 1 结束。")
    }

    func testEnvironmentDropsDebuggerVariablesAndSetsTerm() {
        let base = LocalShell.environment()
        for key in ["TERM", "COLORTERM", "TERM_PROGRAM"] { XCTAssertNil(base[key]) }
        let env = LocalShellSession.environment()
        XCTAssertTrue(env.contains("TERM_PROGRAM=SSHFox"))
        XCTAssertTrue(env.contains("COLORTERM=truecolor"))
        XCTAssertTrue(env.contains("TERM=xterm-256color"))
        XCTAssertFalse(env.contains { $0.hasPrefix("DYLD_") })
    }
}

/// 钥匙串在 macOS 上(非沙盒、文件型钥匙串)能否正常读写:`KeychainStore` 是照 iOS 写的,
/// 带了 `kSecAttrAccessible…ThisDeviceOnly`,这里确认它在 Mac 上不会让写入失败。
final class KeychainOnMacTests: XCTestCase {
    func testRoundTrip() {
        let store = KeychainStore(service: "dev.ninesun.SSHFoxMac.tests")
        let key = "roundtrip-\(UUID().uuidString)"
        defer { store.delete(key: key) }
        XCTAssertTrue(store.save(key: key, value: "first"))
        XCTAssertTrue(store.save(key: key, value: "second"))
        XCTAssertEqual(store.read(key: key), "second")
        store.delete(key: key)
        XCTAssertNil(store.read(key: key))
    }

    /// 老版本存在文件式钥匙串里的凭据:第一次读时搬进数据保护钥匙串,老条目随即删掉。
    func testLegacyItemMigratesOnRead() async {
        let service = "dev.ninesun.SSHFoxMac.tests.\(UUID().uuidString)"
        let store = KeychainStore(service: service)
        let key = "migrate-\(UUID().uuidString)"
        defer { store.delete(key: key) }
        XCTAssertTrue(store.writeLegacyForTesting(key: key, value: "old-secret"))

        XCTAssertEqual(store.read(key: key), "old-secret")
        XCTAssertNil(store.legacyValueForTesting(key: key), "老条目应在搬完后删除")
        // 换个实例(没有缓存)也能从新钥匙串读到。
        XCTAssertEqual(KeychainStore(service: service).read(key: key), "old-secret")

        store.delete(key: key)
        XCTAssertNil(KeychainStore(service: service).read(key: key))
    }
}

@MainActor
final class ClipboardHistoryTests: XCTestCase {
    func testDeduplicatesAndKeepsNewestFirst() {
        let history = ClipboardHistory()
        history.clearUnpinned()
        history.record("a")
        history.record("b")
        history.record("a")
        XCTAssertEqual(history.entries.filter { !$0.pinned }.map(\.text), ["a", "b"])
    }

    func testIgnoresBlankText() {
        let history = ClipboardHistory()
        history.clearUnpinned()
        let before = history.entries.count
        history.record("   \n")
        XCTAssertEqual(history.entries.count, before)
    }

    func testTrimKeepsPinnedEntries() {
        let history = ClipboardHistory()
        history.clearUnpinned()
        history.record("keep-me")
        let keep = history.entries.first { $0.text == "keep-me" }!
        history.togglePin(keep.id)
        for i in 0..<(ClipboardHistory.maxEntries + 20) { history.record("item \(i)") }
        XCTAssertLessThanOrEqual(history.entries.count, ClipboardHistory.maxEntries)
        XCTAssertTrue(history.entries.contains { $0.text == "keep-me" && $0.pinned })
        // 测试不该在本机留下置顶数据。
        history.delete(keep.id)
    }
}

final class MemoOrderTests: XCTestCase {
    func testPinnedFirstThenRecent() {
        let old = Memo(title: "old", updatedAt: Date(timeIntervalSince1970: 1))
        let new = Memo(title: "new", updatedAt: Date(timeIntervalSince1970: 2))
        var pinned = Memo(title: "pinned", updatedAt: Date(timeIntervalSince1970: 0))
        pinned.pinned = true
        let sorted = [old, new, pinned].sorted(by: MemoStore.order)
        XCTAssertEqual(sorted.map(\.title), ["pinned", "new", "old"])
    }

    func testDisplayTitleFallsBackToFirstLine() {
        XCTAssertEqual(Memo(title: " ", body: "\nfirst\nsecond").displayTitle, "first")
        XCTAssertEqual(Memo(title: "").displayTitle, "无标题")
    }
}
