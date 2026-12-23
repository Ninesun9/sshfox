import Foundation
import Combine

/// 一条备忘。`hostID == nil` 是全局备忘,否则挂在那台服务器下。
///
/// 新增字段一律 Optional 或带默认值(同 iOS 硬约束 2),老文件才能继续解码。
struct Memo: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var hostID: UUID?
    var title: String
    var body: String = ""
    var pinned: Bool = false
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let firstLine = body.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
        return firstLine.isEmpty ? "无标题" : firstLine
    }
}

/// 备忘录:只存在本机(`memos.json`),不同步、不进任何模型上下文。
@MainActor
final class MemoStore: ObservableObject {
    @Published private(set) var memos: [Memo] = []
    @Published private(set) var storageWarning: String?

    private static let filename = "memos.json"
    private var saveBlocked = false

    init() {
        switch JSONStore.loadResult([Memo].self, from: Self.filename) {
        case .value(let list): memos = list
        case .missing: memos = []
        case .corrupted(let backup):
            // 解码失败绝不当成"没有数据",否则下一次保存会把用户的备忘整体覆盖。
            saveBlocked = true
            storageWarning = backup == nil
                ? "备忘录无法读取，原件已禁止覆盖。"
                : "备忘录原件已隔离，本次运行中的修改不会保存。"
        }
    }

    /// 某个范围(全局 / 某台主机)下的备忘,置顶在前,其余按修改时间倒序。
    func memos(hostID: UUID?) -> [Memo] {
        memos.filter { $0.hostID == hostID }.sorted(by: Self.order)
    }

    func search(_ query: String) -> [Memo] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return memos.sorted(by: Self.order) }
        return memos.filter {
            $0.title.localizedCaseInsensitiveContains(q) || $0.body.localizedCaseInsensitiveContains(q)
        }
        .sorted(by: Self.order)
    }

    @discardableResult
    func create(hostID: UUID?) -> Memo {
        let memo = Memo(hostID: hostID, title: "")
        memos.append(memo)
        save()
        return memo
    }

    func update(_ memo: Memo) {
        guard let index = memos.firstIndex(where: { $0.id == memo.id }) else { return }
        var updated = memo
        if updated.title != memos[index].title || updated.body != memos[index].body {
            updated.updatedAt = Date()
        }
        memos[index] = updated
        save()
    }

    func delete(_ id: UUID) {
        memos.removeAll { $0.id == id }
        save()
    }

    /// 主机被删除后,它的备忘转成全局的,而不是跟着消失——备忘里常记着
    /// 这台机器的账号、端口、坑,删主机的人未必想连这些一起丢。
    func detachMemos(fromMissingHosts existing: Set<UUID>) {
        var changed = false
        for index in memos.indices {
            if let hostID = memos[index].hostID, !existing.contains(hostID) {
                memos[index].hostID = nil
                changed = true
            }
        }
        if changed { save() }
    }

    nonisolated static func order(_ a: Memo, _ b: Memo) -> Bool {
        if a.pinned != b.pinned { return a.pinned }
        return a.updatedAt > b.updatedAt
    }

    private func save() {
        guard !saveBlocked else { return }
        storageWarning = JSONStore.save(memos, to: Self.filename)
            ? nil : "备忘录保存失败，请检查磁盘空间和目录权限。"
    }
}
