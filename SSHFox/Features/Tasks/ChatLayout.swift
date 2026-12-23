import Foundation

/// 把一份转录规划成"日期分隔线 + 分组好的消息"序列,供聊天页渲染。
///
/// 纯逻辑,不碰 SwiftUI——输入一份消息数组,输出确定性的渲染计划,方便单测。
enum ChatLayout {
    struct Item: Identifiable, Equatable {
        enum Kind: Equatable {
            case dayDivider(Date)
            case message(ProviderMessage, isFirstInGroup: Bool, isLastInGroup: Bool)
        }
        let id: String
        let kind: Kind
    }

    /// 分组规则:`user` 与"AI 的一轮"(assistant 文字回复 + 期间的工具调用/结果)各算一桶,
    /// 连续同桶的消息分到一组。中间夹着的 `ToolResultCard`/`ApprovalCard`(role == "tool")
    /// 不打断分组——它们本来就是同一次 AI 行动的一部分,不该在中途重新露出头像。
    /// 头像与气泡的"尖角"只在组的第一条露出。
    ///
    /// 日期分隔线只依据消息自带的 `createdAt`——为 `nil` 时(这个字段加入之前存的老转录)
    /// 不判断、不编造一个假时间。跨过分隔线之后的第一条消息强制视为新组的开始(哪怕和
    /// 上一条同一发送者),因为分隔线本身已经在视觉上断开了;为了实现简单,这里不去反过来
    /// 修正"分隔线前一条"的尾部圆角——两条消息恰好横跨午夜连发的情况极其少见,这点不精确
    /// 可以接受。
    static func plan(for messages: [ProviderMessage]) -> [Item] {
        var items: [Item] = []
        var lastBucket: String?
        var lastDay: Date?
        let calendar = Calendar.current

        func bucket(_ message: ProviderMessage) -> String {
            message.role == "user" ? "user" : "ai"
        }

        for (index, message) in messages.enumerated() {
            let currentBucket = bucket(message)

            var startsNewDay = false
            if let created = message.createdAt {
                let day = calendar.startOfDay(for: created)
                if lastDay == nil || day != lastDay {
                    items.append(Item(id: "day-\(message.uid.uuidString)", kind: .dayDivider(created)))
                    lastDay = day
                    startsNewDay = true
                }
            }

            let isFirst = startsNewDay || currentBucket != lastBucket
            lastBucket = currentBucket

            let nextBucket = index + 1 < messages.count ? bucket(messages[index + 1]) : nil
            let isLast = nextBucket != currentBucket

            items.append(Item(
                id: message.uid.uuidString,
                kind: .message(message, isFirstInGroup: isFirst, isLastInGroup: isLast)
            ))
        }
        return items
    }

    /// 给任务列表用的一行预览,取转录里最后一条有实质内容的消息——
    /// 微信/Telegram 那种"会话列表"里每行下面那句摘要。
    static func lastMessagePreview(_ messages: [ProviderMessage]) -> String? {
        guard let last = messages.last(where: { $0.role != "system" }) else { return nil }
        switch last.role {
        case "user":
            let text = last.content?.collapsedToOneLine() ?? ""
            return text.isEmpty ? nil : text
        case "assistant":
            let text = last.content?.collapsedToOneLine() ?? ""
            // 空文本要么是纯工具调用、没有文字回复的一轮,要么是流式还没写完就被读取——
            // 两种都不该显示一行空白。
            return text.isEmpty ? "AI 正在处理…" : text
        case "tool":
            if (last.content ?? "").hasPrefix("用户拒绝") {
                return "已拒绝:\(last.toolName ?? "操作")"
            }
            return "已执行:\(last.toolName ?? "工具")"
        default:
            return nil
        }
    }
}

private extension String {
    /// 折叠多行/多空格成单行——原文可能是一大段命令输出,列表预览只需要一眼扫过去。
    func collapsedToOneLine() -> String {
        split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
}

/// 每个对话独立缓冲，最多每 50 毫秒发布一次，避免逐字重绘。
@MainActor
final class ChatStreamBuffer {
    private var pendingDelta = ""
    private var timer: Task<Void, Never>?
    private let publish: (String) -> Void

    init(publish: @escaping (String) -> Void) {
        self.publish = publish
    }

    func append(_ chunk: String) {
        pendingDelta += chunk
        guard timer == nil else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(50)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.timer = nil
            self?.flushPendingDelta()
        }
    }

    /// 停止或结束时立即交付尾段。先清空，避免发布回调中追加的文字被覆盖。
    func flushPendingDelta() {
        let delta = pendingDelta
        discard()
        if !delta.isEmpty { publish(delta) }
    }

    /// 完整消息已进入转录时，丢弃尚未展示的重复片段。
    func discard() {
        timer?.cancel()
        timer = nil
        pendingDelta = ""
    }
}
