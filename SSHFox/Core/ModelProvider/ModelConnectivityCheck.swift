import Foundation

/// 模型配置的连通性自检。
///
/// 存在的理由:模型配置有四个字段(Base URL / 模型 ID / API Key / 供应商实现差异),
/// 填错任何一个的表现都是同一件事——**到了对话页才发现发不出消息**,而那时候用户
/// 已经建好主机、建好工作区、打好了一段任务描述。主机那边早就有「测试连接」了,
/// 模型这边不该让人靠猜。
///
/// 这里的价值不在"发一个请求",在**把错误翻译成"你哪里填错了"**。
/// `describe(_:)` 是纯函数,单测覆盖;`run(...)` 只负责发请求。
enum ModelConnectivityCheck {

    struct Outcome: Equatable {
        let ok: Bool
        /// 一句话结论,直接显示给用户。
        let headline: String
        /// 补充说明:该改哪个字段、或者原始错误。
        let detail: String?
    }

    // MARK: - 发请求之前先本地查一遍

    /// 不发网络请求就能发现的错误。
    ///
    /// 单独拎出来是因为这几种是最高频的手滑,而且**不该浪费一次往返**才告诉用户。
    /// 尤其是 `/chat/completions`:粘文档里的完整 URL 是几乎每个人都会犯一次的错,
    /// 而它的报错(404)看起来像"服务不可用",极难自己想到是多写了一段路径。
    static func staticProblem(baseURL: String, modelID: String) -> Outcome? {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmed.isEmpty {
            return Outcome(ok: false, headline: "Base URL 是空的", detail: nil)
        }
        if modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Outcome(ok: false, headline: "模型 ID 是空的", detail: nil)
        }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased() else {
            return Outcome(ok: false, headline: "Base URL 不是合法地址", detail: "应该形如 https://api.example.com/v1")
        }
        guard scheme == "http" || scheme == "https" else {
            return Outcome(ok: false, headline: "Base URL 的协议不对", detail: "只支持 http / https,当前是 \(scheme)")
        }
        if url.host?.isEmpty != false {
            return Outcome(ok: false, headline: "Base URL 缺少域名", detail: "应该形如 https://api.example.com/v1")
        }

        let path = trimmed.lowercased()
        if path.contains("/chat/completions") {
            return Outcome(
                ok: false,
                headline: "Base URL 里多写了 /chat/completions",
                detail: "只填到 /v1 就行,后面那段由 App 自己拼。"
            )
        }
        return nil
    }

    /// 不阻断测试、但值得说一句的问题。
    ///
    /// 和 `staticProblem` 分开是刻意的:明文 http 是**警告不是错误**——内网自部署
    /// 确实会这么用。早先的版本把它当阻塞错误返回,结果是自部署服务根本测不了,
    /// 那属于替用户做了不该由我们做的决定。
    static func warning(baseURL: String) -> String? {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard URL(string: trimmed)?.scheme?.lowercased() == "http" else { return nil }
        return "这是明文 http 连接,API Key 会以明文经过网络。内网自部署可以接受,公网服务请换 https。"
    }

    // MARK: - 把错误翻译成人话

    static func describe(_ error: Error) -> Outcome {
        if let providerError = error as? ModelProviderError {
            return describe(providerError)
        }
        if let urlError = error as? URLError {
            return describe(urlError)
        }
        return Outcome(ok: false, headline: "请求失败", detail: error.localizedDescription)
    }

    private static func describe(_ error: ModelProviderError) -> Outcome {
        switch error {
        case .badURL(let url):
            return Outcome(ok: false, headline: "Base URL 无效", detail: url)

        case .emptyResponse:
            // 连上了、也没报错,但一个字都没回。多半是兼容性问题而不是配置问题。
            return Outcome(
                ok: false,
                headline: "连上了,但模型没有返回内容",
                detail: "服务可达且 Key 有效,但响应是空的。可能是该服务的流式格式与 OpenAI 不完全兼容。"
            )

        case .httpError(let code, let body):
            return describeHTTP(code: code, body: body)
        }
    }

    private static func describeHTTP(code: Int, body: String) -> Outcome {
        let lower = body.lowercased()
        switch code {
        case 401, 403:
            return Outcome(ok: false, headline: "API Key 被拒绝(HTTP \(code))", detail: "检查 Key 是否填错、是否已过期或被吊销。")

        case 404:
            return Outcome(
                ok: false,
                headline: "地址找不到(HTTP 404)",
                detail: "Base URL 的路径很可能不对。多数服务应以 /v1 结尾,例如 https://api.deepseek.com/v1。"
            )

        case 400, 422:
            // 400 最常见的两种原因要分开:模型 ID 写错,和请求被服务拒绝。
            if lower.contains("model") {
                return Outcome(
                    ok: false,
                    headline: "模型 ID 不被接受(HTTP \(code))",
                    detail: [
                        "服务不认识这个模型名。",
                        snippet(body).map { "原始响应:\($0)" },
                    ].compactMap { $0 }.joined(separator: "\n")
                )
            }
            return Outcome(ok: false, headline: "请求被拒绝(HTTP \(code))", detail: snippet(body))

        case 429:
            return Outcome(
                ok: false,
                headline: "触发限流或余额不足(HTTP 429)",
                detail: "配置本身可能是对的。稍后重试,或检查账户余额。"
            )

        case 500...599:
            return Outcome(
                ok: false,
                headline: "服务端错误(HTTP \(code))",
                detail: "这一般不是你的配置问题,是对方服务的状态。稍后重试。"
            )

        default:
            return Outcome(ok: false, headline: "HTTP \(code)", detail: snippet(body))
        }
    }

    private static func describe(_ error: URLError) -> Outcome {
        switch error.code {
        case .cannotFindHost, .dnsLookupFailed:
            return Outcome(ok: false, headline: "域名解析不了", detail: "检查 Base URL 里的域名有没有拼错。")
        case .notConnectedToInternet:
            return Outcome(ok: false, headline: "手机没有网络", detail: nil)
        case .timedOut:
            return Outcome(ok: false, headline: "连接超时", detail: "服务没有响应。如果是自部署服务,确认它在公网可达。")
        case .cannotConnectToHost:
            return Outcome(ok: false, headline: "连不上这个地址", detail: "端口不对,或者服务没在运行。")
        case .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateNotYetValid:
            return Outcome(ok: false, headline: "HTTPS 证书有问题", detail: error.localizedDescription)
        default:
            return Outcome(ok: false, headline: "网络错误", detail: error.localizedDescription)
        }
    }

    private static func snippet(_ body: String) -> String? {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(200))
    }

    // MARK: - 实际跑一次

    /// 发一个最小请求,拿到第一个事件就收工。
    ///
    /// 不带任何工具定义:这里要验的是"通不通",不是"支不支持 function calling"。
    /// 拿到第一个事件就返回,所以生成的 token 极少,成本可以忽略。
    static func run(
        config: ModelConfiguration,
        apiKey: String,
        provider: ModelProvider? = nil
    ) async -> Outcome {
        if let problem = staticProblem(baseURL: config.baseURL, modelID: config.modelID) {
            return problem
        }
        let warning = warning(baseURL: config.baseURL)

        let provider = provider ?? OpenAICompatibleProvider(config: config, apiKey: apiKey)
        let probe = ProviderMessage(role: "user", content: "ping")
        let startedAt = Date()

        do {
            for try await event in provider.stream(messages: [probe], tools: []) {
                switch event {
                case .delta, .toolCalls, .finished:
                    let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
                    let latency = "\(config.modelID) 首字响应 \(ms) ms"
                    return Outcome(
                        ok: true,
                        headline: "连接正常",
                        detail: [latency, warning].compactMap { $0 }.joined(separator: "\n\n")
                    )
                case .usage:
                    // usage 可能先于正文到达,不能据此判定成功——继续等真正的内容。
                    continue
                }
            }
            // 流正常结束却一个事件都没有。
            return describe(ModelProviderError.emptyResponse)
        } catch {
            return describe(error)
        }
    }
}
