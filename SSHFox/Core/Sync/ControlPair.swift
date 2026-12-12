import Foundation
import CryptoKit

/// 每台主机单独配对两台设备。两端的 SSHHost.id、网络地址可以不同，
/// 远端身份由 SSH 账号与已固定的服务器公钥集合共同确定。
struct ControlPair: Sendable {
    enum Failure: LocalizedError {
        case host, invitation, mismatch, sameDevice, storage, revoked, authentication

        var errorDescription: String? {
            switch self {
            case .host: return "请先连接该服务器并核对主机指纹，再进行配对。"
            case .invitation: return "配对码无效，请从另一台设备重新复制。"
            case .mismatch: return "SSH 账号或主机公钥不一致，请核对服务器身份。"
            case .sameDevice: return "这是本机的配对码，请输入另一台设备的配对码。"
            case .storage: return "无法读写配对密钥。请解锁设备，或解除配对后重新配对。"
            case .revoked: return "配对已失效，请重新打开接续面板。"
            case .authentication: return "接续消息身份校验失败，已拒绝处理。"
            }
        }
    }

    private struct Credentials: Codable, Sendable {
        let signing: Data
        let agreement: Data
        let peer: Data
        let binding: Data
    }

    private static let domain = "SSHFox/control/v1"
    private static let prefix = "sshfox-pair-1:"
    private static func digest(_ bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
    private static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    private static func hostIdentity(_ host: SSHHost) throws -> Data {
        let keys = Set(host.trustedPublicKeys).sorted()
        guard !host.isLocal, !keys.isEmpty, !keys.contains(""), !host.username.isEmpty else { throw Failure.host }
        return digest(try JSONEncoder().encode([domain, host.username] + keys))
    }

    private static func binding(_ host: SSHHost) throws -> Data {
        let parts = [host.id.uuidString, host.hostname, String(host.port), host.jumpHostID?.uuidString ?? "",
                     try hostIdentity(host).base64EncodedString()]
        return digest(try JSONEncoder().encode(parts))
    }

    /// 仅存在于当前配对页，离开后重新生成。二维码只有主机身份摘要和两把公钥。
    struct Invitation: Sendable {
        private let signing = Curve25519.Signing.PrivateKey()
        private let agreement = Curve25519.KeyAgreement.PrivateKey()
        private let identity: Data
        private let binding: Data

        init(host: SSHHost) throws {
            identity = try ControlPair.hostIdentity(host)
            binding = try ControlPair.binding(host)
        }

        var code: String {
            let data = identity + signing.publicKey.rawRepresentation + agreement.publicKey.rawRepresentation
            return ControlPair.prefix + data.base64EncodedString()
        }

        func match(_ input: String) throws -> ControlPair {
            let code = input.trimmingCharacters(in: .whitespacesAndNewlines)
            guard code.hasPrefix(ControlPair.prefix), code.utf8.count == ControlPair.prefix.utf8.count + 128,
                  let raw = Data(base64Encoded: String(code.dropFirst(ControlPair.prefix.count))),
                  raw.count == 96 else { throw Failure.invitation }
            guard raw.prefix(32) == identity else { throw Failure.mismatch }
            let credentials = Credentials(signing: signing.rawRepresentation, agreement: agreement.rawRepresentation,
                                          peer: Data(raw.dropFirst(32)), binding: binding)
            return try ControlPair(credentials: credentials, identity: identity)
        }
    }

    let localID: String
    let peerID: String
    let channel: String
    let verification: String
    private let credentials: Credentials
    private let key: SymmetricKey
    private let local: Curve25519.Signing.PrivateKey
    private let remote: Curve25519.Signing.PublicKey
    private let marker: String?

    private init(credentials: Credentials, identity: Data, marker: String? = nil) throws {
        self.credentials = credentials
        self.marker = marker
        let signing = try Curve25519.Signing.PrivateKey(rawRepresentation: credentials.signing)
        let agree = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: credentials.agreement)
        let own = signing.publicKey.rawRepresentation + agree.publicKey.rawRepresentation
        let other = credentials.peer
        guard other.count == 64 else { throw Failure.invitation }
        guard own.prefix(32) != other.prefix(32), own.suffix(32) != other.suffix(32) else { throw Failure.sameDevice }
        local = signing
        remote = try Curve25519.Signing.PublicKey(rawRepresentation: other.prefix(32))
        let remoteAgreement = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: other.suffix(32))
        let shared = try agree.sharedSecretFromKeyAgreement(with: remoteAgreement)
        guard shared.withUnsafeBytes({ bytes in bytes.contains { $0 != 0 } }) else { throw Failure.invitation }
        localID = Self.hex(Self.digest(own))
        peerID = Self.hex(Self.digest(other))
        let ordered = own.lexicographicallyPrecedes(other) ? own + other : other + own
        let salt = Self.digest(Data(Self.domain.utf8) + identity + ordered)
        channel = Self.hex(salt)
        key = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                             sharedInfo: Data("encryption".utf8), outputByteCount: 32)
        let check = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt,
                                                  sharedInfo: Data("verification".utf8), outputByteCount: 6)
        let bytes = check.withUnsafeBytes { Data($0) }
        verification = stride(from: 0, to: 6, by: 2).map {
            Self.hex(bytes.subdata(in: $0..<($0 + 2))).uppercased()
        }.joined(separator: " ")
    }

    /// 签名覆盖版本、配对、发送者、上下文与整个密文。消息 nonce、租约轮次和有效期
    /// 由上层协议校验，允许同一份合法的只读检查点被多次读取。
    private func associated(_ context: String, sender: String) throws -> Data {
        if let marker, UserDefaults.standard.string(forKey: marker) != channel { throw Failure.revoked }
        guard !context.isEmpty, sender == localID || sender == peerID else { throw Failure.authentication }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return Self.digest(try encoder.encode([Self.domain, channel, sender, context]))
    }

    func seal(_ data: Data, context: String) throws -> Data {
        let aad = try associated(context, sender: localID)
        let sealed = try ChaChaPoly.seal(data, using: key, authenticating: aad).combined
        return try local.signature(for: aad + sealed) + sealed
    }

    func open(_ data: Data, context: String, sender: String) throws -> Data {
        let aad = try associated(context, sender: sender)
        guard data.count >= 64 + 12 + 16 else { throw Failure.authentication }
        let signer = sender == localID ? local.publicKey : remote
        let sealed = Data(data.dropFirst(64))
        guard signer.isValidSignature(data.prefix(64), for: aad + sealed) else { throw Failure.authentication }
        return try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: sealed), using: key, authenticating: aad)
    }

    /// 本机只在偏好设置中记录非秘密的通道标记，凭据整体放入钥匙串。
    /// 标记存在而密钥不可读时必须报错，禁止退回未配对模式。
    private static func marker(hostID: UUID, keychain: KeychainStore) -> String {
        "\(keychain.service).control.v1.\(hostID.uuidString)"
    }

    @MainActor
    func save(host: SSHHost, keychain: KeychainStore) throws {
        let name = Self.marker(hostID: host.id, keychain: keychain)
        guard try credentials.binding == Self.binding(host) else { throw Failure.mismatch }
        guard UserDefaults.standard.object(forKey: name) == nil else { throw Failure.revoked }
        let encoded = try JSONEncoder().encode(credentials).base64EncodedString()
        guard keychain.save(key: name, value: encoded) else { throw Failure.storage }
        UserDefaults.standard.set(channel, forKey: name)
    }

    @MainActor
    static func load(host: SSHHost, keychain: KeychainStore) throws -> ControlPair? {
        let name = marker(hostID: host.id, keychain: keychain)
        guard UserDefaults.standard.object(forKey: name) != nil else { return nil }
        guard let raw = keychain.read(key: name), let data = Data(base64Encoded: raw),
              let stored = try? JSONDecoder().decode(Credentials.self, from: data) else { throw Failure.storage }
        guard try stored.binding == binding(host) else { throw Failure.mismatch }
        let pair = try ControlPair(credentials: stored, identity: hostIdentity(host), marker: name)
        guard pair.channel == UserDefaults.standard.string(forKey: name) else { throw Failure.storage }
        return pair
    }

    @MainActor
    static func revoke(hostID: UUID, keychain: KeychainStore) {
        let name = marker(hostID: hostID, keychain: keychain)
        UserDefaults.standard.removeObject(forKey: name)
        keychain.delete(key: name)
    }
}
