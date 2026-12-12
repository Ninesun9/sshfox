import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

final class BackupTests: XCTestCase {
    /// 测试里用最低迭代次数,免得每个用例都算半秒。
    private let fastIterations = BackupCrypto.acceptedIterations.lowerBound

    private func samplePayload() -> BackupPayload {
        let host = SSHHost(name: "mini", hostname: "10.0.0.2", username: "dev")
        return BackupPayload(
            hosts: [host],
            hostSecrets: [host.id.uuidString: "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n"],
            workspaces: [Workspace(hostID: host.id, name: "app", remotePath: "/srv/app")],
            modelConfigs: [ModelConfiguration.deepSeekPreset()],
            modelAPIKeys: ["k": "sk-123"],
            localSkills: [LocalSkill(name: "review", summary: "s", body: "b")]
        )
    }

    func testRestoringCredentialsRequiresSameEndpoint() {
        let host = SSHHost(name: "原名", hostname: "a", username: "dev")
        var changed = host
        changed.name = "改名"
        XCTAssertTrue(BackupArchive.sameEndpoint(host, changed))
        changed.port = 2222
        XCTAssertFalse(BackupArchive.sameEndpoint(host, changed))
        changed = host
        changed.hostPublicKeys = ["new"]
        XCTAssertFalse(BackupArchive.sameEndpoint(host, changed))
        changed = host
        changed.hostname = "b"
        XCTAssertFalse(BackupArchive.sameEndpoint(host, changed))
        let model = ModelConfiguration.deepSeekPreset()
        var other = model
        other.baseURL = "https://example.invalid/v1"
        XCTAssertFalse(BackupArchive.sameEndpoint(model, other))
        XCTAssertTrue(BackupArchive.sameEndpoint(model, model))
    }

    func testRoundTrip() throws {
        let payload = samplePayload()
        let sealed = try BackupCrypto.encrypt(
            BackupArchive.encode(payload), password: "correct horse", iterations: fastIterations
        )
        let opened = try BackupArchive.open(sealed, password: "correct horse")
        XCTAssertEqual(opened.hosts, payload.hosts)
        XCTAssertEqual(opened.hostSecrets, payload.hostSecrets)
        XCTAssertEqual(opened.workspaces, payload.workspaces)
        XCTAssertEqual(opened.modelAPIKeys, payload.modelAPIKeys)
        XCTAssertEqual(opened.localSkills, payload.localSkills)
        XCTAssertTrue(opened.includesSecrets)
    }

    /// 凭据绝不能以明文出现在文件里。
    func testSecretsAreNotInPlaintext() throws {
        let sealed = try BackupCrypto.encrypt(
            BackupArchive.encode(samplePayload()), password: "correct horse", iterations: fastIterations
        )
        let text = String(decoding: sealed, as: UTF8.self)
        for needle in ["sk-123", "OPENSSH", "10.0.0.2", "mini"] {
            XCTAssertFalse(text.contains(needle), "\(needle) 不应出现在备份文件明文里")
        }
    }

    func testWrongPasswordFails() throws {
        let sealed = try BackupCrypto.encrypt(Data("x".utf8), password: "password-1", iterations: fastIterations)
        XCTAssertThrowsError(try BackupCrypto.decrypt(sealed, password: "password-2")) { error in
            XCTAssertEqual(error as? BackupCrypto.Failure, .wrongPasswordOrDamaged)
        }
    }

    func testTamperedCiphertextFails() throws {
        let sealed = try BackupCrypto.encrypt(Data("hello".utf8), password: "password-1", iterations: fastIterations)
        var envelope = try BackupCrypto.envelope(of: sealed)
        envelope.sealed[envelope.sealed.count - 1] ^= 0x01
        let tampered = try JSONEncoder().encode(envelope)
        XCTAssertThrowsError(try BackupCrypto.decrypt(tampered, password: "password-1"))
    }

    func testShortPasswordRejected() {
        XCTAssertThrowsError(try BackupCrypto.encrypt(Data(), password: "short")) { error in
            XCTAssertEqual(error as? BackupCrypto.Failure, .passwordTooShort)
        }
    }

    func testWeakenedParametersRejected() throws {
        let sealed = try BackupCrypto.encrypt(Data("x".utf8), password: "password-1", iterations: fastIterations)
        var envelope = try BackupCrypto.envelope(of: sealed)
        envelope.iterations = 1
        XCTAssertThrowsError(try BackupCrypto.envelope(of: JSONEncoder().encode(envelope))) { error in
            XCTAssertEqual(error as? BackupCrypto.Failure, .unsupportedParameters)
        }
    }

    func testNewerVersionRejected() throws {
        let sealed = try BackupCrypto.encrypt(Data("x".utf8), password: "password-1", iterations: fastIterations)
        var envelope = try BackupCrypto.envelope(of: sealed)
        envelope.version = BackupCrypto.currentVersion + 1
        XCTAssertThrowsError(try BackupCrypto.envelope(of: JSONEncoder().encode(envelope))) { error in
            XCTAssertEqual(error as? BackupCrypto.Failure, .unsupportedVersion(BackupCrypto.currentVersion + 1))
        }
    }

    func testNonBackupFileRejected() {
        XCTAssertThrowsError(try BackupCrypto.envelope(of: Data("{\"a\":1}".utf8))) { error in
            XCTAssertEqual(error as? BackupCrypto.Failure, .notABackup)
        }
        XCTAssertThrowsError(try BackupCrypto.envelope(of: Data([0xFF, 0x00])))
    }

    /// 老版本的备份(少字段)要能被新版本读进来。
    func testPayloadToleratesMissingOptionalHostFields() throws {
        let json = """
        {"schemaVersion":1,"createdAt":815000000,"hosts":[{"id":"6E2D1C7A-3E0B-4F39-9E43-7D6A1B2C3D4E","name":"m","hostname":"h","port":22,"username":"u","authMethod":"password"}],"hostSecrets":{},"workspaces":[],"modelConfigs":[],"modelAPIKeys":{},"localSkills":[]}
        """
        let payload = try BackupArchive.decode(Data(json.utf8))
        XCTAssertEqual(payload.hosts.first?.name, "m")
        XCTAssertFalse(payload.includesSecrets)
    }

    func testSuggestedFilename() {
        let name = BackupArchive.suggestedFilename(date: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(name.hasSuffix(".sshfoxbackup"))
        XCTAssertTrue(name.hasPrefix("SSHFox-备份-"))
    }
}
