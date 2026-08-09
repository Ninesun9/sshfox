import Foundation

/// 模型流式事件。
enum ModelEvent: Sendable {
    case delta(String)                       // 增量正文
    case toolCalls([ToolCallPayload])        // 模型请求调用工具(一轮结束)
    case usage(prompt: Int, completion: Int) // 本次请求的 token 用量
    case finished                            // 正常结束(无工具调用)
}

enum ModelProviderError: LocalizedError {
    case badURL(String)
    case httpError(Int, String)
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .badURL(let url):
            return "模型 Base URL 无效:\(url)"
        case .httpError(let code, let body):
            return "模型 API 返回错误(HTTP \(code)):\(body.prefix(300))"
        case .emptyResponse:
            return "模型没有返回任何内容。"
        }
    }
}

/// 统一的模型接口。V0.1 只有 OpenAICompatibleProvider 一个实现。
protocol ModelProvider: Sendable {
    func stream(
        messages: [ProviderMessage],
        tools: [[String: Any]]
    ) -> AsyncThrowingStream<ModelEvent, Error>
}
