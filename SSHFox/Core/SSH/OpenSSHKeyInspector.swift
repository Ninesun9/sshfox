import Foundation

/// 私钥文本的识别与拆解。**纯 Foundation,不 import Citadel/NIOSSH**,所以可以直接单测。
///
/// 存在的理由有两个,缺一不可:
///
/// 1. **报错要说人话。** 用户 `~/.ssh` 里躺着的多半是 `id_rsa`,粘进来如果只回一句
///    "私钥无法解析",没人猜得到是密钥类型不对。这里先认出类型,再由调用方给出
///    "这是 RSA 私钥/这是 ECDSA 私钥"级别的提示。
/// 2. **RSA 得自己签。** Citadel 自带的 RSA 实现签的是 `ssh-rsa`(SHA-1),而现代
///    OpenSSH 默认把 `ssh-rsa` 从 `server-sig-algs` 里摘掉了,只收 `rsa-sha2-256/512`。
///    所以 RSA 的大数参数要在这里取出来,交给 `RSAAuthKey` 用 SHA-2 重新签。
///    详见 `RSAAuthKey` 顶部注释。
enum OpenSSHKeyInspector {

    // MARK: - 结果类型

    /// 私钥文本的形态。`openSSH` 指 `-----BEGIN OPENSSH PRIVATE KEY-----` 容器,
    /// `pkcs1RSA` / `pkcs8` 是老式 PEM(`ssh-keygen` 加 `-m PEM` 会生成)。
    enum Format: Equatable, Sendable {
        case openSSH(KeyType)
        /// `-----BEGIN RSA PRIVATE KEY-----`,PKCS#1。
        case pkcs1RSA
        /// `-----BEGIN PRIVATE KEY-----`,PKCS#8。里面装什么算法要解 ASN.1 才知道,
        /// 这里不解,交给下游的 RSA 构造器去试。
        case pkcs8
    }

    enum KeyType: Equatable, Sendable {
        case ed25519
        case rsa
        case ecdsa(ECDSAParameters.Curve)
        /// 容器解析成功,但里面是本版本不认识的算法(比如 FIDO 的 sk-* 系列)。
        case other(name: String)

        /// 给用户看的名字,用在报错文案里。
        var displayName: String {
            switch self {
            case .ed25519: return "Ed25519"
            case .rsa: return "RSA"
            case .ecdsa(let curve): return "ECDSA \(curve.displayName)"
            case .other(let name): return name
            }
        }
    }

    /// RSA 私钥的大数参数,均为**无符号大端**字节(已剥掉 mpint 的符号位前导零)。
    ///
    /// OpenSSH 私钥里还有一个 `iqmp`,以及 CRT 需要的 `dp`/`dq`。这里不带:
    /// swift-crypto 的 `_RSA.Signing.PrivateKey(n:e:d:p:q:)` 会自己算 CRT 参数。
    struct RSAParameters: Equatable, Sendable {
        let modulus: Data          // n
        let publicExponent: Data   // e
        let privateExponent: Data  // d
        let prime1: Data           // p
        let prime2: Data           // q
    }

    /// ECDSA 私钥。`scalar` 是私钥标量 d,**已按曲线长度左补零到固定宽度**。
    ///
    /// 补零这步不能省:CryptoKit 的 `P256/384/521.Signing.PrivateKey(rawRepresentation:)`
    /// 要求恰好 32/48/66 字节,而 mpint 是变长的——d 的高位字节碰巧为 0 时会短一截,
    /// 直接传进去会报 `incorrectParameterSize`。这种情况大约 1/256 的密钥会遇到一次,
    /// 不补零的话就是一个"大部分密钥能用、偶尔有一把死活连不上"的诡异 bug。
    struct ECDSAParameters: Equatable, Sendable {
        let curve: Curve
        let scalar: Data

        enum Curve: String, Equatable, Sendable {
            case nistp256, nistp384, nistp521

            /// 私钥标量的固定字节宽度。P-521 是 521 bit,向上取整到 66 字节。
            var scalarWidth: Int {
                switch self {
                case .nistp256: return 32
                case .nistp384: return 48
                case .nistp521: return 66
                }
            }

            var displayName: String {
                switch self {
                case .nistp256: return "P-256"
                case .nistp384: return "P-384"
                case .nistp521: return "P-521"
                }
            }
        }
    }

    // MARK: - 错误

    enum InspectError: LocalizedError, Equatable {
        /// 根本不是私钥(可能粘成了公钥,或者粘了别的东西)。
        case notAPrivateKey
        /// 粘的是公钥。这个单独拎出来,因为它是最常见的手滑。
        case looksLikePublicKey
        /// 私钥带 passphrase。当前版本不支持,需要用户先解密。
        case passphraseProtected
        /// 容器结构坏了。
        case malformed(String)

        var errorDescription: String? {
            switch self {
            case .notAPrivateKey:
                return "这段文本不是 SSH 私钥。私钥应该以 -----BEGIN ... PRIVATE KEY----- 开头。"
            case .looksLikePublicKey:
                return "这是**公钥**(.pub 文件),不是私钥。请粘贴不带 .pub 后缀的那个文件的内容。"
            case .passphraseProtected:
                return "这把私钥带 passphrase,当前版本还不支持。"
                    + "可以先用 `ssh-keygen -p -f <私钥路径>` 去掉 passphrase 后再粘贴。"
            case .malformed(let detail):
                return "私钥格式有问题:\(detail)"
            }
        }
    }

    // MARK: - 对外入口

    /// 认出私钥的形态。不做完整解析,失败时给出能指导用户下一步的错误。
    static func format(of text: String) throws -> Format {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // 先挡最常见的手滑:粘了 .pub。
        if trimmed.hasPrefix("ssh-") || trimmed.hasPrefix("ecdsa-sha2-") {
            throw InspectError.looksLikePublicKey
        }

        if trimmed.hasPrefix(Boundary.openSSHBegin) {
            return .openSSH(try openSSHKeyType(of: trimmed))
        }
        if trimmed.hasPrefix(Boundary.pkcs1RSABegin) {
            return .pkcs1RSA
        }
        if trimmed.hasPrefix(Boundary.pkcs8Begin) {
            return .pkcs8
        }
        throw InspectError.notAPrivateKey
    }

    /// 从 OpenSSH 容器里取出 RSA 的大数参数。
    ///
    /// 调用前应当先用 `format(of:)` 确认是 `.openSSH(.rsa)`;传进来别的类型会抛 `.malformed`。
    static func rsaParameters(fromOpenSSH text: String) throws -> RSAParameters {
        var reader = try privateSection(of: text)

        // 私钥段开头是两个 checkint。解密正确时两者相等;明文密钥必然相等。
        let check1 = try reader.readUInt32()
        let check2 = try reader.readUInt32()
        guard check1 == check2 else {
            throw InspectError.malformed("私钥校验位不匹配(checkint)。")
        }

        let keyType = try reader.readString()
        guard keyType == "ssh-rsa" else {
            throw InspectError.malformed("期望 ssh-rsa,实际是 \(keyType)。")
        }

        // OpenSSH 对 RSA 的字段顺序(见 sshkey_private_serialize):n, e, d, iqmp, p, q。
        // 注意 d 在 e 之后、iqmp 在 p/q 之前,顺序错了会拿到一把能构造但签不对的密钥。
        let n = try reader.readMPInt()
        let e = try reader.readMPInt()
        let d = try reader.readMPInt()
        _ = try reader.readMPInt()   // iqmp,swift-crypto 会自己重算,丢掉
        let p = try reader.readMPInt()
        let q = try reader.readMPInt()

        return RSAParameters(
            modulus: n, publicExponent: e, privateExponent: d, prime1: p, prime2: q
        )
    }

    /// 从 OpenSSH 容器里取出 ECDSA 的曲线与私钥标量。
    ///
    /// 调用前应当先用 `format(of:)` 确认是 `.openSSH(.ecdsa)`。
    static func ecdsaParameters(fromOpenSSH text: String) throws -> ECDSAParameters {
        var reader = try privateSection(of: text)

        let check1 = try reader.readUInt32()
        let check2 = try reader.readUInt32()
        guard check1 == check2 else {
            throw InspectError.malformed("私钥校验位不匹配(checkint)。")
        }

        let keyType = try reader.readString()
        guard keyType.hasPrefix("ecdsa-sha2-") else {
            throw InspectError.malformed("期望 ecdsa-sha2-*,实际是 \(keyType)。")
        }

        // ECDSA 的字段顺序(见 sshkey_private_serialize):curve name, Q(公钥点), d(私钥标量)。
        let curveName = try reader.readString()
        guard let curve = ECDSAParameters.Curve(rawValue: curveName) else {
            throw InspectError.malformed("不支持的曲线:\(curveName)。")
        }
        // keytype 里的曲线名和这个字段必须一致,不一致说明密钥被改过。
        guard keyType == "ecdsa-sha2-\(curveName)" else {
            throw InspectError.malformed("密钥类型 \(keyType) 与曲线 \(curveName) 不匹配。")
        }

        _ = try reader.readBytes()           // Q,公钥点,可以由 d 推出来,不需要
        let scalar = try reader.readMPInt()

        guard scalar.count <= curve.scalarWidth else {
            throw InspectError.malformed(
                "\(curve.displayName) 的私钥标量有 \(scalar.count) 字节,超出了 \(curve.scalarWidth)。"
            )
        }
        // 左补零到曲线的固定宽度,理由见 `ECDSAParameters` 的注释。
        let padded = Data(repeating: 0, count: curve.scalarWidth - scalar.count) + scalar
        return ECDSAParameters(curve: curve, scalar: padded)
    }

    /// 从 OpenSSH 容器里取出 Ed25519 的 32 字节私钥种子。
    ///
    /// OpenSSH 把 ed25519 私钥存成 64 字节的 `seed || publicKey`,而 CryptoKit 的
    /// `Curve25519.Signing.PrivateKey(rawRepresentation:)` 只要前 32 字节的种子。
    static func ed25519Seed(fromOpenSSH text: String) throws -> Data {
        var reader = try privateSection(of: text)

        let check1 = try reader.readUInt32()
        let check2 = try reader.readUInt32()
        guard check1 == check2 else {
            throw InspectError.malformed("私钥校验位不匹配(checkint)。")
        }

        let keyType = try reader.readString()
        guard keyType == "ssh-ed25519" else {
            throw InspectError.malformed("期望 ssh-ed25519,实际是 \(keyType)。")
        }

        _ = try reader.readBytes()           // 公钥,32 字节
        let secret = try reader.readBytes()  // seed || publicKey,64 字节
        guard secret.count == 64 else {
            throw InspectError.malformed("Ed25519 私钥应为 64 字节,实际 \(secret.count)。")
        }
        return Data(secret.prefix(32))
    }

    // MARK: - OpenSSH 容器解析

    private enum Boundary {
        static let openSSHBegin = "-----BEGIN OPENSSH PRIVATE KEY-----"
        static let openSSHEnd = "-----END OPENSSH PRIVATE KEY-----"
        static let pkcs1RSABegin = "-----BEGIN RSA PRIVATE KEY-----"
        static let pkcs8Begin = "-----BEGIN PRIVATE KEY-----"
    }

    private static let magic = Array("openssh-key-v1\0".utf8)

    /// 解出容器,定位到"公钥 blob 之后"的位置,并顺手读出密钥类型。
    private static func openSSHKeyType(of text: String) throws -> KeyType {
        var reader = try containerReader(of: text)
        _ = try reader.readString()          // ciphername,已在 containerReader 里校验过
        _ = try reader.readString()          // kdfname
        _ = try reader.readBytes()           // kdfoptions
        let numberOfKeys = try reader.readUInt32()
        guard numberOfKeys == 1 else {
            throw InspectError.malformed("容器里有 \(numberOfKeys) 把密钥,只支持 1 把。")
        }

        // 公钥 blob:自身是一个 string,内部第一个字段就是算法名。
        var publicBlob = ByteReader(try reader.readBytes())
        return mapKeyType(try publicBlob.readString())
    }

    /// 解出容器并返回**已定位到私钥段内部**的 reader。
    private static func privateSection(of text: String) throws -> ByteReader {
        var reader = try containerReader(of: text)
        _ = try reader.readString()          // ciphername
        _ = try reader.readString()          // kdfname
        _ = try reader.readBytes()           // kdfoptions
        let numberOfKeys = try reader.readUInt32()
        guard numberOfKeys == 1 else {
            throw InspectError.malformed("容器里有 \(numberOfKeys) 把密钥,只支持 1 把。")
        }
        _ = try reader.readBytes()           // 公钥 blob,这里不需要
        return ByteReader(try reader.readBytes())   // 私钥段
    }

    /// base64 解码 + 校验 magic + 校验未加密。返回定位在 magic 之后的 reader。
    private static func containerReader(of text: String) throws -> ByteReader {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(Boundary.openSSHBegin), trimmed.hasSuffix(Boundary.openSSHEnd) else {
            throw InspectError.malformed("OpenSSH 私钥的首尾标记不完整。")
        }

        let body = trimmed
            .dropFirst(Boundary.openSSHBegin.count)
            .dropLast(Boundary.openSSHEnd.count)
        // base64 正文里会有换行/空格,`ignoreUnknownCharacters` 不够可靠(它也会吞掉真正的
        // 非法字符),所以先手工剔除空白再解码。
        let base64 = body.filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: String(base64)) else {
            throw InspectError.malformed("base64 正文解码失败。")
        }

        var reader = ByteReader(data)
        guard try reader.readRaw(count: magic.count).elementsEqual(magic) else {
            throw InspectError.malformed("缺少 openssh-key-v1 魔数。")
        }

        // 加密的私钥这里就挡掉。继续往下读只会读到密文,报出来的错会更难懂。
        var probe = reader
        let cipher = try probe.readString()
        guard cipher == "none" else {
            throw InspectError.passphraseProtected
        }
        return reader
    }

    private static func mapKeyType(_ raw: String) -> KeyType {
        switch raw {
        case "ssh-ed25519": return .ed25519
        case "ssh-rsa", "rsa-sha2-256", "rsa-sha2-512": return .rsa
        case "ecdsa-sha2-nistp256": return .ecdsa(.nistp256)
        case "ecdsa-sha2-nistp384": return .ecdsa(.nistp384)
        case "ecdsa-sha2-nistp521": return .ecdsa(.nistp521)
        default: return .other(name: raw)
        }
    }

    // MARK: - 字节读取

    /// SSH wire format 的顺序读取器。所有长度都是大端 uint32。
    private struct ByteReader {
        private let data: Data
        private var offset: Int

        init(_ data: Data) {
            self.data = data
            self.offset = data.startIndex
        }

        mutating func readRaw(count: Int) throws -> Data {
            guard count >= 0, offset + count <= data.endIndex else {
                throw InspectError.malformed("数据提前结束。")
            }
            defer { offset += count }
            return data[offset..<(offset + count)]
        }

        mutating func readUInt32() throws -> UInt32 {
            let bytes = try readRaw(count: 4)
            return bytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        }

        mutating func readBytes() throws -> Data {
            let length = try readUInt32()
            // 单个字段不可能有几十 MB,这里挡一道,避免坏数据让我们去申请一块巨大的缓冲。
            guard length <= 1_000_000 else {
                throw InspectError.malformed("字段长度异常(\(length) 字节)。")
            }
            return try readRaw(count: Int(length))
        }

        mutating func readString() throws -> String {
            let bytes = try readBytes()
            guard let string = String(data: bytes, encoding: .utf8) else {
                throw InspectError.malformed("字段不是合法 UTF-8。")
            }
            return string
        }

        /// 读一个 mpint,并剥掉符号位带来的前导 0x00。
        ///
        /// OpenSSH 的 mpint 是**有符号**大端,正数最高位为 1 时会补一个 0x00。
        /// 下游的 BoringSSL 按无符号解读,补的那个零不影响数值,但剥掉更干净,
        /// 也便于单测里直接比对期望值。
        mutating func readMPInt() throws -> Data {
            var bytes = try readBytes()
            while bytes.first == 0x00, bytes.count > 1 {
                bytes = bytes.dropFirst()
            }
            return Data(bytes)
        }
    }
}
