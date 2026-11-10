import Foundation
import Combine

/// 一个标签页:一棵分屏树 + 当前聚焦的窗格。
struct TerminalTab: Identifiable, Equatable {
    let id: UUID
    var layout: PaneNode
    var focusedPaneID: UUID
}

/// 一个窗口里的全部标签页与窗格。每个窗口各有一个(`@StateObject`)。
///
/// 窗格对象(含终端视图与进程)只在这里按 id 持有;标签页和分屏树里存的都是 id。
@MainActor
final class TerminalWorkspace: ObservableObject {
    @Published private(set) var tabs: [TerminalTab] = []
    @Published var selectedTabID: UUID?
    @Published private(set) var panes: [UUID: TerminalPane] = [:]

    let hosts: HostStore
    /// 字号对整个 App 生效,存 UserDefaults。
    @Published var fontSize: Double {
        didSet {
            fontSize = TerminalTheme.clampFontSize(fontSize)
            UserDefaults.standard.set(fontSize, forKey: Self.fontSizeKey)
            for pane in panes.values { pane.applyFontSize(fontSize) }
        }
    }
    private static let fontSizeKey = "sshfoxmac.terminalFontSize"

    init(hosts: HostStore) {
        self.hosts = hosts
        let stored = UserDefaults.standard.double(forKey: Self.fontSizeKey)
        fontSize = stored > 0 ? TerminalTheme.clampFontSize(stored) : TerminalTheme.defaultFontSize
    }

    var selectedTab: TerminalTab? {
        tabs.first { $0.id == selectedTabID }
    }

    var focusedPane: TerminalPane? {
        selectedTab.flatMap { panes[$0.focusedPaneID] }
    }

    func title(of tab: TerminalTab) -> String {
        guard let pane = panes[tab.focusedPaneID] else { return "终端" }
        let count = tab.layout.leaves.count
        return count > 1 ? "\(pane.displayTitle) (\(count))" : pane.displayTitle
    }

    // MARK: - 打开

    func openLocalTab() {
        openTab(with: makePane(.local))
    }

    /// 在新标签页打开一台服务器。同一台主机已开着的窗格不受影响,新窗格接到下一个空闲的 tmux 会话。
    func openSSHTab(hostID: UUID) {
        openTab(with: makePane(sshKind(for: hostID)))
    }

    /// 把当前窗格一分为二。`kind` 为 nil 时新窗格与当前窗格同类(同一台主机或本机)。
    func splitFocused(_ axis: SplitAxis, kind: TerminalPane.Kind? = nil) {
        let index = selectedIndex
        let current = index.flatMap { panes[tabs[$0].focusedPaneID] }
        // 传进来的 SSH 槽位不作数,一律按当前占用情况重新分配。
        let resolvedKind: TerminalPane.Kind
        switch kind ?? current?.kind ?? .local {
        case .local: resolvedKind = .local
        case .ssh(let hostID, _): resolvedKind = sshKind(for: hostID)
        }
        guard let index else {
            // 还没有任何标签页时,「分屏」等同于新开一个。
            openTab(with: makePane(resolvedKind))
            return
        }
        let pane = makePane(resolvedKind)
        tabs[index].layout = tabs[index].layout.splitting(
            tabs[index].focusedPaneID, axis: axis, newPane: pane.id
        )
        tabs[index].focusedPaneID = pane.id
        pane.start()
        pane.requestFocus()
    }

    // MARK: - 关闭

    /// 关闭当前窗格;它是标签页里最后一个时连标签页一起关。
    /// - Returns: 是否关掉了什么。没有任何标签页时返回 false,由调用方决定是否关窗口。
    @discardableResult
    func closeFocusedPane() -> Bool {
        guard let tab = selectedTab else { return false }
        closePane(tab.focusedPaneID)
        return true
    }

    func closePane(_ paneID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.layout.contains(paneID) }) else { return }
        panes.removeValue(forKey: paneID)?.close()

        if let remaining = tabs[index].layout.removing(paneID) {
            tabs[index].layout = remaining
            if tabs[index].focusedPaneID == paneID, let next = remaining.leaves.first {
                tabs[index].focusedPaneID = next
                panes[next]?.requestFocus()
            }
        } else {
            removeTab(at: index)
        }
    }

    func closeTab(_ tabID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        for paneID in tabs[index].layout.leaves {
            panes.removeValue(forKey: paneID)?.close()
        }
        removeTab(at: index)
    }

    /// 窗口关闭时调用:结束全部 shell、断开全部连接。
    func closeAll() {
        for pane in panes.values { pane.close() }
        panes.removeAll()
        tabs.removeAll()
        selectedTabID = nil
    }

    // MARK: - 选择与焦点

    func select(tabID: UUID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        selectedTabID = tabID
        panes[tab.focusedPaneID]?.requestFocus()
    }

    func selectTab(number: Int) {
        guard tabs.indices.contains(number - 1) else { return }
        select(tabID: tabs[number - 1].id)
    }

    func selectAdjacentTab(_ offset: Int) {
        guard let index = selectedIndex, !tabs.isEmpty else { return }
        let next = (index + offset + tabs.count) % tabs.count
        select(tabID: tabs[next].id)
    }

    func setRatio(_ ratio: Double, splitID: UUID, inTab tabID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        tabs[index].layout = tabs[index].layout.settingRatio(ratio, forSplit: splitID)
    }

    // MARK: - 内部

    private var selectedIndex: Int? {
        tabs.firstIndex { $0.id == selectedTabID }
    }

    private func openTab(with pane: TerminalPane) {
        let tab = TerminalTab(id: UUID(), layout: .leaf(pane.id), focusedPaneID: pane.id)
        // 新标签页插在当前标签页右边,和浏览器、Terminal.app 的习惯一致。
        if let index = selectedIndex {
            tabs.insert(tab, at: index + 1)
        } else {
            tabs.append(tab)
        }
        selectedTabID = tab.id
        pane.start()
        pane.requestFocus()
    }

    private func removeTab(at index: Int) {
        let removedID = tabs[index].id
        tabs.remove(at: index)
        guard selectedTabID == removedID else { return }
        if tabs.isEmpty {
            selectedTabID = nil
        } else {
            select(tabID: tabs[min(index, tabs.count - 1)].id)
        }
    }

    /// 为这台主机挑一个空闲的 tmux 槽位,见 `TmuxNaming`。
    private func sshKind(for hostID: UUID) -> TerminalPane.Kind {
        let used = Set(panes.values.compactMap { pane -> Int? in
            if case .ssh(let id, let slot) = pane.kind, id == hostID { return slot }
            return nil
        })
        return .ssh(hostID: hostID, slot: TmuxNaming.nextFreeSlot(used: used))
    }

    private func makePane(_ kind: TerminalPane.Kind) -> TerminalPane {
        let pane: TerminalPane
        switch kind {
        case .local:
            pane = TerminalPane(kind: kind, baseTitle: "本机", session: LocalShellSession(fontSize: fontSize))
        case .ssh(let hostID, let slot):
            let name = hosts.host(id: hostID)?.name ?? "服务器"
            let session = SSHTerminalSession(
                hostID: hostID,
                tmuxSession: TmuxNaming.sessionName(slot: slot),
                hosts: hosts,
                fontSize: fontSize
            )
            pane = TerminalPane(kind: kind, baseTitle: slot > 1 ? "\(name) #\(slot)" : name, session: session)
        }
        pane.onFocused = { [weak self] id in self?.paneDidFocus(id) }
        panes[pane.id] = pane
        return pane
    }

    private func paneDidFocus(_ paneID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.layout.contains(paneID) }),
              tabs[index].focusedPaneID != paneID
        else { return }
        tabs[index].focusedPaneID = paneID
    }
}
