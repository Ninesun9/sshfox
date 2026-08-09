import Foundation

/// 随 App 附带的内置 Skill。
///
/// 正文放在 `Resources/BuiltinSkills/<key>.skill.md`，而不是硬编码成 Swift 字符串：
/// skill 正文是 markdown，写在 `.md` 里才好读好改，也能被工作区 skill 的同一套
/// `SkillParser` 解析，不会出现两份内容各自漂移。
///
/// 内置 skill 是**第一方内容**(我们自己写的)，`sourceURL` 保持 nil，
/// 因此注入时不加第三方围栏——围栏针对的是"谁写的"，不是"讲了什么"。
///
/// 资源文件名刻意扁平且唯一(`yabs.skill.md` 而不是 `yabs/SKILL.md`)：
/// 资源打包会把目录结构拍平，多个 `SKILL.md` 会撞名。
enum BuiltinSkills {
    struct Definition {
        /// 固定 UUID。必须稳定——`TaskRecord.enabledSkillKeys` 里存的是
        /// `local:<uuid>`，换一个 id 会让所有已勾选该 skill 的任务失效。
        let idString: String
        /// 资源名(不含 .md 扩展名)。
        let resourceName: String
        /// 是否在新任务里默认启用。
        let enabledByDefault: Bool

        var id: UUID? { UUID(uuidString: idString) }
    }

    /// 内置 skill 默认**不**自动启用。
    ///
    /// 默认启用意味着正文进每一次请求的 system prompt。像跑分这种"偶尔用一次"的
    /// 技能常驻上下文,纯属浪费——而且这套东西本来就有按需加载的路径:
    /// 模型能从 `list_skills` 看到 description,判断相关时再 `load_skill` 拉全文。
    /// 只有那种"每个任务都该遵守"的工作规范才值得 `enabledByDefault = true`。
    static let all: [Definition] = [
        .init(
            idString: "7A1C9E42-5D38-4B6A-9F21-8C0E4D7B3A15",
            resourceName: "yabs.skill",
            enabledByDefault: false
        ),
    ]

    /// 读取并解析一个内置 skill。资源缺失或 frontmatter 不合法时返回 nil
    /// (由单元测试兜底，不在运行时崩溃)。
    static func load(_ definition: Definition, bundle: Bundle = .main) -> LocalSkill? {
        guard let id = definition.id,
              let url = bundle.url(forResource: definition.resourceName, withExtension: "md"),
              let raw = try? String(contentsOf: url, encoding: .utf8)
        else { return nil }

        let parsed = SkillParser.parse(raw)
        guard let name = parsed.name, !name.isEmpty, !parsed.body.isEmpty else { return nil }

        return LocalSkill(
            id: id,
            name: name,
            summary: parsed.summary ?? "",
            body: parsed.body,
            enabledByDefault: definition.enabledByDefault,
            sourceURL: nil
        )
    }

    static func loadAll(bundle: Bundle = .main) -> [LocalSkill] {
        all.compactMap { load($0, bundle: bundle) }
    }
}
