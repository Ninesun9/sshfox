import Foundation
import Crypto

/// 解析 OpenSSH 公钥行并计算 SHA256 指纹(与 `ssh-keygen -lf` 格式一致)。
enum HostKeyUtil {
    struct ParsedKey: Sendable, Hashable {
        let keyType: String          // 例如 ssh-ed25519
        let normalizedLine: String   // "类型 base64",去掉注释
        let fingerprint: String      // "SHA256:xxxx"
    }

    static func parse(publicKeyLine: String) -> ParsedKey? {
        let parts = publicKeyLine
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ")
        guard parts.count >= 2,
              let blob = Data(base64Encoded: String(parts[1])),
              !blob.isEmpty
        else { return nil }
        let digest = SHA256.hash(data: blob)
        let b64 = Data(digest).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return ParsedKey(
            keyType: String(parts[0]),
            normalizedLine: "\(parts[0]) \(parts[1])",
            fingerprint: "SHA256:\(b64)"
        )
    }

    /// 解析多行输出(例如 `cat /etc/ssh/ssh_host_*.pub` 的结果),忽略无法解析的行并去重。
    static func parseAll(_ text: String) -> [ParsedKey] {
        var seen = Set<String>()
        var keys: [ParsedKey] = []
        for line in text.split(separator: "\n") {
            guard let key = parse(publicKeyLine: String(line)) else { continue }
            guard seen.insert(key.normalizedLine).inserted else { continue }
            keys.append(key)
        }
        return keys
    }
}
