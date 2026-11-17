import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

final class FileBrowserTests: XCTestCase {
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

    func testSharedReference() {
        let root = "/home/dev/sshfox-shared"
        XCTAssertEqual(RemotePath.sharedReference(for: root, sharedRealRoot: root), "@shared")
        XCTAssertEqual(RemotePath.sharedReference(for: root + "/a/b.png", sharedRealRoot: root), "@shared/a/b.png")
        XCTAssertNil(RemotePath.sharedReference(for: root + "-other/x", sharedRealRoot: root))
        XCTAssertNil(RemotePath.sharedReference(for: root + "/x", sharedRealRoot: nil))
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
