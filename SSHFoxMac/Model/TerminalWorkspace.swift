import Foundation
import Combine

/// 一个标签页:一棵分屏树 + 当前聚焦的窗格。
struct TerminalTab: Identifiable, Equatable {
    let id: UUID
    var layout: PaneNode
    var focusedPaneID: UUID
    /// 用户给标签页起的名字。nil 时标签跟随当前窗格的标题(终端 OSC 标题 / 任务名)。
    /// 每个标签页各自一份,不随窗格切换、也不写回主机名——同一台服务器开三个标签,
    /// 正需要分别叫「日志」「部署」「数据库」。
    var customTitle: String? = nil
}

/// 一个窗口里的全部标签页与窗格。每个窗口各有一个(`@StateObject`)。
///
/// 窗格有两种:终端(`TerminalPane`,持有终端视图与进程/连接)和 AI 任务对话(只记 taskID,
/// 对话页本身是与 iPhone 共享的 `TaskChatView`)。标签页和分屏树里存的都只是窗格 id,
/// 两种窗格可以在同一个标签页里左右分屏。
@MainActor
final class TerminalWorkspace: ObservableObject {
    @Published private(set) var tabs: [TerminalTab] = []
    @Published var selectedTabID: UUID?
    /// 正在内联重命名的标签页。菜单命令、右键菜单、双击标签都只是把它设上,编辑框由标签自己画。
    @Published var renamingTabID: UUID?
    @Published private(set) var panes: [UUID: TerminalPane] = [:]
    /// 任务窗格:窗格 id → 任务 id。
    @Published private(set) var taskPanes: [UUID: UUID] = [:]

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

    /// 当前聚焦的**终端**窗格。聚焦的是任务窗格时为 nil。
    var focusedPane: TerminalPane? {
        selectedTab.flatMap { panes[$0.focusedPaneID] }
    }

    /// 最近一次获得焦点的终端窗格。剪贴板 / 片段「粘贴到终端」用它:
    /// 用户点了右侧面板里的按钮,键盘焦点已经离开终端,但他想粘贴的显然还是刚才那个。
    var pasteTarget: TerminalPane? {
        if let focused = focusedPane, focused.status == .running { return focused }
        guard let tab = selectedTab else { return nil }
        return tab.layout.leaves.compactMap { panes[$0] }.first { $0.status == .running }
    }

    // MARK: - 打开终端

    func openLocalTab() {
        openTab(with: makePane(.local).id)
    }

    /// 在新标签页打开一台服务器。同一台主机已开着的窗格不受影响,新窗格接到下一个空闲的 tmux 会话。
    func openSSHTab(hostID: UUID) {
        openTab(with: makePane(sshKind(for: hostID)).id)
    }

    /// 打开某个工作区的终端(AI 任务页里的「打开终端」)。已经开着就直接切过去,
    /// 不再开第二个——它们会接到同一个 tmux 会话,两个窗格显示同一屏只会让人困惑。
    func openWorkspaceTerminal(hostID: UUID, workspaceID: UUID) {
        let kind = TerminalPane.Kind.workspace(hostID: hostID, workspaceID: workspaceID)
        if let existing = panes.values.first(where: { $0.kind == kind }) {
            focus(paneID: existing.id)
            return
        }
        openTab(with: makePane(kind).id)
    }

    /// 接上服务器上一个已有的 tmux 会话(「运行中」看板)。已经开着就切过去。
    func openTmuxSession(hostID: UUID, session: String) {
        let kind = TerminalPane.Kind.tmux(hostID: hostID, session: session)
        if let existing = panes.values.first(where: { $0.kind == kind }) {
            focus(paneID: existing.id)
            return
        }
        openTab(with: makePane(kind).id)
    }

    /// 打开总管 / 「运行中」看板。它们借用任务窗格的机制(固定 id),同样只开一份。
    func openCoordinator() { openTask(CoordinatorState.id) }
    func openRunBoard() { openTask(RunBoard.paneID) }

    /// 把当前窗格一分为二。`kind` 为 nil 时新窗格与当前窗格同类(同一台主机或本机)。
    func splitFocused(_ axis: SplitAxis, kind: TerminalPane.Kind? = nil) {
        // 传进来的 SSH 槽位不作数,一律按当前占用情况重新分配;
        // 从工作区终端或任务窗格分屏,得到的是这台主机的普通 SSH 终端 / 本机终端。
        let base = kind ?? focusedPane?.kind ?? .local
        let resolved: TerminalPane.Kind
        switch base {
        case .local: resolved = .local
        case .ssh(let hostID, _), .workspace(let hostID, _), .tmux(let hostID, _): resolved = sshKind(for: hostID)
        }
        insertSplit(paneID: makePane(resolved).id, axis: axis)
    }

    /// 侧边栏单击:这台主机(或本机)已有窗格就切过去,没有才新开。
    /// 想再开一个用右键「在新标签页打开」——单击就开新标签的话,点两下就是两个重复会话。
    func focusOrOpenLocal() {
        if let pane = firstPane(where: { $0.kind == .local }) {
            focus(paneID: pane.id)
        } else {
            openLocalTab()
        }
    }

    func focusOrOpenSSH(hostID: UUID) {
        if hostID == SSHHost.localID { return focusOrOpenLocal() }
        if let pane = firstPane(where: {
            if case .ssh(let id, _) = $0.kind { return id == hostID }
            return false
        }) {
            focus(paneID: pane.id)
        } else {
            openSSHTab(hostID: hostID)
        }
    }

    /// 按标签页顺序找第一个满足条件的终端窗格(字典顺序不稳定,不能直接用 `panes.values.first`)。
    private func firstPane(where predicate: (TerminalPane) -> Bool) -> TerminalPane? {
        // 当前标签页优先,其次按标签顺序。
        let ordered = (selectedTab.map { [$0] } ?? []) + tabs
        for tab in ordered {
            for id in tab.layout.leaves {
                if let pane = panes[id], predicate(pane) { return pane }
            }
        }
        return nil
    }

    // MARK: - 打开任务

    /// 打开一个 AI 任务。已经开着就切过去:同一个任务开两份对话页会各建一个 runtime,
    /// 两边同时往同一份转录里写。
    func openTask(_ taskID: UUID, splitting axis: SplitAxis? = nil) {
        if let existing = taskPanes.first(where: { $0.value == taskID })?.key {
            focus(paneID: existing)
            return
        }
        let paneID = UUID()
        taskPanes[paneID] = taskID
        if let axis {
            insertSplit(paneID: paneID, axis: axis)
        } else {
            openTab(with: paneID)
        }
    }

    /// 任务被删掉后,关掉显示它的窗格。
    func closeTaskPanes(taskID: UUID) {
        for (paneID, id) in taskPanes where id == taskID {
            closePane(paneID)
        }
    }

    func taskID(ofPane paneID: UUID) -> UUID? {
        taskPanes[paneID]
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
        disposePane(paneID)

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
            disposePane(paneID)
        }
        removeTab(at: index)
    }

    /// 重命名标签页。空白名字等于恢复默认(跟随窗格标题)。
    func renameTab(_ tabID: UUID, to title: String?) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        tabs[index].customTitle = trimmed.isEmpty ? nil : trimmed
        if renamingTabID == tabID { renamingTabID = nil }
    }

    func closeOtherTabs(keeping tabID: UUID) {
        for tab in tabs where tab.id != tabID {
            closeTab(tab.id)
        }
    }

    /// 窗口关闭时调用:结束全部 shell、断开全部连接。
    func closeAll() {
        for pane in panes.values { pane.close() }
        panes.removeAll()
        taskPanes.removeAll()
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

    /// 窗格获得焦点(终端拿到键盘焦点,或点了任务窗格)。
    func paneDidFocus(_ paneID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.layout.contains(paneID) }),
              tabs[index].focusedPaneID != paneID
        else { return }
        tabs[index].focusedPaneID = paneID
    }

    // MARK: - 内部

    private var selectedIndex: Int? {
        tabs.firstIndex { $0.id == selectedTabID }
    }

    private func focus(paneID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.layout.contains(paneID) }) else { return }
        tabs[index].focusedPaneID = paneID
        select(tabID: tabs[index].id)
    }

    private func openTab(with paneID: UUID) {
        let tab = TerminalTab(id: UUID(), layout: .leaf(paneID), focusedPaneID: paneID)
        // 新标签页插在当前标签页右边,和浏览器、Terminal.app 的习惯一致。
        if let index = selectedIndex {
            tabs.insert(tab, at: index + 1)
        } else {
            tabs.append(tab)
        }
        selectedTabID = tab.id
        startIfTerminal(paneID)
    }

    private func insertSplit(paneID: UUID, axis: SplitAxis) {
        guard let index = selectedIndex else {
            // 还没有任何标签页时,「分屏」等同于新开一个。
            openTab(with: paneID)
            return
        }
        tabs[index].layout = tabs[index].layout.splitting(
            tabs[index].focusedPaneID, axis: axis, newPane: paneID
        )
        tabs[index].focusedPaneID = paneID
        startIfTerminal(paneID)
    }

    private func startIfTerminal(_ paneID: UUID) {
        guard let pane = panes[paneID] else { return }
        pane.start()
        pane.requestFocus()
    }

    private func disposePane(_ paneID: UUID) {
        panes.removeValue(forKey: paneID)?.close()
        // 任务窗格:视图离开层级时 `TaskChatView.onDisappear` 释放对控制器的挂接,
        // 任务若还在跑由 `TaskRunHub` 继续托管(侧边栏可见状态),这里只删记录。
        taskPanes.removeValue(forKey: paneID)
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

    /// 这台主机上、此刻正开在本窗口某个窗格里的 tmux 会话名。
    /// 侧边栏的运行列表据此把「我自己开着的终端」藏起来——那不是「在跑的东西」,是用户眼前的窗格。
    func openTmuxSessionNames(hostID: UUID) -> Set<String> {
        Set(panes.values.compactMap { pane -> String? in
            switch pane.kind {
            case .ssh(let id, let slot) where id == hostID: return TmuxNaming.sessionName(slot: slot)
            case .workspace(let id, let workspaceID) where id == hostID: return TerminalSession.name(workspaceID: workspaceID)
            case .tmux(let id, let session) where id == hostID: return session
            default: return nil
            }
        })
    }

    /// 为这台主机挑一个空闲的 tmux 槽位,见 `TmuxNaming`。
    private func sshKind(for hostID: UUID) -> TerminalPane.Kind {
        // 本机工作区和 tmux 窗格分屏时直接启动本地 shell。
        guard hostID != SSHHost.localID else { return .local }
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
        case .workspace(let hostID, let workspaceID) where hostID == SSHHost.localID:
            // 本机工作区:同一套 tmux 会话名与降级规则,只是不经 SSH。没装 tmux 时也先 cd 到项目目录。
            let workspace = hosts.appState.database.workspace(id: workspaceID)
            let bootstrap = (workspace.map { "cd \(shellQuoted($0.remotePath)) 2>/dev/null; " } ?? "")
                + TerminalSession.bootstrapCommand(workspace: workspace)
            pane = TerminalPane(
                kind: kind,
                baseTitle: workspace.map { "本机 · \($0.name)" } ?? "本机",
                session: LocalShellSession(fontSize: fontSize, bootstrap: bootstrap)
            )
        case .tmux(let hostID, let sessionName) where hostID == SSHHost.localID:
            let bootstrap = "exec tmux -u attach -t \(shellQuoted(sessionName))\n"
            pane = TerminalPane(
                kind: kind, baseTitle: "本机 · \(sessionName)",
                session: LocalShellSession(fontSize: fontSize, bootstrap: bootstrap)
            )
        case .workspace(let hostID, let workspaceID):
            let hostName = hosts.host(id: hostID)?.name ?? "服务器"
            let workspace = hosts.appState.database.workspace(id: workspaceID)
            let session = SSHTerminalSession(
                hostID: hostID,
                tmuxSession: TerminalSession.name(workspaceID: workspaceID),
                startDirectory: workspace?.remotePath,
                hosts: hosts,
                fontSize: fontSize
            )
            let title = workspace.map { "\(hostName) · \($0.name)" } ?? hostName
            pane = TerminalPane(kind: kind, baseTitle: title, session: session)
        case .tmux(let hostID, let sessionName):
            let hostName = hosts.host(id: hostID)?.name ?? "服务器"
            let session = SSHTerminalSession(
                hostID: hostID, tmuxSession: sessionName, hosts: hosts, fontSize: fontSize
            )
            pane = TerminalPane(kind: kind, baseTitle: "\(hostName) · \(sessionName)", session: session)
        }
        pane.onFocused = { [weak self] id in self?.paneDidFocus(id) }
        panes[pane.id] = pane
        return pane
    }
}
