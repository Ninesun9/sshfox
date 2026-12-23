import Foundation
import Citadel
import Crypto
import NIOCore
import NIOSSH
import _CryptoExtras

/// 把用户粘进来的私钥文本变成 Citadel 的 `SSHAuthenticationMethod`。
///
/// ⚠️ 这是全工程**第二个**允许 import Citadel/NIOSSH 的文件(另一个是 `CitadelSSHService`),
/// 见 AGENTS.md 硬约束 1。拆出来是因为 RSA 那条路要实现 NIOSSH 的三个协议,
/// 塞进 `CitadelSSHService` 会让那个本来就长的文件再长一倍。
///
/// ## 支持的类型
///
/// | 密钥 | 走谁 | 签名算法 |
/// |---|---|---|
/// | Ed25519 | Citadel `.ed25519` | `ssh-ed25519` |
/// | ECDSA P-256/384/521 | Citadel `.p256/.p384/.p521` | `ecdsa-sha2-nistp*` |
/// | RSA | 本文件的 `RSASHA2PrivateKey` | `rsa-sha2-256` |
///
/// ## 为什么 RSA 要自己实现
///
/// Citadel 自带的 `Insecure.RSA` 签的是 `ssh-rsa`,也就是 SHA-1(见其 `RSA.swift` 里的
/// `signaturePrefix = "ssh-rsa"` 与 `Insecure.SHA1.hash`)。而 OpenSSH 8.8 起默认不再接受
/// `ssh-rsa`——服务器的 `server-sig-algs` 里只剩 `rsa-sha2-256` / `rsa-sha2-512`。
/// 直接用 Citadel 的 RSA 去连现代服务器,握手阶段就会被拒,报错还只是一句含糊的认证失败。
///
/// 所以这里用 swift-crypto 的 `_RSA.Signing` 重新实现一遍:同一把密钥,改用
/// PKCS#1 v1.5 + SHA-256 签名,算法名报 `rsa-sha2-256`。
enum PrivateKeyAuthentication {
    static func ed25519Key(fromOpenSSH text: String) throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(sshEd25519: Data(text.utf8))
    }

    /// 私钥文本 → 认证方式。失败时抛 `SSHServiceError.invalidPrivateKey`,
    /// 文案要能直接展示给用户,告诉他下一步该干什么。
    static func method(username: String, privateKeyText: String) throws -> SSHAuthenticationMethod {
        let format: OpenSSHKeyInspector.Format
        do {
            format = try OpenSSHKeyInspector.format(of: privateKeyText)
        } catch let error as OpenSSHKeyInspector.InspectError {
            throw SSHServiceError.invalidPrivateKey(error.localizedDescription)
        }

        do {
            switch format {
            case .openSSH(.ed25519):
                // Ed25519 继续走 Citadel:它已经在用了、是被测过的路径,
                // 而且它的 `sshEd25519` 入口带 `decryptionKey:`,将来支持 passphrase 时能直接用上。
                let key = try ed25519Key(fromOpenSSH: privateKeyText)
                return .ed25519(username: username, privateKey: key)

            case .openSSH(.rsa):
                let params = try OpenSSHKeyInspector.rsaParameters(fromOpenSSH: privateKeyText)
                let key = try _RSA.Signing.PrivateKey(
                    n: params.modulus,
                    e: params.publicExponent,
                    d: params.privateExponent,
                    p: params.prime1,
                    q: params.prime2
                )
                return try rsaMethod(username: username, key: key)

            case .openSSH(.ecdsa(let curve)):
                let params = try OpenSSHKeyInspector.ecdsaParameters(fromOpenSSH: privateKeyText)
                switch curve {
                case .nistp256:
                    return .p256(
                        username: username,
                        privateKey: try P256.Signing.PrivateKey(rawRepresentation: params.scalar)
                    )
                case .nistp384:
                    return .p384(
                        username: username,
                        privateKey: try P384.Signing.PrivateKey(rawRepresentation: params.scalar)
                    )
                case .nistp521:
                    return .p521(
                        username: username,
                        privateKey: try P521.Signing.PrivateKey(rawRepresentation: params.scalar)
                    )
                }

            case .openSSH(.other(let name)):
                throw SSHServiceError.invalidPrivateKey(
                    "暂不支持 \(name) 类型的密钥。"
                    + "目前支持 Ed25519、RSA、ECDSA(P-256/384/521)。"
                )

            case .pkcs1RSA, .pkcs8:
                // 老式 PEM:`ssh-keygen -m PEM` 生成的,或者从别的工具(PuTTY、云厂商控制台)导出来的。
                // 这条路只认 RSA——PEM/PKCS#8 里装的如果是 EC 或别的算法,构造会失败。
                // CryptoKit 抛出来的是 `incorrectParameterSize` 之类的裸错误,对用户毫无意义,
                // 所以这里换成一句能照做的话。
                do {
                    let key = try _RSA.Signing.PrivateKey(pemRepresentation: privateKeyText)
                    return try rsaMethod(username: username, key: key)
                } catch {
                    throw SSHServiceError.invalidPrivateKey(
                        "这是 PEM 格式的私钥,但不是可用的 RSA 密钥"
                        + "(可能装的是别的算法,或者位数低于 2048)。"
                        + "可以用 `ssh-keygen -p -m RFC4716 -f <私钥路径>` 转成 OpenSSH 格式后再试。"
                    )
                }
            }
        } catch let error as SSHServiceError {
            throw error
        } catch let error as OpenSSHKeyInspector.InspectError {
            throw SSHServiceError.invalidPrivateKey(error.localizedDescription)
        } catch {
            throw SSHServiceError.invalidPrivateKey(String(describing: error))
        }
    }

    private static func rsaMethod(
        username: String, key: _RSA.Signing.PrivateKey
    ) throws -> SSHAuthenticationMethod {
        let authKey = try RSASHA2PrivateKey(key)
        // Citadel 的 `.rsa(username:privateKey:)` 只收它自己的 `Insecure.RSA.PrivateKey`,
        // 塞不进我们的类型,所以走 `.custom` 这条公开口子自己实现 delegate。
        return .custom(SingleOfferAuthDelegate(username: username, privateKey: .init(custom: authKey)))
    }
}

// MARK: - 只发一次的认证 delegate

/// 拿着一把密钥只报一次价:服务器不收就直接失败。
///
/// `offered` 这个标记是兜底,不是主路径——实测 Citadel 自己会先耗尽它的
/// `implementations` 列表并抛 `allAuthenticationOptionsFailed`,轮不到这里。
/// 留着是因为一旦哪天 Citadel 改了那套计数,没有这个标记就会变成
/// 客户端和服务器无限来回踢皮球,用户看到的是"卡住"而不是"认证失败"。
/// 这个兜底的成本是一个 Bool,值。
private final class SingleOfferAuthDelegate: NIOSSHClientUserAuthenticationDelegate {
    private let username: String
    private let privateKey: NIOSSHPrivateKey
    private var offered = false

    init(username: String, privateKey: NIOSSHPrivateKey) {
        self.username = username
        self.privateKey = privateKey
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard !offered else {
            nextChallengePromise.fail(SSHServiceError.authenticationFailed(
                "服务器拒绝了这把私钥。确认公钥已经加到远端的 ~/.ssh/authorized_keys 里,"
                + "并且用户名(当前是 \(username))对得上。"
            ))
            return
        }
        guard availableMethods.contains(.publicKey) else {
            nextChallengePromise.fail(SSHServiceError.authenticationFailed(
                "服务器不接受公钥认证。"
            ))
            return
        }
        offered = true
        nextChallengePromise.succeed(
            NIOSSHUserAuthenticationOffer(
                username: username,
                serviceName: "",
                offer: .privateKey(.init(privateKey: privateKey))
            )
        )
    }
}

// MARK: - rsa-sha2-256

/// `rsa-sha2-256` 签名。线上格式就是裸的签名字节包一层 SSH string。
///
/// 算法名由 NIOSSH 在外面写(见 `ByteBuffer.writeSSHSignature`),所以 `write(to:)`
/// 里**不要**再写一遍前缀,写了会多出一层,服务器解不开。
struct RSASHA2Signature: NIOSSHSignatureProtocol {
    static let signaturePrefix = "rsa-sha2-256"

    let rawRepresentation: Data

    func write(to buffer: inout ByteBuffer) -> Int {
        buffer.writeSSHFoxString(rawRepresentation)
    }

    static func read(from buffer: inout ByteBuffer) throws -> RSASHA2Signature {
        guard let bytes = buffer.readSSHFoxString() else {
            throw SSHServiceError.invalidPrivateKey("rsa-sha2-256 签名格式不正确。")
        }
        return RSASHA2Signature(rawRepresentation: bytes)
    }
}

/// `rsa-sha2-256` 公钥。
///
/// ⚠️ RFC 8332 的一个坑:按规范,认证请求里的**算法名**该是 `rsa-sha2-256`,
/// 而公钥 blob 内部嵌的类型字符串仍是 `ssh-rsa`。但 NIOSSH 的自定义密钥这条路
/// 把两处都绑在 `publicKeyPrefix` 上(见 `SSHMessages.swift` 写 `key.keyPrefix`
/// 和 `ByteBuffer.writeSSHHostKey` 写 `key.publicKeyPrefix`),外部改不了。
///
/// 实测 OpenSSH 接受这种写法:sshd 用 `sshkey_type_from_name()` 解析 blob 里的类型名,
/// 而 `rsa-sha2-256` 在它的 keytypes 表里映射到 `KEY_RSA`,与算法名一致,校验通过。
/// 如果哪天遇到严格按 RFC 校验的服务端,这里是第一个要看的地方。
struct RSASHA2PublicKey: NIOSSHPublicKeyProtocol {
    static let publicKeyPrefix = "rsa-sha2-256"

    let modulus: Data
    let publicExponent: Data
    private let backing: _RSA.Signing.PublicKey

    init(_ key: _RSA.Signing.PublicKey) throws {
        let primitives = try key.getKeyPrimitives()
        self.modulus = primitives.modulus
        self.publicExponent = primitives.publicExponent
        self.backing = key
    }

    /// blob 里算法名之后的部分:`mpint e`,然后 `mpint n`。顺序是 RFC 4253 定的,别调换。
    var rawRepresentation: Data {
        var buffer = ByteBuffer()
        buffer.writeSSHFoxMPInt(publicExponent)
        buffer.writeSSHFoxMPInt(modulus)
        return Data(buffer.readableBytesView)
    }

    func isValidSignature<D: DataProtocol>(_ signature: NIOSSHSignatureProtocol, for data: D) -> Bool {
        guard let signature = signature as? RSASHA2Signature else { return false }
        let wrapped = _RSA.Signing.RSASignature(rawRepresentation: signature.rawRepresentation)
        return backing.isValidSignature(
            wrapped, for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5
        )
    }

    func write(to buffer: inout ByteBuffer) -> Int {
        // 算法名由调用方写,这里只写载荷。
        var written = buffer.writeSSHFoxMPInt(publicExponent)
        written += buffer.writeSSHFoxMPInt(modulus)
        return written
    }

    static func read(from buffer: inout ByteBuffer) throws -> RSASHA2PublicKey {
        guard
            let e = buffer.readSSHFoxString(),
            let n = buffer.readSSHFoxString()
        else {
            throw SSHServiceError.invalidPrivateKey("RSA 公钥 blob 格式不正确。")
        }
        return try RSASHA2PublicKey(_RSA.Signing.PublicKey(n: n.sshFoxUnsigned, e: e.sshFoxUnsigned))
    }
}

/// `rsa-sha2-256` 私钥。签名用 PKCS#1 v1.5 + SHA-256。
struct RSASHA2PrivateKey: NIOSSHPrivateKeyProtocol {
    static let keyPrefix = "rsa-sha2-256"

    private let backing: _RSA.Signing.PrivateKey
    private let _publicKey: RSASHA2PublicKey

    var publicKey: NIOSSHPublicKeyProtocol { _publicKey }

    init(_ key: _RSA.Signing.PrivateKey) throws {
        self.backing = key
        self._publicKey = try RSASHA2PublicKey(key.publicKey)
    }

    func signature<D: DataProtocol>(for data: D) throws -> NIOSSHSignatureProtocol {
        let signature = try backing.signature(
            for: SHA256.hash(data: data), padding: .insecurePKCS1v1_5
        )
        return RSASHA2Signature(rawRepresentation: signature.rawRepresentation)
    }
}

// MARK: - 字节工具

/// NIOSSH 和 Citadel 各自都有一套 `writeSSHString`,但都是 internal,外部用不了。
/// 这里自备一份,名字加前缀避免哪天它们公开后撞上。
private extension ByteBuffer {
    @discardableResult
    mutating func writeSSHFoxString(_ bytes: Data) -> Int {
        let lengthBytes = writeInteger(UInt32(bytes.count))
        return lengthBytes + writeBytes(bytes)
    }

    /// 写一个 SSH mpint:去掉前导零,最高位为 1 时补一个 0x00 表示正数。
    ///
    /// 少补那个零是个隐蔽的 bug——2048 位 RSA 的 modulus 最高位几乎总是 1,
    /// 不补的话服务器会把它读成负数,公钥对不上,认证直接失败。
    @discardableResult
    mutating func writeSSHFoxMPInt(_ bytes: Data) -> Int {
        let value = bytes.sshFoxUnsigned
        guard let first = value.first else {
            return writeInteger(UInt32(0))   // 零值 mpint:长度 0,没有内容
        }
        if first & 0x80 != 0 {
            let lengthBytes = writeInteger(UInt32(value.count + 1))
            return lengthBytes + writeInteger(UInt8(0)) + writeBytes(value)
        }
        return writeSSHFoxString(value)
    }

    mutating func readSSHFoxString() -> Data? {
        guard
            let length: UInt32 = readInteger(),
            length <= 1_000_000,
            let bytes = readBytes(length: Int(length))
        else { return nil }
        return Data(bytes)
    }
}

private extension Data {
    /// 剥掉前导零,得到无符号大端表示。全零时保留一个字节。
    var sshFoxUnsigned: Data {
        var bytes = self
        while bytes.first == 0x00, bytes.count > 1 {
            bytes = bytes.dropFirst()
        }
        return Data(bytes)
    }
}
