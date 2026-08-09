import Foundation

/// OpenAI-compatible /chat/completions 流式实现(DeepSeek 等)。
/// 处理 SSE 流与 tool_calls 增量拼接。
/// 注意:不要假设所有 OpenAI-compatible API 完全一致,差异点集中在这里处理。
final class OpenAICompatibleProvider: ModelProvider, @unchecked Sendable {
    private let config: ModelConfiguration
    private let apiKey: String

    init(config: ModelConfiguration, apiKey: String) {
        self.config = config
        self.apiKey = apiKey
    }

    func stream(
        messages: [ProviderMessage],
        tools: [[String: Any]]
    ) -> AsyncThrowingStream<ModelEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.streamInternal(
                        messages: messages, tools: tools, continuation: continuation
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func streamInternal(
        messages: [ProviderMessage],
        tools: [[String: Any]],
        continuation: AsyncThrowingStream<ModelEvent, Error>.Continuation
    ) async throws {
        let base = config.baseURL.hasSuffix("/") ? String(config.baseURL.dropLast()) : config.baseURL
        guard let url = URL(string: base + "/chat/completions") else {
            throw ModelProviderError.badURL(config.baseURL)
        }

        var body: [String: Any] = [
            "model": config.modelID,
            "stream": true,
            // 让流式响应在结尾带 usage(DeepSeek/OpenAI 均支持;
            // 个别兼容服务不认识该字段时通常会忽略而不是报错)。
            "stream_options": ["include_usage": true],
            "messages": messages.map { $0.asRequestDictionary },
        ]
        if !tools.isEmpty {
            body["tools"] = tools.map { ["type": "function", "function": $0] as [String: Any] }
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 300
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            var errorBody = ""
            for try await line in bytes.lines {
                errorBody += line
                if errorBody.count > 2000 { break }
            }
            throw ModelProviderError.httpError(http.statusCode, errorBody)
        }

        var decoder = OpenAIStreamDecoder()
        streamLoop: for try await line in bytes.lines {
            try Task.checkCancellation()
            switch decoder.consume(line: line) {
            case .ignored:
                continue
            case .delta(let text):
                continuation.yield(.delta(text))
            case .done:
                break streamLoop
            }
        }

        for event in try decoder.finishEvents() {
            continuation.yield(event)
        }
    }
}

// MARK: - SSE 解码(纯逻辑,便于单元测试)

/// 把 OpenAI-compatible 的 SSE 行流解码成 ModelEvent。
/// 完全不碰网络,单元测试可以直接喂字符串。
struct OpenAIStreamDecoder {
    enum Consumed: Equatable {
        case ignored
        case delta(String)
        case done
    }

    /// 显式声明:结构体存在 private 属性时,合成的 memberwise init 也是 private,
    /// 单元测试(另一个 module)就构造不出来了。
    init() {}

    private var pendingCalls: [Int: (id: String, name: String, arguments: String)] = [:]
    private var sawAnything = false
    /// usage 只记录不立即发出:部分兼容服务会在多个 chunk 里重复带 usage(累计值),
    /// 逐条累加会让任务页的 token 统计虚高。这里只保留最后一次,收尾时发一次。
    private var latestUsage: (prompt: Int, completion: Int)?

    mutating func consume(line: String) -> Consumed {
        guard line.hasPrefix("data:") else { return .ignored }
        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return .done }
        guard let data = payload.data(using: .utf8),
              let chunk = try? JSONDecoder().decode(StreamChunk.self, from: data)
        else { return .ignored }

        if let usage = chunk.usage {
            latestUsage = (
                prompt: usage.promptTokens ?? 0,
                completion: usage.completionTokens ?? 0
            )
        }

        guard let choice = chunk.choices?.first else { return .ignored }
        sawAnything = true

        if let calls = choice.delta?.toolCalls {
            for delta in calls {
                var entry = pendingCalls[delta.index] ?? (id: "", name: "", arguments: "")
                if let id = delta.id { entry.id = id }
                if let name = delta.function?.name { entry.name += name }
                if let args = delta.function?.arguments { entry.arguments += args }
                pendingCalls[delta.index] = entry
            }
        }

        if let text = choice.delta?.content, !text.isEmpty {
            return .delta(text)
        }
        return .ignored
    }

    /// 流结束后的收尾事件:usage → toolCalls 或 finished。
    func finishEvents() throws -> [ModelEvent] {
        var events: [ModelEvent] = []
        if let latestUsage {
            events.append(.usage(prompt: latestUsage.prompt, completion: latestUsage.completion))
        }

        if !pendingCalls.isEmpty {
            let calls = pendingCalls.sorted { $0.key < $1.key }.map { _, entry in
                ToolCallPayload(
                    id: entry.id.isEmpty ? UUID().uuidString : entry.id,
                    function: FunctionCallPayload(name: entry.name, arguments: entry.arguments)
                )
            }
            events.append(.toolCalls(calls))
        } else if sawAnything {
            events.append(.finished)
        } else {
            throw ModelProviderError.emptyResponse
        }
        return events
    }
}

// MARK: - SSE chunk 解码

struct StreamChunk: Decodable {
    /// 可选:带 usage 的收尾 chunk 在部分兼容服务里完全不含 choices 字段,
    /// 声明成非可选会让整条 chunk 解码失败,usage 就丢了。
    let choices: [Choice]?
    let usage: Usage?

    struct Usage: Decodable {
        let promptTokens: Int?
        let completionTokens: Int?

        enum CodingKeys: String, CodingKey {
            case promptTokens = "prompt_tokens"
            case completionTokens = "completion_tokens"
        }
    }

    struct Choice: Decodable {
        let delta: Delta?
        let finishReason: String?

        enum CodingKeys: String, CodingKey {
            case delta
            case finishReason = "finish_reason"
        }
    }

    struct Delta: Decodable {
        let content: String?
        let toolCalls: [ToolCallDelta]?

        enum CodingKeys: String, CodingKey {
            case content
            case toolCalls = "tool_calls"
        }
    }

    struct ToolCallDelta: Decodable {
        let index: Int
        let id: String?
        let function: FnDelta?

        struct FnDelta: Decodable {
            let name: String?
            let arguments: String?
        }
    }
}
