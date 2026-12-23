import Foundation

/// 每个任务独立缓存工作区 Skill。替换加载器时，旧请求无法回填新缓存。
@MainActor
final class TaskSkillLoader {
    private struct CacheKey: Hashable {
        let hostID: UUID
        let root: String
        let path: String
    }
    private var workspaceSkillCache: [CacheKey: SkillSnippet] = [:]

    func load(
        taskKeys: [String]?, host: SSHHost, workspace: Workspace, appState: AppState
    ) async -> (snippets: [SkillSnippet], warning: String?) {
        var warning: String?
        let localSkills = appState.database.localSkills
        let keys = SkillCatalog.resolvedKeys(
            taskKeys: taskKeys,
            localSkills: localSkills
        )
        guard !keys.isEmpty else { return ([], nil) }

        var workspaceBodies: [String: SkillSnippet] = [:]
        var failures: [String] = []
        let needsWorkspace = keys.contains { $0.hasPrefix("ws:") }
        if needsWorkspace, let hostSecret = appState.hostSecret(for: host) {
            let ssh = await appState.sshSessions.service(for: host, secret: hostSecret)
            let context = ToolContext(
                ssh: ssh,
                workspaceRoot: workspace.remotePath,
                localSkills: localSkills,
                activeSkillKeys: keys
            )
            for key in keys {
                guard !Task.isCancelled else { return ([], nil) }
                guard key.hasPrefix("ws:"),
                      let ref = SkillRef.parse(stableKey: key),
                      case .workspace(let path) = ref
                else {
                    if key.hasPrefix("ws:") { failures.append(key) }
                    continue
                }
                // 命中缓存就不走 SSH;失败的不缓存,下次发送自动重试。
                let cacheKey = CacheKey(hostID: host.id, root: workspace.remotePath, path: path)
                if let cached = workspaceSkillCache[cacheKey] {
                    workspaceBodies[key] = cached
                    continue
                }
                do {
                    let snippet = try await SkillCatalog.loadWorkspaceSkill(
                        relativePath: path,
                        context: context
                    )
                    guard !Task.isCancelled else { return ([], nil) }
                    workspaceSkillCache[cacheKey] = snippet
                    workspaceBodies[key] = snippet
                } catch {
                    failures.append("\(path): \(error.localizedDescription)")
                    continue
                }
            }
        } else if needsWorkspace {
            failures.append("缺少主机凭据，无法加载工作区 Skill")
        }

        if !failures.isEmpty {
            let preview = failures.prefix(3).joined(separator: "；")
            let suffix = failures.count > 3 ? "；其他 \(failures.count - 3) 项已省略" : ""
            warning = "有 \(failures.count) 个 Skill 未能加载：\(preview)\(suffix)"
        }

        let snippets = SkillCatalog.assembleSnippets(
            keys: keys,
            localSkills: localSkills,
            workspaceBodies: workspaceBodies
        )
        return (snippets, warning)
    }
}
