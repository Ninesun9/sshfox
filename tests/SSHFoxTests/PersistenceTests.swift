import XCTest
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

@MainActor
final class PersistenceTests: XCTestCase {
    private func isolated(_ test: (URL) throws -> Void) throws {
        let saved = JSONStore.baseDirectory
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        JSONStore.baseDirectory = root
        defer {
            JSONStore.baseDirectory = saved
            try? FileManager.default.removeItem(at: root)
        }
        try test(root)
    }

    private func database() -> AppDatabase {
        AppDatabase(keychain: KeychainStore(service: "dev.ninesun.SSHFox.tests.\(UUID().uuidString)"))
    }

    func testMissingFileIsWritableAndDeletionIsIdempotent() throws {
        try isolated { _ in
            guard case .missing = JSONStore.loadResult([Int].self, from: "new.json") else { return XCTFail() }
            XCTAssertTrue(JSONStore.save([1], to: "new.json"))
            XCTAssertEqual(JSONStore.load([Int].self, from: "new.json"), [1])
            XCTAssertTrue(JSONStore.delete(filename: "new.json"))
            XCTAssertTrue(JSONStore.delete(filename: "new.json"))
        }
    }

    func testReadFailureProtectsOriginalOnlyInItsDirectory() throws {
        try isolated { root in
            let url = root.appendingPathComponent("hosts.json")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            let db = database()
            XCTAssertNotNil(db.storageWarning)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            XCTAssertFalse(JSONStore.delete(filename: "hosts.json"))
            try FileManager.default.removeItem(at: url)
            XCTAssertFalse(JSONStore.save([1], to: "hosts.json"))
            try isolated { _ in XCTAssertTrue(JSONStore.save([2], to: "hosts.json")) }
        }
    }

    func testMalformedAndEmptyTranscriptsAreQuarantined() throws {
        try isolated { root in
            let db = database()
            for data in [Data(), Data("{".utf8)] {
                let id = UUID()
                let name = "transcript-\(id.uuidString)"
                try data.write(to: root.appendingPathComponent(name + ".json"))
                XCTAssertTrue(db.loadTranscript(taskID: id).isEmpty)
                XCTAssertNotNil(db.storageWarning)
                let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
                let backup = try XCTUnwrap(files.first { $0.hasPrefix(name + ".corrupt-") })
                XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(backup)), data)
                db.dismissStorageWarning()
            }
        }
    }

    func testReservationRequiresDurableUniqueJob() throws {
        try isolated { root in
            let db = database()
            let job = JobRecord(id: "test", taskID: UUID(), workspaceID: UUID(), command: "true", cwd: "/", state: .unknown)
            let url = root.appendingPathComponent("jobs.json")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            XCTAssertFalse(db.reserveJob(job))
            XCTAssertTrue(db.jobs.isEmpty)
            XCTAssertNotNil(db.storageWarning)
            try FileManager.default.removeItem(at: url)
            XCTAssertTrue(db.reserveJob(job))
            XCTAssertFalse(db.reserveJob(job))
            XCTAssertEqual(database().jobs.map(\.id), [job.id])
        }
    }

    func testDeleteNeverRemovesDirectoryContents() throws {
        try isolated { root in
            let url = root.appendingPathComponent("jobs.json")
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            let child = url.appendingPathComponent("keep")
            try Data([7]).write(to: child)
            XCTAssertFalse(JSONStore.delete(filename: "jobs.json"))
            XCTAssertEqual(try Data(contentsOf: child), Data([7]))
        }
    }

    #if os(macOS)
    func testPanelStoresReportWriteFailuresAndRecover() throws {
        try isolated { root in
            let memo = MemoStore()
            let snippets = SnippetStore()
            let clipboard = ClipboardHistory()
            let paths = ["memos.json", "snippets.json", "clipboard-pinned.json"].map { root.appendingPathComponent($0) }
            for path in paths { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false) }
            clipboard.record("测试内容")
            let id = try XCTUnwrap(clipboard.entries.first?.id)
            for failed in [true, false] {
                memo.create(hostID: nil)
                snippets.upsert(Snippet(title: "示例", text: "true"))
                clipboard.togglePin(id)
                XCTAssertEqual(memo.storageWarning != nil, failed)
                XCTAssertEqual(snippets.storageWarning != nil, failed)
                XCTAssertEqual(clipboard.storageWarning != nil, failed)
                if failed { for path in paths { try FileManager.default.removeItem(at: path) } }
            }
        }
    }
    #endif
}
