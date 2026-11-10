import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 内置 skill 的资源如果打包漏了、frontmatter 写坏了,运行时是**静默不出现**
/// (`load` 返回 nil),用户只会觉得"怎么没有这个技能"。所以必须在这里挡住。
final class BuiltinSkillsTests: XCTestCase {
    private var bundle: Bundle { Bundle(for: BuiltinSkillsTests.self) }

    /// 测试 bundle 与 App bundle 是分开的,资源要从被测 target 的 bundle 里找。
    private func loadAllFromAppBundle() -> [LocalSkill] {
        // @testable import 下,主 App 的 bundle 可以通过其中任意一个类型定位。
        let appBundle = Bundle(for: AppDatabase.self)
        return BuiltinSkills.all.compactMap {
            BuiltinSkills.load($0, bundle: appBundle) ?? BuiltinSkills.load($0, bundle: bundle)
        }
    }

    func testEveryDefinitionHasValidUUID() {
        for definition in BuiltinSkills.all {
            XCTAssertNotNil(
                definition.id,
                "内置 skill 的 UUID 字面量写错了:\(definition.idString)"
            )
        }
    }

    /// id 必须稳定:TaskRecord.enabledSkillKeys 里存的是 local:<uuid>,
    /// 改 id 会让所有已勾选它的任务静默失效。改这个断言前请三思。
    func testYabsSkillIDIsPinned() {
        let yabs = BuiltinSkills.all.first { $0.resourceName == "yabs.skill" }
        XCTAssertEqual(yabs?.idString, "7A1C9E42-5D38-4B6A-9F21-8C0E4D7B3A15")
    }

    func testAllBuiltinSkillsLoadAndParse() {
        let skills = loadAllFromAppBundle()
        XCTAssertEqual(
            skills.count, BuiltinSkills.all.count,
            "有内置 skill 没能加载——检查资源是否进了 Resources build phase"
        )
        for skill in skills {
            XCTAssertFalse(skill.name.isEmpty)
            XCTAssertFalse(skill.summary.isEmpty, "summary 用于 list_skills 匹配,不能为空")
            XCTAssertFalse(skill.body.isEmpty)
        }
    }

    /// 内置内容是第一方的,不能被当成第三方加围栏。
    func testBuiltinSkillIsNotThirdParty() {
        for skill in loadAllFromAppBundle() {
            XCTAssertNil(skill.sourceURL)
            XCTAssertFalse(skill.isImported)
            XCTAssertFalse(SkillCatalog.isThirdParty(SkillCatalog.localSnippet(skill)))
        }
    }

    /// 跑分是"偶尔用一次"的技能,不该常驻每一次请求的 system prompt。
    /// 它靠 list_skills 的 description 被发现、靠 load_skill 按需拉全文。
    func testYabsIsNotEnabledByDefault() {
        let yabs = BuiltinSkills.all.first { $0.resourceName == "yabs.skill" }
        XCTAssertEqual(yabs?.enabledByDefault, false)
    }

    /// 默认启用的 skill 每次请求都会进 system prompt。正文超预算会被截断,
    /// 等于用户以为启用了完整技能、实际拿到半截。
    func testBuiltinBodyFitsInjectionBudget() {
        for skill in loadAllFromAppBundle() {
            XCTAssertLessThanOrEqual(
                skill.body.count, SkillCatalog.maxBodyCharsPerSkill,
                "\(skill.name) 正文 \(skill.body.count) 字符,超过单条注入上限,会被截断"
            )
        }
    }

    func testYabsSkillCoversTheNonObviousRules() throws {
        let skills = loadAllFromAppBundle()
        let yabs = try XCTUnwrap(skills.first { $0.name.contains("YABS") })
        // 这三条是脚本读出来的、命令本身看不出来的事实,漏掉任何一条都会造成真实损害:
        // 在项目目录里拉 2GB 文件、把跑分公开上传、用 run_command 跑 20 分钟的任务。
        XCTAssertTrue(yabs.body.contains("cd /tmp"), "必须提示切到 /tmp,否则会在用户项目里写 2GB")
        XCTAssertTrue(yabs.body.contains("--upload"), "必须提示 Geekbench 会公开上传结果")
        XCTAssertTrue(
            yabs.body.contains("start_background_job"),
            "必须提示用后台任务,run_command 120 秒就超时了"
        )
    }
}
