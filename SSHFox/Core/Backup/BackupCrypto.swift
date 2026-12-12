import Foundation
import CryptoKit
import CommonCrypto

/// 备份文件的加解密。纯函数,不碰数据库与 Keychain,便于单测。
///
/// ## 格式
///
/// 外层是一个明文 JSON 信封,只放解密所需的参数(KDF、迭代次数、盐);
/// 主机、凭据、模型 Key 全在 `sealed` 里,用 AES-256-GCM 加密。
///
/// ## 为什么是 PBKDF2 而不是 Argon2
///
/// CryptoKit 与 CommonCrypto 都没有 Argon2/scrypt,为它引第三方 C 库不划算。
/// PBKDF2-HMAC-SHA256 取 OWASP 当前建议的 60 万次迭代,iPhone 上约半秒。
/// 迭代次数写进信封,将来调高不影响老文件解密。
///
/// ⚠️ 备份文件可能被转发、存进网盘、落到别人手里,它的安全**完全**取决于口令强度——
/// 离线暴力破解没有任何速率限制。所以界面上对口令有最低长度要求,文案也要把这一点说清楚。
enum BackupCrypto {
    static let formatName = "sshfox-backup"
    static let currentVersion = 1
    static let defaultIterations = 600_000
    /// 解密时接受的迭代次数范围。下限防止被改成弱参数的文件被当成正常文件;
    /// 上限防止构造出一个让 App 卡死几分钟的文件。
    static let acceptedIterations = 100_000...10_000_000
    static let minimumPasswordLength = 8
    /// 备份文件体积上限。正常备份只有几十 KB,超过这个数一定不是我们导出的。
    static let maxFileBytes = 20 * 1024 * 1024

    /// GCM 的附加认证数据:把格式与版本绑进密文,换了信封头就解不开。
    private static var associatedData: Data { Data("\(formatName)/v\(currentVersion)".utf8) }

    struct Envelope: Codable, Equatable {
        var format: String
        var version: Int
        var kdf: String
        var iterations: Int
        var salt: Data
        var cipher: String
        /// nonce ‖ 密文 ‖ tag(CryptoKit 的 combined 表示)。
        var sealed: Data
    }

    enum Failure: LocalizedError, Equatable {
        case passwordTooShort
        case notABackup
        case unsupportedVersion(Int)
        case unsupportedParameters
        case wrongPasswordOrDamaged
        case keyDerivationFailed
        case fileTooLarge

        var errorDescription: String? {
            switch self {
            case .passwordTooShort:
                return "备份口令至少 \(BackupCrypto.minimumPasswordLength) 位。"
            case .notABackup:
                return "这不是 SSHFox 的备份文件。"
            case .unsupportedVersion(let v):
                return "备份文件版本(\(v))比当前 App 新,请先升级 SSHFox。"
            case .unsupportedParameters:
                return "备份文件的加密参数无法识别,文件可能被改动过。"
            case .wrongPasswordOrDamaged:
                return "口令不对,或者备份文件已损坏。"
            case .keyDerivationFailed:
                return "生成密钥失败,请重试。"
            case .fileTooLarge:
                return "文件过大,不是 SSHFox 的备份文件。"
            }
        }
    }

    // MARK: - 加密

    static func encrypt(
        _ plaintext: Data, password: String, iterations: Int = defaultIterations
    ) throws -> Data {
        guard password.count >= minimumPasswordLength else { throw Failure.passwordTooShort }
        var salt = Data(count: 16)
        let status = salt.withUnsafeMutableBytes {
            SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!)
        }
        guard status == errSecSuccess else { throw Failure.keyDerivationFailed }

        let key = try deriveKey(password: password, salt: salt, iterations: iterations)
        let box = try AES.GCM.seal(plaintext, using: key, authenticating: associatedData)
        guard let combined = box.combined else { throw Failure.keyDerivationFailed }

        let envelope = Envelope(
            format: formatName,
            version: currentVersion,
            kdf: "pbkdf2-sha256",
            iterations: iterations,
            salt: salt,
            cipher: "aes-256-gcm",
            sealed: combined
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(envelope)
    }

    // MARK: - 解密

    /// 只解析信封、不解密。导入页用它先判断「这是不是备份文件」,再让用户输口令。
    static func envelope(of data: Data) throws -> Envelope {
        guard data.count <= maxFileBytes else { throw Failure.fileTooLarge }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.format == formatName
        else { throw Failure.notABackup }
        guard envelope.version <= currentVersion else {
            throw Failure.unsupportedVersion(envelope.version)
        }
        guard envelope.kdf == "pbkdf2-sha256",
              envelope.cipher == "aes-256-gcm",
              acceptedIterations.contains(envelope.iterations),
              envelope.salt.count >= 16
        else { throw Failure.unsupportedParameters }
        return envelope
    }

    static func decrypt(_ data: Data, password: String) throws -> Data {
        let envelope = try envelope(of: data)
        let key = try deriveKey(password: password, salt: envelope.salt, iterations: envelope.iterations)
        do {
            let box = try AES.GCM.SealedBox(combined: envelope.sealed)
            return try AES.GCM.open(box, using: key, authenticating: associatedData)
        } catch {
            // GCM 认证失败分不清是口令错还是文件被改——两者对用户的指引一样:换口令或换文件。
            throw Failure.wrongPasswordOrDamaged
        }
    }

    // MARK: - KDF

    static func deriveKey(password: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        let passwordData = Data(password.utf8)
        var derived = Data(count: 32)
        let status = derived.withUnsafeMutableBytes { derivedBytes in
            salt.withUnsafeBytes { saltBytes in
                passwordData.withUnsafeBytes { passwordBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBytes.baseAddress?.assumingMemoryBound(to: Int8.self),
                        passwordData.count,
                        saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        derivedBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else { throw Failure.keyDerivationFailed }
        return SymmetricKey(data: derived)
    }
}
