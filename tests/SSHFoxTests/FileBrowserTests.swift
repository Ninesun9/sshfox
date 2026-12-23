import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

final class FileBrowserTests: XCTestCase {
    func testTransferActionsFollowState() {
        var transfer = FileBrowserModel.Transfer(name: "文件", direction: .download, total: 10)
        XCTAssertNil(transfer.action)
        transfer.canResume = true
        XCTAssertEqual(transfer.action, .pause)
        transfer.failure = "传输失败"
        XCTAssertNil(transfer.action)
        transfer.retry = {}
        XCTAssertEqual(transfer.action, .retry)
        transfer.paused = true
        XCTAssertEqual(transfer.action, .resume)
    }

    func testEditorRejectsOversizedAndBinaryData() throws {
        XCTAssertThrowsError(try EditableFile.decode(Data(repeating: 65, count: EditableFile.limit + 1)))
        XCTAssertThrowsError(try EditableFile.decode(Data([0xff])))
        XCTAssertThrowsError(try EditableFile.decode(Data([65, 0, 66])))
        let original = Data("\u{feff}配置\r\n".utf8)
        XCTAssertEqual(Data(try EditableFile.decode(original).utf8), original)
    }

    func testCheckpointRejectsChangedSource() throws {
        let checkpoint = FileCheckpoint()
        let version = FileCheckpoint.Version(size: 90, modified: Date(timeIntervalSince1970: 99))
        XCTAssertEqual(try checkpoint.resumeOffset(for: version), 0)
        checkpoint.advance(45)
        XCTAssertEqual(try checkpoint.resumeOffset(for: version), 45)
        XCTAssertThrowsError(try checkpoint.resumeOffset(for: .init(size: 70, modified: version.modified)))
        XCTAssertThrowsError(try checkpoint.resumeOffset(for: .init(size: 90, modified: Date(timeIntervalSince1970: 101))))
    }

    func testParent() {
        XCTAssertNil(RemotePath.parent(of: "/"))
        XCTAssertEqual(RemotePath.parent(of: "/home"), "/")
        XCTAssertEqual(RemotePath.parent(of: "/home/dev/"), "/home")
        XCTAssertNil(RemotePath.parent(of: "relative"))
    }

    func testBreadcrumbs() {
        let crumbs = RemotePath.breadcrumbs("/home/dev")
        XCTAssertEqual(crumbs.map(\.name), ["/", "home", "dev"])
        XCTAssertEqual(crumbs.map(\.path), ["/", "/home", "/home/dev"])
    }

    func testCumulativePrefixes() {
        XCTAssertEqual(RemotePath.cumulativePrefixes("~/a/b"), ["~/a", "~/a/b"])
        XCTAssertEqual(RemotePath.cumulativePrefixes("/srv/x"), ["/srv", "/srv/x"])
    }

    func testIsInside() {
        let root = "/home/dev/sshfox-cache"
        XCTAssertTrue(RemotePath.isInside(root, root: root))
        XCTAssertTrue(RemotePath.isInside(root + "/a/b.png", root: root))
        XCTAssertFalse(RemotePath.isInside(root + "-old/x", root: root), "名字前缀相同的兄弟目录不算")
        XCTAssertFalse(RemotePath.isInside("/home/dev", root: root))
    }

    func testUniqueName() {
        XCTAssertEqual(RemotePath.uniqueName("a.txt", existing: []), "a.txt")
        XCTAssertEqual(RemotePath.uniqueName("a.txt", existing: ["a.txt"]), "a (1).txt")
        XCTAssertEqual(RemotePath.uniqueName("a.txt", existing: ["a.txt", "a (1).txt"]), "a (2).txt")
        XCTAssertEqual(RemotePath.uniqueName("Makefile", existing: ["Makefile"]), "Makefile (1)")
        XCTAssertEqual(RemotePath.uniqueName(".bashrc", existing: [".bashrc"]), ".bashrc (1)")
    }

    func testNameProblem() {
        XCTAssertNotNil(RemotePath.nameProblem(""))
        XCTAssertNotNil(RemotePath.nameProblem(".."))
        XCTAssertNotNil(RemotePath.nameProblem("a/b"))
        XCTAssertNil(RemotePath.nameProblem("report.pdf"))
    }

    func testEntryKindFromMode() {
        XCTAssertEqual(RemoteFileEntry.kind(fromPermissions: 0o040755), .directory)
        XCTAssertEqual(RemoteFileEntry.kind(fromPermissions: 0o100644), .file)
        XCTAssertEqual(RemoteFileEntry.kind(fromPermissions: 0o120777), .symlink)
        XCTAssertEqual(RemoteFileEntry.kind(fromPermissions: nil), .other)
    }

    func testSortingPutsDirectoriesFirstWithNaturalOrder() {
        func entry(_ name: String, _ kind: RemoteFileEntry.Kind) -> RemoteFileEntry {
            RemoteFileEntry(name: name, path: "/x/" + name, kind: kind, size: nil, modifiedAt: nil, permissions: nil)
        }
        let sorted = RemoteFileEntry.sorted([
            entry("file10", .file), entry("zdir", .directory), entry("file2", .file), entry("adir", .directory),
        ])
        XCTAssertEqual(sorted.map(\.name), ["adir", "zdir", "file2", "file10"])
    }

    func testJoin() {
        XCTAssertEqual(RemoteFileEntry.join("/", "a"), "/a")
        XCTAssertEqual(RemoteFileEntry.join("/home", "a"), "/home/a")
    }
}
