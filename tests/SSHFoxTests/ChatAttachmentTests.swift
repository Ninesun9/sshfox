import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

final class ChatAttachmentTests: XCTestCase {
    func testComposeAppendsReferences() {
        let text = ChatAttachmentModel.compose(text: "  看下这个日志 ", references: ["sshfox-attachments/a.log", "sshfox-attachments/b.png"])
        XCTAssertTrue(text.hasPrefix("看下这个日志\n\n附件"))
        XCTAssertTrue(text.hasSuffix("- sshfox-attachments/a.log\n- sshfox-attachments/b.png"))
    }

    func testComposeWithoutReferencesIsPlainText() {
        XCTAssertEqual(ChatAttachmentModel.compose(text: " hi \n", references: []), "hi")
    }

    /// 只发附件不打字也要能发,并且给模型一句开场,而不是一条只有清单的消息。
    func testComposeAttachmentsOnly() {
        let text = ChatAttachmentModel.compose(text: "   ", references: ["sshfox-attachments/x"])
        XCTAssertFalse(text.hasPrefix("\n"))
        XCTAssertTrue(text.contains("sshfox-attachments/x"))
    }

    func testSanitizedName() {
        XCTAssertEqual(RemoteUpload.sanitizedName("report.pdf"), "report.pdf")
        XCTAssertEqual(RemoteUpload.sanitizedName("a/b.txt"), "a_b.txt")
        XCTAssertEqual(RemoteUpload.sanitizedName(".env"), "env", "上传后不能变成隐藏文件")
        XCTAssertEqual(RemoteUpload.sanitizedName("..."), "附件")
        XCTAssertEqual(RemoteUpload.sanitizedName("a\nb"), "a_b")
    }

    /// `.env` 去掉开头的点之后不再是隐藏文件,但仍然要被 PathGuard 当成普通文件放行——
    /// 反过来说,传上去的名字不能恰好命中敏感规则以外的东西被意外放大权限。这里只确认
    /// 清洗后的名字不再是 `.env`(那样 AI 读不到,用户会以为附件丢了)。
    func testSanitizedEnvIsReadableByAgent() {
        XCTAssertFalse(PathGuard.isSensitivePath(RemoteUpload.sanitizedName(".env")))
    }

    func testPhotoFileName() {
        var components = DateComponents()
        components.year = 2026; components.month = 11; components.day = 17
        components.hour = 9; components.minute = 5; components.second = 3
        let date = Calendar.current.date(from: components)!
        XCTAssertEqual(ChatAttachmentModel.photoFileName(date: date, index: 0, ext: "heic"), "照片-20261117-090503.heic")
        XCTAssertEqual(ChatAttachmentModel.photoFileName(date: date, index: 2, ext: "png"), "照片-20261117-090503-3.png")
    }
}
