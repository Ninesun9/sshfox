import XCTest
import UniformTypeIdentifiers
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests)。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 拖放取 URL:访达给的是 `public.file-url`,载荷可能是 URL 对象,也可能是它的 data 表示。
final class PlatformFileDropTests: XCTestCase {
    func testReadsFileURLFromURLAndDataPayloads() async {
        let a = URL(fileURLWithPath: "/tmp/sshfox-drop/a b.txt")
        let b = URL(fileURLWithPath: "/tmp/sshfox-drop/照片.png")
        let providers = [
            NSItemProvider(item: a as NSURL, typeIdentifier: UTType.fileURL.identifier),
            NSItemProvider(item: b.dataRepresentation as NSData, typeIdentifier: UTType.fileURL.identifier),
        ]
        let urls = await PlatformFileDrop.fileURLs(from: providers)
        XCTAssertEqual(urls.map(\.path), [a.path, b.path])
    }

    func testSkipsNonFileItems() async {
        let web = NSItemProvider(
            item: URL(string: "https://example.com/x")! as NSURL, typeIdentifier: UTType.fileURL.identifier
        )
        let text = NSItemProvider(item: "hello" as NSString, typeIdentifier: UTType.plainText.identifier)
        let urls = await PlatformFileDrop.fileURLs(from: [web, text])
        XCTAssertTrue(urls.isEmpty)
    }
}
