import Foundation

/// 分屏方向。
enum SplitAxis: String, Codable {
    /// 左右并排(分割线竖着)。
    case horizontal
    /// 上下堆叠(分割线横着)。
    case vertical
}

/// 一个标签页里的分屏布局:二叉树,叶子是终端窗格的 id。
///
/// ## 为什么是值类型、只存 id
///
/// 布局只描述「谁在哪」,窗格本身(终端视图、进程、SSH 连接)由 `TerminalWorkspace`
/// 按 id 持有。这样布局可以随意复制、比较、单测,改布局也不会误把一个正在跑的
/// 进程连带复制或销毁——和 iOS 端「导航路由只存 id」是同一个道理。
///
/// 用二叉树而不是 N 叉:每次分屏都只是把一个叶子变成「旧叶子 + 新叶子」,
/// 关闭时把兄弟节点提上来顶替父节点,两种操作都是局部的,不需要重排同级的比例。
indirect enum PaneNode: Equatable {
    case leaf(UUID)
    case split(id: UUID, axis: SplitAxis, ratio: Double, first: PaneNode, second: PaneNode)

    /// 比例的合法范围。拖到太边上会让一侧窄到看不见,也拖不回来。
    static let ratioRange: ClosedRange<Double> = 0.12...0.88

    /// 按从左到右、从上到下的顺序列出所有窗格。
    var leaves: [UUID] {
        switch self {
        case .leaf(let id):
            return [id]
        case .split(_, _, _, let first, let second):
            return first.leaves + second.leaves
        }
    }

    func contains(_ paneID: UUID) -> Bool {
        leaves.contains(paneID)
    }

    /// 把 `target` 窗格一分为二,新窗格放在右边/下边,两边各占一半。
    /// `target` 不在树里时原样返回。
    func splitting(_ target: UUID, axis: SplitAxis, newPane: UUID, splitID: UUID = UUID()) -> PaneNode {
        switch self {
        case .leaf(let id):
            guard id == target else { return self }
            return .split(id: splitID, axis: axis, ratio: 0.5, first: .leaf(id), second: .leaf(newPane))
        case .split(let id, let axis0, let ratio, let first, let second):
            return .split(
                id: id, axis: axis0, ratio: ratio,
                first: first.splitting(target, axis: axis, newPane: newPane, splitID: splitID),
                second: second.splitting(target, axis: axis, newPane: newPane, splitID: splitID)
            )
        }
    }

    /// 移除一个窗格,兄弟节点顶替父节点的位置。
    /// - Returns: 移除后的树;最后一个窗格也被移除时返回 nil(标签页该关了)。
    func removing(_ target: UUID) -> PaneNode? {
        switch self {
        case .leaf(let id):
            return id == target ? nil : self
        case .split(let id, let axis, let ratio, let first, let second):
            let newFirst = first.removing(target)
            let newSecond = second.removing(target)
            switch (newFirst, newSecond) {
            case (nil, nil): return nil
            case (let only?, nil), (nil, let only?): return only
            case (let a?, let b?):
                return .split(id: id, axis: axis, ratio: ratio, first: a, second: b)
            }
        }
    }

    /// 修改某个分割的比例(拖动分割线时调用),自动夹到 `ratioRange`。
    func settingRatio(_ ratio: Double, forSplit splitID: UUID) -> PaneNode {
        switch self {
        case .leaf:
            return self
        case .split(let id, let axis, let oldRatio, let first, let second):
            if id == splitID {
                let clamped = min(max(ratio, Self.ratioRange.lowerBound), Self.ratioRange.upperBound)
                return .split(id: id, axis: axis, ratio: clamped, first: first, second: second)
            }
            return .split(
                id: id, axis: axis, ratio: oldRatio,
                first: first.settingRatio(ratio, forSplit: splitID),
                second: second.settingRatio(ratio, forSplit: splitID)
            )
        }
    }
}

/// SSH 窗格用的 tmux 会话名。
///
/// ## 规则
///
/// 每台主机按「槽位」编号:同一台主机同时开着的第 1 个 SSH 窗格用 `sshfox-mac-1`,
/// 第 2 个用 `sshfox-mac-2`……新开窗格取**当前没被占用的最小编号**。
///
/// 这样做同时满足两件事:
/// - **同时开的多个窗格互不干扰**。如果都接到同一个会话,两个窗格会显示同一屏内容,
///   在一个里打字另一个跟着动——那是镜像,不是多终端。
/// - **名字稳定,可以接回去**。关掉 App 再打开、点同一台主机,拿到的还是槽位 1,
///   于是接回上次那个会话,里面跑着的构建还在(这正是 iOS 端 `TerminalSession` 要的效果)。
///   如果用随机名字,每开一次都新建一个会话,旧的永远在服务器上空转、再也找不回来。
///
/// 与 iPhone 端的 `sshfox-main` / `sshfox-ws-*` 刻意分开:tmux 在多个客户端同时 attach
/// 时会把窗口缩到最小的那个,Mac 上的大窗口会被手机屏幕尺寸拖小。
enum TmuxNaming {
    static let prefix = "sshfox-mac-"

    static func sessionName(slot: Int) -> String {
        prefix + String(slot)
    }

    /// 取不在 `used` 里的最小正整数。
    static func nextFreeSlot(used: Set<Int>) -> Int {
        var slot = 1
        while used.contains(slot) { slot += 1 }
        return slot
    }
}
