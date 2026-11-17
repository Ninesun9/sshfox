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

    func testReadOnlyBlocksOnlyWritesIntoSharedFolder() {
        let root = "/home/dev/sshfox-shared"
        // 只取不放:根本身(新建文件夹、上传到根)和里面任何位置都拦。
        XCTAssertTrue(RemotePath.blocksSharedWrite(to: root, sharedRealRoot: root, readOnly: true))
        XCTAssertTrue(RemotePath.blocksSharedWrite(to: root + "/a/b.txt", sharedRealRoot: root, readOnly: true))
        // 公共文件夹以外照常可写,包括名字前缀相同的兄弟目录。
        XCTAssertFalse(RemotePath.blocksSharedWrite(to: "/home/dev/project/x", sharedRealRoot: root, readOnly: true))
        XCTAssertFalse(RemotePath.blocksSharedWrite(to: root + "-old/x", sharedRealRoot: root, readOnly: true))
        // 没开只取不放、或公共文件夹关着(根未知)时不拦。
        XCTAssertFalse(RemotePath.blocksSharedWrite(to: root + "/a", sharedRealRoot: root, readOnly: false))
        XCTAssertFalse(RemotePath.blocksSharedWrite(to: root + "/a", sharedRealRoot: nil, readOnly: true))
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
