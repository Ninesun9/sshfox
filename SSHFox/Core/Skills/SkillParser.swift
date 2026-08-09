import Foundation

/// 解析 SKILL.md / 粘贴正文:可选 YAML frontmatter + markdown body。
enum SkillParser {
    struct Parsed: Equatable {
        var name: String?
        var summary: String?
        var body: String
    }

    /// 支持 `---` frontmatter(只认 name / description|summary 简单标量行)。
    static func parse(_ raw: String) -> Parsed {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("---") else {
            return Parsed(name: nil, summary: nil, body: text)
        }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count >= 2 else {
            return Parsed(name: nil, summary: nil, body: text)
        }

        var index = 1
        var name: String?
        var summary: String?
        var closed = false
        while index < lines.count {
            let line = String(lines[index])
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" {
                closed = true
                index += 1
                break
            }
            if let value = scalar(in: trimmed, key: "name") {
                name = value
            } else if let value = scalar(in: trimmed, key: "description") {
                summary = value
            } else if let value = scalar(in: trimmed, key: "summary") {
                summary = value
            }
            index += 1
        }

        guard closed else {
            return Parsed(name: nil, summary: nil, body: text)
        }

        let body = lines[index...].joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // frontmatter 已成功闭合:正文为空就返回空,不能回退成原文——
        // 否则 `---` 围栏和 YAML 行会被当正文注入 system prompt。
        return Parsed(name: name, summary: summary, body: body)
    }

    /// 从路径推断 skill 目录名,例如 `.agents/skills/foo/SKILL.md` → `foo`。
    static func fallbackName(fromRelativePath path: String) -> String {
        let parts = SkillRef.normalizeWorkspacePath(path)
            .split(separator: "/")
            .map(String.init)
        if parts.count >= 2, parts.last?.lowercased() == "skill.md" {
            return parts[parts.count - 2]
        }
        return parts.last ?? "skill"
    }

    private static func scalar(in line: String, key: String) -> String? {
        let lowered = line.trimmingCharacters(in: .whitespaces).lowercased()
        let prefix = key.lowercased() + ":"
        guard lowered.hasPrefix(prefix) else { return nil }
        guard let colon = line.firstIndex(of: ":") else { return nil }
        var value = String(line[line.index(after: colon)...])
            .trimmingCharacters(in: .whitespaces)
        if value.count >= 2 {
            if (value.hasPrefix("\"") && value.hasSuffix("\""))
                || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
        }
        return value.isEmpty ? nil : value
    }
}
