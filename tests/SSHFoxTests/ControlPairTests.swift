import XCTest
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

final class ControlPairTests: XCTestCase {
    private func makeHost() -> SSHHost {
        var host = SSHHost(name: "测试", hostname: "test.invalid", username: "dev")
        host.hostPublicKeys = ["first", "second"]
        return host
    }

    func testPairAcrossDifferentLocalHostIDs() throws {
        let a = try ControlPair.Invitation(host: makeHost())
        var other = makeHost()
        other.hostname = "other.invalid"
        other.hostPublicKeys = ["second", "first"]
        let b = try ControlPair.Invitation(host: other)
        let left = try a.match(b.code)
        let right = try b.match(a.code)
        XCTAssertEqual(left.channel, right.channel)
        XCTAssertEqual(left.channel.count, 64)
        XCTAssertTrue(left.channel.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        XCTAssertEqual(left.localID, right.peerID)
        XCTAssertEqual(left.peerID, right.localID)
        XCTAssertEqual(left.verification, right.verification)
        let data = Data("审批内容".utf8)
        let sealed = try left.seal(data, context: "test/1")
        XCTAssertNotEqual(sealed, try left.seal(data, context: "test/1"))
        XCTAssertEqual(try left.open(sealed, context: "test/1", sender: left.localID), data)
        XCTAssertEqual(try right.open(sealed, context: "test/1", sender: right.peerID), data)
        XCTAssertThrowsError(try right.open(sealed, context: "test/2", sender: right.peerID))
        XCTAssertThrowsError(try right.open(sealed, context: "test/1", sender: right.localID))
        XCTAssertThrowsError(try right.open(sealed, context: "test/1", sender: "unknown"))
        for index in [0, 64, sealed.count - 1] {
            var corrupt = sealed
            corrupt[index] ^= 1
            XCTAssertThrowsError(try right.open(corrupt, context: "test/1", sender: right.peerID))
        }
    }

    func testRejectsWrongHostOrSelfAndRekeyInvalidatesOldCiphertext() throws {
        var host = makeHost()
        let a = try ControlPair.Invitation(host: host)
        XCTAssertThrowsError(try a.match(a.code))
        XCTAssertThrowsError(try a.match("无效配对码"))
        let b = try ControlPair.Invitation(host: host)
        let old = try a.match(b.code)
        let next = try ControlPair.Invitation(host: host).match(b.code)
        XCTAssertNotEqual(old.channel, next.channel)
        let bytes = try b.match(a.code).seal(Data("消息".utf8), context: "test")
        XCTAssertThrowsError(try next.open(bytes, context: "test", sender: next.peerID))
        host.username = "another"
        XCTAssertThrowsError(try a.match(ControlPair.Invitation(host: host).code))
        host.username = "dev"
        host.hostPublicKeys = ["different"]
        XCTAssertThrowsError(try a.match(ControlPair.Invitation(host: host).code))
        host.hostPublicKeys = nil
        XCTAssertThrowsError(try ControlPair.Invitation(host: host))
        XCTAssertThrowsError(try ControlPair.Invitation(host: .local))
    }

    @MainActor
    func testBoundKeychainAndImmediateRevocation() throws {
        let store = KeychainStore(service: "dev.ninesun.SSHFox.control.tests.\(UUID().uuidString)")
        let host = makeHost()
        defer { ControlPair.revoke(hostID: host.id, keychain: store) }
        let a = try ControlPair.Invitation(host: host)
        let b = try ControlPair.Invitation(host: host)
        let pair = try a.match(b.code)
        XCTAssertNil(try ControlPair.load(host: host, keychain: store))
        try pair.save(host: host, keychain: store)
        let active = try XCTUnwrap(ControlPair.load(host: host, keychain: store))
        XCTAssertEqual(active.channel, pair.channel)
        XCTAssertThrowsError(try pair.save(host: host, keychain: store))
        var changed = host
        changed.port = 2222
        XCTAssertThrowsError(try ControlPair.load(host: changed, keychain: store))
        let sealed = try active.seal(Data(), context: "test")
        ControlPair.revoke(hostID: host.id, keychain: store)
        XCTAssertNil(try ControlPair.load(host: host, keychain: store))
        XCTAssertThrowsError(try active.seal(Data(), context: "test"))
        XCTAssertThrowsError(try active.open(sealed, context: "test", sender: pair.localID))
    }
}
