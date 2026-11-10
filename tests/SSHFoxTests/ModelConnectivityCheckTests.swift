import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

/// 连通性自检的**错误翻译**测试。
///
/// 这个功能的价值不在"发了个请求",在于把 404 翻译成「Base URL 路径不对」、
/// 把 401 翻译成「Key 被拒绝」。翻译错了或漏了,用户看到的还是一串没法行动的原始错误,
/// 等于这个按钮没做。所以这里逐类钉住,而不是只测一个 happy path。
final class ModelConnectivityCheckTests: XCTestCase {

    // MARK: - 不发请求就能查出来的

    func testEmptyFieldsAreCaughtLocally() {
        XCTAssertEqual(
            ModelConnectivityCheck.staticProblem(baseURL: "", modelID: "m")?.headline,
            "Base URL 是空的"
        )
        XCTAssertEqual(
            ModelConnectivityCheck.staticProblem(baseURL: "https://a.com/v1", modelID: "  ")?.headline,
            "模型 ID 是空的"
        )
    }

    /// 把文档里的完整 URL 整段粘进来是几乎每个人都会犯一次的错,
    /// 而它的服务端表现是 404——看起来像"服务挂了",极难自己想到是多了一段路径。
    /// 所以必须在本地就拦住并**指名道姓**说是哪一段多了。
    func testFullEndpointPastedIntoBaseURLIsCaught() {
        let outcome = ModelConnectivityCheck.staticProblem(
            baseURL: "https://api.deepseek.com/v1/chat/completions", modelID: "deepseek-chat"
        )
        XCTAssertEqual(outcome?.ok, false)
        XCTAssertEqual(outcome?.headline, "Base URL 里多写了 /chat/completions")
    }

    func testNonHTTPSchemeIsRejected() {
        let outcome = ModelConnectivityCheck.staticProblem(baseURL: "ftp://a.com/v1", modelID: "m")
        XCTAssertEqual(outcome?.headline, "Base URL 的协议不对")
    }

    func testMissingHostIsRejected() {
        let outcome = ModelConnectivityCheck.staticProblem(baseURL: "https:///v1", modelID: "m")
        XCTAssertEqual(outcome?.headline, "Base URL 缺少域名")
    }

    func testValidConfigHasNoStaticProblem() {
        XCTAssertNil(
            ModelConnectivityCheck.staticProblem(
                baseURL: "https://api.deepseek.com/v1", modelID: "deepseek-chat"
            )
        )
        // 前后空格是从别处复制粘贴的常态,不该被当成错误。
        XCTAssertNil(
            ModelConnectivityCheck.staticProblem(
                baseURL: "  https://api.deepseek.com/v1  ", modelID: "deepseek-chat"
            )
        )
    }

    /// 明文 http 是**警告不是错误**:内网自部署确实这么用,
    /// 把它当阻塞错误会导致自部署服务根本测不了。
    func testPlainHTTPWarnsButDoesNotBlock() {
        XCTAssertNil(
            ModelConnectivityCheck.staticProblem(baseURL: "http://192.168.1.10:8000/v1", modelID: "m"),
            "http 不能进 staticProblem,否则自部署服务无法测试"
        )
        XCTAssertNotNil(ModelConnectivityCheck.warning(baseURL: "http://192.168.1.10:8000/v1"))
        XCTAssertNil(ModelConnectivityCheck.warning(baseURL: "https://api.deepseek.com/v1"))
    }

    // MARK: - HTTP 状态码翻译

    func testAuthFailureNamesTheKey() {
        for code in [401, 403] {
            let outcome = ModelConnectivityCheck.describe(
                ModelProviderError.httpError(code, #"{"error":"invalid api key"}"#)
            )
            XCTAssertFalse(outcome.ok)
            XCTAssertTrue(outcome.headline.contains("API Key"), "HTTP \(code):\(outcome.headline)")
        }
    }

    func testNotFoundPointsAtBaseURL() {
        let outcome = ModelConnectivityCheck.describe(ModelProviderError.httpError(404, "not found"))
        XCTAssertTrue(outcome.headline.contains("找不到"))
        // 必须给出可执行的下一步,而不是只说"404"。
        XCTAssertTrue(outcome.detail?.contains("/v1") == true, "404 的说明里要提示 /v1")
    }

    /// 400 有两种完全不同的原因,给的指引也不同——混在一起说就等于没说。
    func testBadRequestDistinguishesModelIDFromOtherCauses() {
        let modelIssue = ModelConnectivityCheck.describe(
            ModelProviderError.httpError(400, #"{"error":{"message":"The model `gpt-9` does not exist"}}"#)
        )
        XCTAssertTrue(modelIssue.headline.contains("模型 ID"), modelIssue.headline)

        let otherIssue = ModelConnectivityCheck.describe(
            ModelProviderError.httpError(400, #"{"error":"messages is required"}"#)
        )
        XCTAssertFalse(otherIssue.headline.contains("模型 ID"), otherIssue.headline)
    }

    /// 限流和配置错误要分清:这种情况下用户**不该**去改配置。
    func testRateLimitSaysConfigMayBeFine() {
        let outcome = ModelConnectivityCheck.describe(ModelProviderError.httpError(429, ""))
        XCTAssertTrue(outcome.headline.contains("限流") || outcome.headline.contains("余额"))
        XCTAssertTrue(outcome.detail?.contains("配置本身可能是对的") == true)
    }

    func testServerErrorIsNotBlamedOnTheUser() {
        let outcome = ModelConnectivityCheck.describe(ModelProviderError.httpError(503, ""))
        XCTAssertTrue(outcome.detail?.contains("不是你的配置问题") == true)
    }

    /// 响应体可能很长(有的服务会回一整页 HTML),不能整段塞进 UI。
    func testLongResponseBodyIsTruncated() {
        let outcome = ModelConnectivityCheck.describe(
            ModelProviderError.httpError(418, String(repeating: "x", count: 5000))
        )
        XCTAssertLessThan(outcome.detail?.count ?? 0, 300)
    }

    // MARK: - 网络层翻译

    func testNetworkErrorsAreTranslated() {
        let cases: [(URLError.Code, String)] = [
            (.cannotFindHost, "域名"),
            (.notConnectedToInternet, "网络"),
            (.timedOut, "超时"),
            (.cannotConnectToHost, "连不上"),
            (.secureConnectionFailed, "证书"),
        ]
        for (code, expected) in cases {
            let outcome = ModelConnectivityCheck.describe(URLError(code))
            XCTAssertFalse(outcome.ok)
            XCTAssertTrue(
                outcome.headline.contains(expected),
                "\(code) 应该翻译出「\(expected)」,实际是「\(outcome.headline)」"
            )
        }
    }

    /// 连上了、Key 也对、但一个字都没回——这是兼容性问题,
    /// 不能报成"配置错误"让用户去改一个其实没错的配置。
    func testEmptyResponseIsNotBlamedOnConfiguration() {
        let outcome = ModelConnectivityCheck.describe(ModelProviderError.emptyResponse)
        XCTAssertFalse(outcome.ok)
        XCTAssertTrue(outcome.headline.contains("没有返回内容"))
        XCTAssertTrue(outcome.detail?.contains("兼容") == true)
    }

    func testUnknownErrorStillProducesSomethingReadable() {
        struct Weird: Error, LocalizedError {
            var errorDescription: String? { "something odd" }
        }
        let outcome = ModelConnectivityCheck.describe(Weird())
        XCTAssertFalse(outcome.ok)
        XCTAssertEqual(outcome.detail, "something odd")
    }

    // MARK: - 跑一次(用假 provider,不发真实网络请求)

    func testRunReportsSuccessOnFirstDelta() async {
        let config = ModelConfiguration(
            name: "t", baseURL: "https://api.example.com/v1", modelID: "m-1"
        )
        let outcome = await ModelConnectivityCheck.run(
            config: config, apiKey: "k", provider: StubProvider(events: [.delta("hi")])
        )
        XCTAssertTrue(outcome.ok, outcome.headline)
        XCTAssertTrue(outcome.detail?.contains("m-1") == true)
    }

    /// usage 事件可能先于正文到达。把它当成功会让"能连上但模型不回话"误报成正常。
    func testRunDoesNotTreatUsageAloneAsSuccess() async {
        let config = ModelConfiguration(
            name: "t", baseURL: "https://api.example.com/v1", modelID: "m-1"
        )
        let outcome = await ModelConnectivityCheck.run(
            config: config, apiKey: "k",
            provider: StubProvider(events: [.usage(prompt: 1, completion: 0)])
        )
        XCTAssertFalse(outcome.ok, "只收到 usage 不能算连通")
    }

    func testRunTranslatesProviderFailure() async {
        let config = ModelConfiguration(
            name: "t", baseURL: "https://api.example.com/v1", modelID: "m-1"
        )
        let outcome = await ModelConnectivityCheck.run(
            config: config, apiKey: "k",
            provider: StubProvider(events: [], failure: ModelProviderError.httpError(401, ""))
        )
        XCTAssertFalse(outcome.ok)
        XCTAssertTrue(outcome.headline.contains("API Key"))
    }

    /// 本地就能查出的问题必须在**发请求之前**返回,不浪费一次往返。
    func testRunShortCircuitsOnStaticProblem() async {
        let config = ModelConfiguration(
            name: "t", baseURL: "https://a.com/v1/chat/completions", modelID: "m"
        )
        let stub = StubProvider(events: [.delta("hi")])
        let outcome = await ModelConnectivityCheck.run(config: config, apiKey: "k", provider: stub)
        XCTAssertFalse(outcome.ok)
        XCTAssertFalse(stub.didStream, "有本地问题时不该真的发请求")
    }

    // MARK: - 辅助

    private final class StubProvider: ModelProvider, @unchecked Sendable {
        private let events: [ModelEvent]
        private let failure: Error?
        private(set) var didStream = false

        init(events: [ModelEvent], failure: Error? = nil) {
            self.events = events
            self.failure = failure
        }

        func stream(
            messages: [ProviderMessage], tools: [[String: Any]]
        ) -> AsyncThrowingStream<ModelEvent, Error> {
            didStream = true
            let events = events
            let failure = failure
            return AsyncThrowingStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish(throwing: failure)
            }
        }
    }
}
