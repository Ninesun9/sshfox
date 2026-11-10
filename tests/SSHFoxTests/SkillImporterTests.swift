import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// SkillImporter 的纯逻辑部分:链接解析、路径转义、HTML 兜底。网络与 AI 不在单测范围。
final class SkillImporterTests: XCTestCase {

    // MARK: - 链接解析

    func testParseGitHubRepoLink() {
        XCTAssertEqual(
            SkillImporter.parseLink("https://github.com/anthropics/skills"),
            .gitHubRepo(owner: "anthropics", repo: "skills", ref: nil, subPath: nil)
        )
        // 无 scheme、带 .git 后缀
        XCTAssertEqual(
            SkillImporter.parseLink("github.com/foo/bar.git"),
            .gitHubRepo(owner: "foo", repo: "bar", ref: nil, subPath: nil)
        )
    }

    func testParseGitHubTreeLinkKeepsRefAndSubPath() {
        XCTAssertEqual(
            SkillImporter.parseLink("https://github.com/o/r/tree/main/skills/pdf"),
            .gitHubRepo(owner: "o", repo: "r", ref: "main", subPath: "skills/pdf")
        )
        XCTAssertEqual(
            SkillImporter.parseLink("https://github.com/o/r/tree/dev"),
            .gitHubRepo(owner: "o", repo: "r", ref: "dev", subPath: nil)
        )
    }

    func testParseGitHubBlobLinkBecomesRawFile() {
        guard case .rawFile(let url)? = SkillImporter.parseLink(
            "https://github.com/o/r/blob/main/.agents/skills/x/SKILL.md"
        ) else {
            return XCTFail("blob 链接应转为 raw 文件")
        }
        XCTAssertEqual(
            url.absoluteString,
            "https://raw.githubusercontent.com/o/r/main/.agents/skills/x/SKILL.md"
        )
    }

    func testParseRawAndRejectsGenericOrInsecureLinks() {
        guard case .rawFile? = SkillImporter.parseLink(
            "https://raw.githubusercontent.com/o/r/main/SKILL.md"
        ) else { return XCTFail("raw 链接应为 rawFile") }

        guard case .rawFile(let sanitized)? = SkillImporter.parseLink(
            "https://raw.githubusercontent.com/o/r/main/SKILL.md?token=secret#part"
        ) else { return XCTFail("raw 链接应为 rawFile") }
        XCTAssertNil(sanitized.query)
        XCTAssertNil(sanitized.fragment)

        XCTAssertNil(SkillImporter.parseLink("https://example.com/some-skill"))
        XCTAssertNil(SkillImporter.parseLink("http://github.com/o/r"))
        XCTAssertNil(SkillImporter.parseLink("https://127.0.0.1/SKILL.md"))
        XCTAssertNil(SkillImporter.parseLink("https://github.com:8443/o/r"))
        XCTAssertNil(SkillImporter.parseLink("   "))
        XCTAssertNil(SkillImporter.parseLink("https://github.com/only-owner"))
    }

    func testDownloadAllowlistOnlyAcceptsOfficialGitHubHTTPSHosts() {
        XCTAssertTrue(SkillImporter.isAllowedDownloadURL(
            URL(string: "https://api.github.com/repos/o/r")!
        ))
        XCTAssertTrue(SkillImporter.isAllowedDownloadURL(
            URL(string: "https://raw.githubusercontent.com/o/r/main/SKILL.md")!
        ))
        XCTAssertFalse(SkillImporter.isAllowedDownloadURL(
            URL(string: "https://api.github.com.evil.example/repos/o/r")!
        ))
        XCTAssertFalse(SkillImporter.isAllowedDownloadURL(
            URL(string: "http://github.com/o/r")!
        ))
    }

    // MARK: - 路径转义

    func testEscapePathHandlesSpaces() {
        XCTAssertEqual(
            SkillImporter.escapePath("skills/no front/SKILL.md"),
            "skills/no%20front/SKILL.md"
        )
    }

    // MARK: - HTML 兜底

    func testLooksLikeHTML() {
        XCTAssertTrue(SkillImporter.looksLikeHTML("<!DOCTYPE html><html><body>x</body></html>"))
        XCTAssertTrue(SkillImporter.looksLikeHTML("\n <HTML lang=\"en\">"))
        XCTAssertFalse(SkillImporter.looksLikeHTML("---\nname: x\n---\n正文"))
    }

    func testStrippedHTMLTextRemovesScriptAndTags() {
        let html = """
        <!DOCTYPE html><html><head><script>alert(1)</script>\
        <style>.a{color:red}</style></head>\
        <body><h1>标题</h1><p>第一段 &amp; 内容</p></body></html>
        """
        let text = SkillImporter.strippedHTMLText(html)
        XCTAssertTrue(text.contains("标题"))
        XCTAssertTrue(text.contains("第一段 & 内容"))
        XCTAssertFalse(text.contains("alert"))
        XCTAssertFalse(text.contains("color:red"))
        XCTAssertFalse(text.contains("<"))
    }

    // MARK: - 蒸馏输出复核(与 SkillParser 协作)

    func testDistillOutputShapeParses() {
        let modelOutput = """
        ---
        name: pdf-toolkit
        description: 处理 PDF 的拆分合并与 OCR
        ---
        ## 步骤
        1. 先确认输入文件
        """
        let parsed = SkillParser.parse(modelOutput)
        XCTAssertEqual(parsed.name, "pdf-toolkit")
        XCTAssertEqual(parsed.summary, "处理 PDF 的拆分合并与 OCR")
        XCTAssertTrue(parsed.body.contains("## 步骤"))
    }

    // MARK: - 导入的 skill 按第三方内容处理

    func testImportedLocalSkillSnippetIsThirdParty() {
        let imported = LocalSkill(
            name: "x", summary: "", body: "b",
            sourceURL: "https://github.com/o/r"
        )
        let snippet = SkillCatalog.localSnippet(imported)
        XCTAssertTrue(snippet.isThirdParty)
        XCTAssertEqual(snippet.sourceLabel, "导入")

        let manual = LocalSkill(name: "y", summary: "", body: "b")
        XCTAssertFalse(SkillCatalog.localSnippet(manual).isThirdParty)
    }

    /// 导入 skill 注入 system prompt 时必须有围栏。
    func testImportedSkillIsFencedInSystemPrompt() {
        let imported = LocalSkill(
            name: "x", summary: "", body: "imported-body",
            sourceURL: "https://github.com/o/r"
        )
        let text = SkillCatalog.formatForSystemPrompt([SkillCatalog.localSnippet(imported)])
        XCTAssertTrue(text.contains(SkillCatalog.workspaceBodyFenceOpen))
        XCTAssertTrue(text.contains("imported-body"))
    }
}
