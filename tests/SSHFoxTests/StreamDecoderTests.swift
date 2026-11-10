import XCTest
// 同一份测试也编进 macOS 测试 target(SSHFoxMacTests),在本机直接跑,不依赖模拟器。
#if os(macOS)
@testable import SSHFoxMac
#else
@testable import SSHFox
#endif

final class StreamDecoderTests: XCTestCase {
    private func data(_ json: String) -> String { "data: \(json)" }

    func testTextDeltasAreEmittedInOrder() throws {
        var decoder = OpenAIStreamDecoder()
        XCTAssertEqual(
            decoder.consume(line: data(#"{"choices":[{"delta":{"content":"你好"}}]}"#)),
            .delta("你好")
        )
        XCTAssertEqual(
            decoder.consume(line: data(#"{"choices":[{"delta":{"content":",世界"}}]}"#)),
            .delta(",世界")
        )
        XCTAssertEqual(decoder.consume(line: "data: [DONE]"), .done)

        let events = try decoder.finishEvents()
        guard case .finished = events.last else {
            return XCTFail("无工具调用时应以 finished 收尾")
        }
    }

    func testNonDataLinesAreIgnored() {
        var decoder = OpenAIStreamDecoder()
        XCTAssertEqual(decoder.consume(line: ""), .ignored)
        XCTAssertEqual(decoder.consume(line: ": keep-alive"), .ignored)
        XCTAssertEqual(decoder.consume(line: "event: message"), .ignored)
        XCTAssertEqual(decoder.consume(line: "data: 不是 JSON"), .ignored)
    }

    /// tool_calls 的 name/arguments 会被拆成多个增量,必须按 index 正确拼接。
    func testToolCallDeltasAreAggregatedByIndex() throws {
        var decoder = OpenAIStreamDecoder()
        _ = decoder.consume(line: data(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","function":{"name":"read_"}}]}}]}"#))
        _ = decoder.consume(line: data(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"file","arguments":"{\"path\":"}}]}}]}"#))
        _ = decoder.consume(line: data(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"a.txt\"}"}}]}}]}"#))

        let events = try decoder.finishEvents()
        guard case .toolCalls(let calls) = events.last, calls.count == 1 else {
            return XCTFail("应聚合出一个工具调用")
        }
        XCTAssertEqual(calls[0].id, "call_1")
        XCTAssertEqual(calls[0].function.name, "read_file")
        XCTAssertEqual(calls[0].function.arguments, #"{"path":"a.txt"}"#)
    }

    func testParallelToolCallsKeepIndexOrder() throws {
        var decoder = OpenAIStreamDecoder()
        _ = decoder.consume(line: data(#"{"choices":[{"delta":{"tool_calls":[{"index":1,"id":"b","function":{"name":"second","arguments":"{}"}}]}}]}"#))
        _ = decoder.consume(line: data(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"first","arguments":"{}"}}]}}]}"#))

        let events = try decoder.finishEvents()
        guard case .toolCalls(let calls) = events.last, calls.count == 2 else {
            return XCTFail("应有两个工具调用")
        }
        XCTAssertEqual(calls.map(\.function.name), ["first", "second"])
    }

    /// 重复出现的 usage 是累计值,不能逐条相加。
    func testRepeatedUsageIsNotAccumulated() throws {
        var decoder = OpenAIStreamDecoder()
        _ = decoder.consume(line: data(#"{"choices":[{"delta":{"content":"hi"}}],"usage":{"prompt_tokens":100,"completion_tokens":5}}"#))
        _ = decoder.consume(line: data(#"{"choices":[],"usage":{"prompt_tokens":100,"completion_tokens":12}}"#))

        let events = try decoder.finishEvents()
        guard case .usage(let prompt, let completion) = events.first else {
            return XCTFail("应发出一次 usage")
        }
        XCTAssertEqual(prompt, 100)
        XCTAssertEqual(completion, 12)
        XCTAssertEqual(events.filter { if case .usage = $0 { return true } else { return false } }.count, 1)
    }

    /// 收尾 chunk 完全没有 choices 字段时,usage 仍要能解析出来。
    func testUsageOnlyChunkWithoutChoicesField() throws {
        var decoder = OpenAIStreamDecoder()
        _ = decoder.consume(line: data(#"{"choices":[{"delta":{"content":"hi"}}]}"#))
        _ = decoder.consume(line: data(#"{"usage":{"prompt_tokens":7,"completion_tokens":3}}"#))

        let events = try decoder.finishEvents()
        guard case .usage(let prompt, _) = events.first else {
            return XCTFail("没有 choices 字段的 usage chunk 也应被解析")
        }
        XCTAssertEqual(prompt, 7)
    }

    func testEmptyStreamThrows() {
        let decoder = OpenAIStreamDecoder()
        XCTAssertThrowsError(try decoder.finishEvents())
    }
}
