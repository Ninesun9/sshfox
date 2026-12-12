import Foundation

/// `~/.ssh/config` 里一个可导入的主机。
struct SSHConfigEntry: Equatable, Identifiable {
    /// `Host` 行里写的别名。
    var alias: String
    var hostname: String
    var user: String
    var port: Int
    /// 第一个 `IdentityFile`,已展开 `~`。没写就是 nil。
    var identityFile: String?

    var id: String { alias }
}

/// 极简 ssh_config 解析,只为「一键导入主机」服务。
///
/// ## 语义(与 OpenSSH 一致的那部分)
///
/// - 关键字不分大小写,值与关键字之间可以是空白或 `=`,值可以用双引号包住。
/// - **同一个选项取第一次出现的值**。所以末尾的 `Host *` 只给前面没写过的选项兜底,
///   前面的具体配置不会被它覆盖。这是最容易写反的一条。
/// - `Host` 后可以跟多个模式,支持 `*` `?` 通配和 `!` 否定。
///   带通配符的模式本身不是一台具体的主机,不导入,只参与给别的主机提供默认值。
/// - `HostName` 里的 `%h` 替换成别名。
///
/// ## 刻意不支持
///
/// - `Match` 块:条件涉及执行命令、本机用户等,算不准就不算。整块跳过。
/// - `Include`:需要读别的文件,导入功能不值得为此展开一棵文件树。
/// - `ProxyJump` / `ProxyCommand`:导入时不解析，需在编辑页手动选择已保存的跳板机。
///   这类条目照常导入(用户也许会改成直连),由连接时的报错说明情况。
enum SSHConfigParser {

    private struct Block {
        /// nil 表示文件开头、还没遇到任何 `Host` 行的全局区:对所有主机生效。
        var patterns: [String]?
        var options: [(key: String, value: String)] = []
    }

    static func parse(_ text: String, defaultUser: String, homeDirectory: String) -> [SSHConfigEntry] {
        var blocks: [Block] = [Block(patterns: nil)]
        var inMatchBlock = false

        for rawLine in text.components(separatedBy: .newlines) {
            guard let (key, value) = splitLine(rawLine) else { continue }
            switch key {
            case "host":
                inMatchBlock = false
                let patterns = splitPatterns(value)
                blocks.append(Block(patterns: patterns))
            case "match":
                inMatchBlock = true
            default:
                guard !inMatchBlock else { continue }
                blocks[blocks.count - 1].options.append((key, value))
            }
        }

        // 收集具体别名(不带通配、不是否定),按首次出现的顺序去重。
        var aliases: [String] = []
        var seen = Set<String>()
        for block in blocks {
            for pattern in block.patterns ?? [] where !isWildcard(pattern) && !pattern.hasPrefix("!") {
                if seen.insert(pattern).inserted { aliases.append(pattern) }
            }
        }

        return aliases.map { alias in
            var resolved: [String: String] = [:]
            for block in blocks where matches(alias, patterns: block.patterns) {
                for (key, value) in block.options where resolved[key] == nil {
                    resolved[key] = value
                }
            }
            let hostname = (resolved["hostname"] ?? alias)
                .replacingOccurrences(of: "%h", with: alias)
            let port = resolved["port"].flatMap(Int.init) ?? 22
            let identity = resolved["identityfile"].map { expandTilde($0, home: homeDirectory) }
            return SSHConfigEntry(
                alias: alias,
                hostname: hostname,
                user: resolved["user"] ?? defaultUser,
                port: (1...65535).contains(port) ? port : 22,
                identityFile: identity
            )
        }
    }

    // MARK: - 行解析

    /// 拆成(小写关键字, 去引号的值)。空行与注释返回 nil。
    private static func splitLine(_ line: String) -> (String, String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { return nil }

        guard let separator = trimmed.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "=" }) else {
            return nil
        }
        let key = trimmed[..<separator].lowercased()
        var rest = trimmed[separator...].drop(while: { $0 == " " || $0 == "\t" })
        if rest.first == "=" {
            rest = rest.dropFirst().drop(while: { $0 == " " || $0 == "\t" })
        }
        var value = String(rest).trimmingCharacters(in: .whitespaces)
        if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        guard !key.isEmpty, !value.isEmpty else { return nil }
        return (key, value)
    }

    private static func splitPatterns(_ value: String) -> [String] {
        value.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," })
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            .filter { !$0.isEmpty }
    }

    // MARK: - 模式匹配

    private static func isWildcard(_ pattern: String) -> Bool {
        pattern.contains("*") || pattern.contains("?")
    }

    /// OpenSSH 规则:任一否定模式命中则整行不匹配;否则至少一个肯定模式命中才算匹配。
    private static func matches(_ alias: String, patterns: [String]?) -> Bool {
        guard let patterns else { return true }
        var positive = false
        for pattern in patterns {
            if pattern.hasPrefix("!") {
                if glob(String(pattern.dropFirst()), alias) { return false }
            } else if glob(pattern, alias) {
                positive = true
            }
        }
        return positive
    }

    /// 只支持 `*` 与 `?` 的通配匹配,不分大小写(主机名本来就不分)。
    static func glob(_ pattern: String, _ text: String) -> Bool {
        let p = Array(pattern.lowercased())
        let t = Array(text.lowercased())
        var pi = 0, ti = 0
        var starP = -1, starT = 0
        while ti < t.count {
            if pi < p.count, p[pi] == "?" || p[pi] == t[ti] {
                pi += 1; ti += 1
            } else if pi < p.count, p[pi] == "*" {
                starP = pi; starT = ti; pi += 1
            } else if starP >= 0 {
                pi = starP + 1; starT += 1; ti = starT
            } else {
                return false
            }
        }
        while pi < p.count, p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    private static func expandTilde(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + String(path.dropFirst(1)) }
        return path
    }
}

// MARK: - 读取 IdentityFile

/// 读 `IdentityFile` 指向的私钥,失败时给出能让用户照着做的原因。
///
/// 导入时逐台调用;不在这里解析出密钥本体,只用 `OpenSSHKeyInspector` 认一下形态——
/// 真正的解析在连接时做,和手动粘贴走同一条路。
enum IdentityFileLoader {
    enum Failure: Error, Equatable {
        case missing(String)
        case unreadable(String)
        case invalid(String)

        var reason: String {
            switch self {
            case .missing(let path): return "找不到 \(path)"
            case .unreadable(let path): return "读不了 \(path)"
            case .invalid(let message): return message
            }
        }
    }

    static func load(path: String) -> Result<String, Failure> {
        guard FileManager.default.fileExists(atPath: path) else { return .failure(.missing(path)) }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
            return .failure(.unreadable(path))
        }
        do {
            _ = try OpenSSHKeyInspector.format(of: text)
            return .success(text)
        } catch let error as OpenSSHKeyInspector.InspectError {
            switch error {
            case .passphraseProtected:
                return .failure(.invalid("私钥带 passphrase,暂不支持(可用 ssh-keygen -p 去掉)"))
            case .looksLikePublicKey:
                return .failure(.invalid("指向的是公钥"))
            case .notAPrivateKey:
                return .failure(.invalid("不是私钥文件"))
            case .malformed(let detail):
                return .failure(.invalid("私钥格式有问题:\(detail)"))
            }
        } catch {
            return .failure(.invalid(error.localizedDescription))
        }
    }
}
