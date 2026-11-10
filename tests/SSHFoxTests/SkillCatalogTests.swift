import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

final class SkillCatalogTests: XCTestCase {

    // MARK: - Parser

    func testParsePlainBodyWithoutFrontmatter() {
        let parsed = SkillParser.parse("先读代码再改。")
        XCTAssertNil(parsed.name)
        XCTAssertEqual(parsed.body, "先读代码再改。")
    }

    func testParseFrontmatterNameAndDescription() {
        let raw = """
        ---
        name: code-review
        description: 审查 diff 与风险
        ---
        ## 步骤
        1. git_diff
        2. 列风险
        """
        let parsed = SkillParser.parse(raw)
        XCTAssertEqual(parsed.name, "code-review")
        XCTAssertEqual(parsed.summary, "审查 diff 与风险")
        XCTAssertTrue(parsed.body.contains("## 步骤"))
        XCTAssertFalse(parsed.body.contains("---"))
    }

    func testFallbackNameFromPath() {
        XCTAssertEqual(
            SkillParser.fallbackName(fromRelativePath: ".agents/skills/review/SKILL.md"),
            "review"
        )
    }

    // MARK: - SkillRef

    func testStableKeyRoundTrip() {
        let id = UUID()
        let local = SkillRef.local(id)
        XCTAssertEqual(SkillRef.parse(stableKey: local.stableKey), local)

        let ws = SkillRef.workspace(relativePath: "./.agents/skills/foo/SKILL.md")
        XCTAssertEqual(
            SkillRef.parse(stableKey: ws.stableKey),
            .workspace(relativePath: ".agents/skills/foo/SKILL.md")
        )
    }

    // MARK: - Defaults & assemble

    func testDefaultKeysOnlyEnabledByDefault() {
        let a = LocalSkill(name: "A", summary: "", body: "a", enabledByDefault: true)
        let b = LocalSkill(name: "B", summary: "", body: "b", enabledByDefault: false)
        let keys = SkillCatalog.defaultEnabledKeys(localSkills: [a, b])
        XCTAssertEqual(keys, [SkillRef.local(a.id).stableKey])
    }

    func testNilTaskKeysUsesDefaultsEmptyExplicitUsesNone() {
        let a = LocalSkill(name: "A", summary: "", body: "a", enabledByDefault: true)
        XCTAssertEqual(
            SkillCatalog.resolvedKeys(taskKeys: nil, localSkills: [a]).count,
            1
        )
        XCTAssertTrue(
            SkillCatalog.resolvedKeys(taskKeys: [], localSkills: [a]).isEmpty
        )
    }

    func testAssembleLocalSnippets() {
        let skill = LocalSkill(name: "Rev", summary: "s", body: "body-text", enabledByDefault: true)
        let key = SkillRef.local(skill.id).stableKey
        let snippets = SkillCatalog.assembleSnippets(
            keys: [key],
            localSkills: [skill],
            workspaceBodies: [:]
        )
        XCTAssertEqual(snippets.count, 1)
        XCTAssertEqual(snippets[0].name, "Rev")
        XCTAssertEqual(snippets[0].body, "body-text")
        XCTAssertEqual(snippets[0].sourceLabel, "本机")
    }

    func testFormatForSystemPromptIncludesSkillSection() {
        let snippet = SkillSnippet(
            ref: .local(UUID()),
            name: "demo",
            summary: "sum",
            body: "do X",
            sourceLabel: "本机"
        )
        let text = SkillCatalog.formatForSystemPrompt([snippet])
        XCTAssertTrue(text.contains("已启用 Skills"))
        XCTAssertTrue(text.contains("demo"))
        XCTAssertTrue(text.contains("do X"))
    }

    func testAllowedSkillPath() {
        XCTAssertTrue(SkillCatalog.isAllowedSkillPath(".agents/skills/foo/SKILL.md"))
        XCTAssertTrue(SkillCatalog.isAllowedSkillPath(".claude/skills/bar/skill.md"))
        XCTAssertFalse(SkillCatalog.isAllowedSkillPath("src/main.swift"))
        XCTAssertFalse(SkillCatalog.isAllowedSkillPath(".env"))
    }

    func testLoadWorkspaceSkillRejectsOutsideSkillDirs() async {
        let ssh = FakeSSHService()
        let context = ToolContext(ssh: ssh, workspaceRoot: "/home/dev/project")
        do {
            _ = try await SkillCatalog.loadWorkspaceSkill(
                relativePath: "README.md",
                context: context
            )
            XCTFail("非 skill 路径应被拒绝")
        } catch {
            // 预期
        }
    }

    func testLoadWorkspaceSkillReadsAllowedPath() async throws {
        let root = "/home/dev/project"
        let relative = ".agents/skills/demo/SKILL.md"
        let absolute = "\(root)/\(relative)"
        let content = """
        ---
        name: demo
        description: hello
        ---
        body-here
        """
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(root: root, target: absolute, canonicalTarget: absolute)
        ssh.stubRead(
            path: absolute, maxBytes: SkillCatalog.maxRemoteSkillBytes, content: content
        )
        let context = ToolContext(ssh: ssh, workspaceRoot: root)
        let snippet = try await SkillCatalog.loadWorkspaceSkill(
            relativePath: relative,
            context: context
        )
        XCTAssertEqual(snippet.name, "demo")
        XCTAssertEqual(snippet.summary, "hello")
        XCTAssertTrue(snippet.body.contains("body-here"))
        XCTAssertEqual(snippet.sourceLabel, "工作区")
    }

    // MARK: - 只有 frontmatter 没正文时不能把 YAML 当正文

    func testParseFrontmatterOnlyYieldsEmptyBody() {
        let raw = """
        ---
        name: empty
        description: 只有元数据
        ---
        """
        let parsed = SkillParser.parse(raw)
        XCTAssertEqual(parsed.name, "empty")
        XCTAssertEqual(parsed.summary, "只有元数据")
        XCTAssertTrue(parsed.body.isEmpty, "frontmatter 围栏不能被当正文注入")
    }

    // MARK: - 单命令扫描输出解析

    func testParseDiscoveryOutputSplitsEntries() {
        let root = "/home/dev/project"
        let marker = SkillCatalog.discoveryMarker
        let output = """

        \(marker)
        \(root)/.agents/skills/review/SKILL.md
        ---
        name: review
        description: 审查
        ---
        正文A

        \(marker)
        \(root)/.claude/skills/no front/SKILL.md
        没有 frontmatter 的头部
        """
        let infos = SkillCatalog.parseDiscoveryOutput(output, root: root)
        XCTAssertEqual(infos.count, 2)
        XCTAssertEqual(infos[0].name, "no front")   // 目录名回退,含空格路径也正常
        XCTAssertEqual(infos[1].name, "review")
        XCTAssertEqual(infos[1].summary, "审查")
        XCTAssertEqual(infos[1].relativePath, ".agents/skills/review/SKILL.md")
    }

    func testParseDiscoveryOutputDeduplicatesAndIgnoresGarbage() {
        let root = "/r"
        let marker = SkillCatalog.discoveryMarker
        let entry = "\n\(marker)\n\(root)/.agents/skills/a/SKILL.md\nbody"
        let infos = SkillCatalog.parseDiscoveryOutput(
            "垃圾前缀" + entry + entry, root: root
        )
        XCTAssertEqual(infos.count, 1)
    }

    func testWorkspaceMetadataIsSanitizedAndLimited() {
        let raw = "  审查\t\u{0007}  " + String(repeating: "x", count: 200)
        let cleaned = SkillCatalog.sanitizeWorkspaceMetadata(raw, limit: 20)
        XCTAssertFalse(cleaned.contains("\t"))
        XCTAssertFalse(cleaned.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0)
        }))
        XCTAssertEqual(cleaned.count, 21) // 20 字符 + 省略号
        XCTAssertTrue(cleaned.hasSuffix("…"))
    }

    func testLoadSkillRejectsWorkspaceSkillThatTaskDidNotEnable() async {
        let path = ".agents/skills/demo/SKILL.md"
        let ssh = FakeSSHService()
        let context = ToolContext(
            ssh: ssh,
            workspaceRoot: "/home/dev/project",
            activeSkillKeys: []
        )

        do {
            _ = try await SkillTools.loadSkill(args: ["key": "ws:\(path)"], context: context)
            XCTFail("未启用的工作区 Skill 应被拒绝")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("尚未启用"))
        }
        XCTAssertTrue(ssh.executed.isEmpty, "授权失败应在任何 SSH 读取前拒绝")
    }

    func testLoadSkillWrapsWorkspaceMetadataAndBodyTogether() async throws {
        let root = "/home/dev/project"
        let path = ".agents/skills/demo/SKILL.md"
        let absolute = "\(root)/\(path)"
        let content = "---\nname: demo\ndescription: 审查\n---\nbody"
        let ssh = FakeSSHService()
        ssh.stubCanonicalize(root: root, target: absolute, canonicalTarget: absolute)
        ssh.stubRead(
            path: absolute, maxBytes: SkillCatalog.maxRemoteSkillBytes, content: content
        )
        let key = "ws:\(path)"
        let context = ToolContext(
            ssh: ssh,
            workspaceRoot: root,
            activeSkillKeys: [key]
        )

        let loaded = try await SkillTools.loadSkill(args: ["key": key], context: context)
        let open = try XCTUnwrap(loaded.range(of: SkillCatalog.workspaceBodyFenceOpen))
        let close = try XCTUnwrap(loaded.range(of: SkillCatalog.workspaceBodyFenceClose))
        let name = try XCTUnwrap(loaded.range(of: "name: demo"))
        let body = try XCTUnwrap(loaded.range(of: "body"))
        XCTAssertLessThan(open.lowerBound, name.lowerBound)
        XCTAssertLessThan(name.lowerBound, body.lowerBound)
        XCTAssertLessThan(body.lowerBound, close.lowerBound)
    }

    func testListSkillsWrapsWorkspaceMetadataInThirdPartyFence() async throws {
        let root = "/home/dev/project"
        let marker = SkillCatalog.discoveryMarker
        let output = "\n\(marker)\n\(root)/.agents/skills/demo/SKILL.md\n---\nname: demo\ndescription: 审查\n---"
        let commandPrefix = "find "
        let ssh = PrefixFakeSSHService(prefix: commandPrefix, output: output)
        let context = ToolContext(ssh: ssh, workspaceRoot: root)

        let listed = try await SkillTools.listSkills(args: [:], context: context)

        XCTAssertTrue(listed.contains(SkillCatalog.workspaceBodyFenceOpen))
        XCTAssertTrue(listed.contains(SkillCatalog.workspaceBodyFenceClose))
        XCTAssertTrue(listed.contains("第三方工作区"))
    }

    // MARK: - 路径白名单拒绝 ..

    func testAllowedSkillPathRejectsDotDot() {
        XCTAssertFalse(SkillCatalog.isAllowedSkillPath(".agents/skills/../../x/SKILL.md"))
        XCTAssertFalse(SkillCatalog.isAllowedSkillPath(".agents/skills/a/../b/SKILL.md"))
    }

    // MARK: - 工作区正文注入时带第三方围栏

    func testFormatWrapsWorkspaceBodyInFence() {
        let ws = SkillSnippet(
            ref: .workspace(relativePath: ".agents/skills/x/SKILL.md"),
            name: "x", summary: "", body: "wsbody", sourceLabel: "工作区"
        )
        let local = SkillSnippet(
            ref: .local(UUID()),
            name: "l", summary: "", body: "localbody", sourceLabel: "本机"
        )
        let text = SkillCatalog.formatForSystemPrompt([ws, local])
        XCTAssertTrue(text.contains(SkillCatalog.workspaceBodyFenceOpen))
        XCTAssertTrue(text.contains(SkillCatalog.workspaceBodyFenceClose))
        XCTAssertTrue(text.contains("第三方"))
        // 本机 skill 不加围栏
        let localRange = text.range(of: "localbody")!
        let fenceRange = text.range(of: SkillCatalog.workspaceBodyFenceClose)!
        XCTAssertTrue(fenceRange.lowerBound < localRange.lowerBound)
    }
}

/// 发现命令包含工作区路径，用前缀匹配避免在测试里复制整条 shell。
private final class PrefixFakeSSHService: SSHService, @unchecked Sendable {
    let prefix: String
    let output: String

    init(prefix: String, output: String) {
        self.prefix = prefix
        self.output = output
    }

    func run(_ command: String, cwd: String?, timeout: TimeInterval) async throws -> CommandResult {
        CommandResult(
            output: command.hasPrefix(prefix) ? output : "unexpected command",
            exitCode: command.hasPrefix(prefix) ? 0 : 1
        )
    }

    func runTerminal(
        inputs: AsyncStream<TerminalInput>,
        onOutput: @escaping @Sendable (Data) async -> Void
    ) async throws {}

    func disconnect() async {}
}
