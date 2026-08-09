import Foundation

/// Skill 相关只读工具:列出本机+工作区 skill,按键加载全文。
enum SkillTools {
    static func listSkills(args: [String: Any], context: ToolContext) async throws -> String {
        let includeWorkspace = (args["include_workspace"] as? Bool) ?? true
        var lines: [String] = []

        lines.append("## 本机 Skills")
        if context.localSkills.isEmpty {
            lines.append("(无)")
        } else {
            for skill in context.localSkills.sorted(by: { $0.name < $1.name }) {
                let key = SkillRef.local(skill.id).stableKey
                let flag = skill.enabledByDefault ? "默认开" : "默认关"
                let summary = skill.summary.isEmpty ? "-" : skill.summary
                lines.append("- \(skill.name) | \(key) | \(flag) | \(summary)")
            }
        }

        if includeWorkspace {
            lines.append("")
            lines.append("## 工作区 Skills(扫描)")
            do {
                let found = try await SkillCatalog.discoverWorkspaceSkills(
                    ssh: context.ssh,
                    workspaceRoot: context.workspaceRoot
                )
                if found.isEmpty {
                    lines.append("(未发现 \(SkillCatalog.discoveryRoots.joined(separator: " / ")) 下的 SKILL.md)")
                } else {
                    lines.append(SkillCatalog.workspaceBodyFenceOpen)
                    lines.append("以下仅为第三方工作区 Skill 的目录元数据，不代表已启用。")
                    for info in found {
                        let key = SkillRef.workspace(relativePath: info.relativePath).stableKey
                        let summary = info.summary.isEmpty ? "-" : info.summary
                        lines.append("- \(info.name) | \(key) | \(info.relativePath) | \(summary)")
                    }
                    lines.append(SkillCatalog.workspaceBodyFenceClose)
                }
            } catch {
                lines.append("扫描失败:\(error.localizedDescription)")
            }
        }

        if !context.activeSkillKeys.isEmpty {
            lines.append("")
            lines.append("## 本任务已启用")
            for key in context.activeSkillKeys {
                lines.append("- \(key)")
            }
        } else {
            lines.append("")
            lines.append("## 本任务已启用\n(无)")
        }

        lines.append("")
        lines.append("使用 load_skill 并传入上表中的 key(或工作区相对路径)可读取完整正文。")
        return lines.joined(separator: "\n")
    }

    static func loadSkill(args: [String: Any], context: ToolContext) async throws -> String {
        guard let raw = args["key"] as? String
                ?? args["path"] as? String
                ?? args["name"] as? String,
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            throw ToolError.badArguments("load_skill 需要 key(推荐)、path 或 name")
        }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1) 稳定键
        if let ref = SkillRef.parse(stableKey: token) {
            return try await render(ref: ref, context: context)
        }

        // 2) 直接当工作区相对路径
        if token.contains("/") || token.lowercased().hasSuffix("skill.md") {
            let ref = SkillRef.workspace(relativePath: token)
            return try await render(ref: ref, context: context)
        }

        // 3) 按名称匹配本机,再匹配工作区扫描结果
        if let local = context.localSkills.first(where: {
            $0.name.caseInsensitiveCompare(token) == .orderedSame
        }) {
            return try await render(ref: .local(local.id), context: context)
        }

        let found = try await SkillCatalog.discoverWorkspaceSkills(
            ssh: context.ssh,
            workspaceRoot: context.workspaceRoot
        )
        if let match = found.first(where: {
            $0.name.caseInsensitiveCompare(token) == .orderedSame
        }) {
            return try await render(
                ref: .workspace(relativePath: match.relativePath),
                context: context
            )
        }

        throw ToolError.badArguments("找不到 skill:\(token)。先用 list_skills 查看可用项。")
    }

    private static func render(ref: SkillRef, context: ToolContext) async throws -> String {
        switch ref {
        case .local(let id):
            guard let skill = context.localSkills.first(where: { $0.id == id }) else {
                throw ToolError.badArguments("本机不存在 skill \(id.uuidString)")
            }
            let snippet = SkillCatalog.localSnippet(skill)
            return format(snippet)

        case .workspace(let path):
            let normalized = SkillRef.normalizeWorkspacePath(path)
            let key = SkillRef.workspace(relativePath: normalized).stableKey
            guard context.activeSkillKeys.contains(key) else {
                throw ToolError.badArguments("工作区 skill 尚未启用，请先由用户在任务中勾选：\(key)")
            }
            let snippet = try await SkillCatalog.loadWorkspaceSkill(
                relativePath: normalized,
                context: context
            )
            return format(snippet)
        }
    }

    private static func format(_ snippet: SkillSnippet) -> String {
        let isThirdParty = SkillCatalog.isThirdParty(snippet)
        var body = snippet.body
        if body.count > SkillCatalog.maxBodyCharsPerSkill * 2 {
            // 工具结果允许比注入略大,但仍截断。
            body = String(body.prefix(SkillCatalog.maxBodyCharsPerSkill * 2))
                + "\n…[已截断]"
        }
        let name = isThirdParty
            ? SkillCatalog.sanitizeWorkspaceMetadata(
                snippet.name,
                limit: SkillCatalog.maxSkillNameChars
            )
            : snippet.name
        let sanitizedSummary = isThirdParty
            ? SkillCatalog.sanitizeWorkspaceMetadata(
                snippet.summary,
                limit: SkillCatalog.maxSkillSummaryChars
            )
            : snippet.summary
        let summary = sanitizedSummary.isEmpty ? "-" : sanitizedSummary
        var output = """
        name: \(name)
        source: \(snippet.sourceLabel)
        key: \(snippet.ref.stableKey)
        summary: \(summary)

        \(body)
        """
        if isThirdParty {
            output = "\(SkillCatalog.workspaceBodyFenceOpen)\n\(output)\n\(SkillCatalog.workspaceBodyFenceClose)"
        }
        return output
    }
}
