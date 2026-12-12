# AGENTS.md — SSHFox

给 AI 编程助手的上下文。产品与架构背景见 `docs/`，历史批次记录见 `README_DEV.md`，本文件只讲**当前状态、硬约束、下一步**。

SSHFox 是纯 iPhone、本地优先、BYOK 的远程 AI 开发工作台：通过标准 SSH 连到用户自己的主机，用自然语言完成读代码、改文件、跑命令、审查 diff。SwiftUI + Swift Concurrency，SSH 用 Citadel，终端用 vendored SwiftTerm，模型走 OpenAI-compatible 流式接口。iOS 17+，Swift 5.9。

---

## 构建与测试

工程文件由 XcodeGen 生成，**不要手改 `ios/SSHFox.xcodeproj` 与 `mac/SSHFoxMac.xcodeproj`**，改 `ios/project.yml` / `mac/project.yml`。两端各是一份独立的工程（共享源码仍在仓库同一处，由两边按路径引用），增删 Swift 文件后必须重新生成对应那一份：

```bash
cd ~/Desktop/vibecoding/sshfox

# iPhone
(cd ios && xcodegen generate)
xcodebuild -project ios/SSHFox.xcodeproj -scheme SSHFox \
  -destination 'platform=iOS Simulator,name=iPhone 17' build test

# Mac
(cd mac && xcodegen generate)
xcodebuild -project mac/SSHFoxMac.xcodeproj -scheme SSHFoxMac \
  -destination 'platform=macOS' test
```

只跑纯逻辑测试用 `build test`；测试在 `tests/SSHFoxTests/`（PathGuard / PolicyEngine / SSE 解码 / 退出码解析 / 上下文裁剪），不需要真机、不发网络请求。
另有 shell 层验证脚本 `tests/shell/run_tests.sh`（macOS 75 项；Linux 77 项，多出的两项要真 tmux），在任意 Linux/macOS 上 `sh` 直接跑，也可以 `./testlab/run_remote_tests.sh` 送到测试机上跑。**两个平台都要跑**——BSD 与 GNU 的 `wc`／`realpath` 行为不同，只跑一边会漏。单元测试喂的是手工构造的字符串，验不出命令在真 shell 上跑不跑得通；已经这样逮到过两个真 bug。

文件管理（SFTP）另有真服务器集成测试 `tests/SSHFoxTests/SFTPIntegrationTests.swift`，默认跳过；`./tests/run_sftp_integration.sh` 会在本机起一个只监听 127.0.0.1 的临时 sshd（临时密钥、跑完即停、不改系统设置）再跑它。改 `CitadelSSHService` 的 SFTP 部分、对话附件或「发送到另一台服务器」之后要跑一次。

---

## 当前状态（最重要）

**最近一批改动（代码审阅修复 + 终端 UI 改版）已于 2026-07-25 通过 Xcode 构建和模拟器单元测试。** 下表仍保留为依赖升级后的排错入口：

| 位置 | 假设 | 出错时怎么办 |
|---|---|---|
| `Core/SSH/CitadelSSHService.swift` | `SSHHostKeyValidator.trustedKeys(Set<NIOSSHPublicKey>)`、`SSHClient.connect(host:port:authenticationMethod:hostKeyValidator:reconnect:)`、`executeCommand` 返回 `ByteBuffer` | 按 Citadel 当前版本 README 调整**这一个文件**，其余代码只依赖 `SSHService` 协议 |
| `Core/SSH/PrivateKeyAuthentication.swift` | `SSHAuthenticationMethod.custom(_:)` / `.ed25519` / `.p256/.p384/.p521`、`Curve25519.Signing.PrivateKey(sshEd25519:)`、NIOSSH 的 `NIOSSHPrivateKeyProtocol` 三件套与 `NIOSSHPrivateKey(custom:)`、swift-crypto 的 `_RSA.Signing.PrivateKey(n:e:d:p:q:)` | 这些都是公开 API；若 Citadel 哪天自带了 rsa-sha2，整个 RSA 分支可以删掉换成它的实现 |
| `Core/Agent/AgentRuntime.swift` | actor 内的 `static let` / `static func` 可从外部同步访问 | 严格并发下若报错，把它们移到文件级 `enum` 里 |
| `Features/Terminal/TerminalAccessoryBar.swift` | `UIButton.Configuration`、`UIInputView.allowsSelfSizing` | 降级成手写 UIButton 样式 |
| `Features/Terminal/ConsoleView.swift` | `TerminalView.installColors / inputAccessoryView setter / send(_:[UInt8])` | 这三个已核对过 vendored 源码是 public，应该没问题 |
| `tests/SSHFoxTests/` | `@testable import SSHFox` | 确认 Debug 配置下 `ENABLE_TESTABILITY = YES` |

真机 SSH 链路（连接、TOFU、PTY、后台 Job）**尚未在真实设备上端到端验证过**。
2026-11-17 新增的文件管理（SFTP）与加密备份通过了两端构建与单元测试，SFTP 已用 `tests/run_sftp_integration.sh` 对本机临时 sshd（macOS 自带 sftp-server）跑通了传输、取消、冲突与回收，之后又在两台 Linux VPS（Ubuntu 24.04 / 26.04）上全部跑通；**iPhone 真机上还没跑过**；拖出到访达的延迟下载也只编译过、没实际拖过。

---

## 硬约束（改代码前必读，违反会造成真实损害）

1. **Citadel / NIOSSH 只允许在 `Core/SSH/` 下的两个文件里 import**：`CitadelSSHService.swift`（连接、执行、host key）和 `PrivateKeyAuthentication.swift`（私钥 → 认证方式）。其余代码一律依赖 `SSHService` 协议。这是为了让版本升级时只需要修这两个文件。
   拆成两个而不是一个，是因为 RSA 要自己实现 NIOSSH 的三个协议（理由见下一条），塞进 `CitadelSSHService` 会让那个文件长一倍。**不要再往外扩散第三个。**

1a. **RSA 私钥必须签 `rsa-sha2-256`，不能用 Citadel 自带的 `Insecure.RSA`。** 后者签的是 `ssh-rsa`（SHA-1），而 OpenSSH 8.8 起默认把 `ssh-rsa` 从 `server-sig-algs` 里摘掉了，对现代服务器必然认证失败。密钥类型在连接时**从内容自动识别**（`OpenSSHKeyInspector`），不让用户在 UI 上选——`~/.ssh` 里躺着什么，用户自己往往也说不清。

2. **持久化模型只能加 Optional 或带默认值的字段。** 数据存在 JSON 文件里（`Core/Persistence/JSONStore.swift`，位置是 **Application Support**／`sshfox-db`，并标记 `isExcludedFromBackup`——转录里有用户源码，放 Documents 会进 iCloud 备份，与设置页「任务记录只保存在本机」矛盾；老版本在 Documents 的数据由 `migrateIfPossible` 搬运，搬不动就继续用老位置，宁可不搬也不能丢）。加非可选字段会让老用户的文件解码失败。`JSONStore.loadResult` 在解码失败时把原文件隔离成 `.corrupt-<时间戳>.json` 并通过 `AppDatabase.storageWarning` 提示用户——**绝不能改回静默返回 nil**，那会导致下一次保存把用户数据整体覆盖。

3. **文件类工具的路径必须走 `PathGuard.resolveCanonical`**（含远端 `realpath`，防符号链接逃逸），不能只用词法的 `resolve`。`search_files` 必须同时带 `PathGuard.grepExcludeArguments` 排除敏感文件，并对结果跑 `filterGrepOutput`（只读工具自动放行，不能把 `.env` 扫进模型上下文）。

   创建**尚不存在**的文件走 `resolveCanonicalForNewFile`：`realpath` 对不存在的路径必然失败，所以它改为校验**父目录**的真实路径在工作区内、再把文件名拼回去。父目录必须已存在是刻意的——让边界校验只依赖一个能被 `realpath` 证实的真实目录，而不是去推断一串还不存在的路径段。不要为了"方便"改成自动 `mkdir -p` 一路创建。

4. **审批是唯一真实的安全边界。** `run_command` 一旦被用户批准，在远端就是普通 shell 命令，PathGuard 的工作区沙盒管不了它（命令里可以 `cd /`）。`PolicyEngine` 的高危识别只是提示，**UI 文案不能暗示"没标红就是安全"**。

4b. **改密码/私钥/重置 Host Key 后必须 `dropSession`。** 凭据在 Keychain，会话里缓存了旧 secret；`setHostSecret` / `resetHostKey` 已联动丢弃会话，`SSHSessionManager` 也会比较 secret。不要绕开这层直接写 Keychain。

4c. **服务器列表页（第一页）不许发任何 SSH 请求。** 卡片上每一项都来自本地：连接状态是 `SSHSessionManager.connectedHostIDs()` 的内存快照、上次连接是 `SSHHost` 已有字段、工作区与任务从数据库聚合。机器指标只在**服务器详情页**采集（`ServerMetricsModel`，2 秒轮询，由详情页的 `.task` 驱动，随页面消失而停）。监控被拆成两段渲染——概览（到系统负载为止）在终端与工作台之上，流量与趋势图在其下——所以状态必须由 `@StateObject` 持有在详情页，**不能退回视图内的 @State**：那会变成两个各自采集的实例，每 2 秒发两条命令。不要为了"顺手看一眼负载"在列表页偷偷拉一次——一台连不上就要处理超时与失败态，多台就要处理并发，再为了冷启动不空白加缓存，一路滑到不必要的复杂度。要么在详情页拉，要么不拉。

4d. **导航路由只存 id，不存值。** `ServerRoute` 是 `.server(hostID:)` / `.task(taskID:)`，任务页的栈直接用 `taskID`。`SSHHost` / `TaskRecord` 是值类型，放进导航路径后用户在详情页改了名字，路径里那份就成了旧快照；存 id 在目标页现查，顺带能优雅处理"页面还开着但对象已被删除"。

4e. **新建任务的唯一入口是任务页右上角的「＋」，不是服务器详情页。** 底部四页：服务器 / 任务 / Skills / 设置。这条规则反过来过一次：最早是「任务页只能看和进，不能建，新建只有服务器详情页工作区分组上的『＋新任务』」，理由是工作区必须由按钮所在位置决定。但那正是问题所在——入口在服务器页、落点在任务页，标签栏却不跟着切换，用户体感是跳错了地方。现在改成 `NewTaskFlowView`（选服务器 → 选/建工作区 → 直接落地对话）承担创建职责。单入口原则没变，只是入口挪了地方；不要两边都留创建按钮，那正是之前 Skills 踩过的坑。

4f. **服务器详情页不列任务，也不跳进对话。** 上一条撤「＋新任务」时只治了创建，当时还留着按工作区分组的**只读任务列表**——但病根没除：人在「服务器」标签页里点一下，却落进了对话，标签栏纹丝不动。第三次修订把任务列表整块撤掉，并**删掉了 `ServerRoute.task`**，让这条路径在编译期就不存在（比留一句注释叮嘱后人管用）。两条配套约束：
   - 服务器页现在只管「这台机器」：指标、终端、**工作区**、后台 Job、跨设备任务、连接设置。任务一律去任务页看，那里每行都标了「服务器 · 工作区」，信息不丢。
   - 需要从别的页落到某个任务时（目前只有「拉取远端任务」），走 `AppState.pendingTaskID` + `selectedTab = .tasks`，**两件事必须一起做**，让标签栏跟着走。不要再往 `ServerRoute` 里加 `.task`。

4g. **删工作区是级联删除，必须二次确认。** `AppDatabase.deleteWorkspace` 会连带清掉该工作区下的全部任务、对话转录和 Job 记录，不可恢复。服务器页的滑动删除只负责**发起**，真正执行要过一个把后果说成具体数字的确认框（「N 个任务和它们的对话记录会一并删除」）。滑动删除在 iOS 上是「轻量、可撤销」的语义，配不上这个后果。这也是目前**唯一**能删掉工作区的地方——在这之前 `deleteWorkspace` 只有主机被删时的孤儿清理在调，用户选错一个目录就只能把整台服务器删掉重加。

5. **SwiftUI 视图必须用 `@ObservedObject` / `@StateObject` 持有 ViewModel，不能当普通参数传。** 曾经因为把 `TaskChatViewModel` 当函数参数传给子视图，导致新消息、流式正文、**权限审批卡片**全都不刷新——审批卡片不渲染时 `AgentRuntime` 会永远挂在 `CheckedContinuation` 上，表现为任务假死。见 `Features/Tasks/TaskChatView.swift` 顶部注释。

5a. **流式输出的 UI 刷新必须节流，聊天流的渲染计划必须缓存。** 模型一秒吐几十个 delta，每个都写 `@Published` 就是每秒几十次全页重绘；而 `ChatLayout.plan` 对**每条消息**都要做一次 `Calendar.startOfDay`（很贵），却只依赖 `transcript`、跟流式文字毫无关系。两者叠加的表现是**打字卡顿**，且转录越长越明显。所以：增量先攒进 `pendingDelta`、每 50ms 刷一次（`TaskChatViewModel.scheduleStreamFlush`）；`renderPlan` 由 `transcript` 的 `didSet` 重建，不要改回视图里的 computed property。收尾路径（`runFinished` / `stop`）必须先 `flushPendingDelta()` 再清场，否则最后一批字会凭空少掉。

5e. **任务控制器归 `TaskRunHub`（`AppState.runs`）所有，不归页面。** `TaskChatView` 出现时 `attach`、消失时 `release`，**不要再在 onDisappear 里 `detach()`**——那会让任务随页面一起停、审批丢失。回收只在「无页面挂着且空闲（不在跑、无待批审批）」时发生；任务被删时 hub 经 `database.$tasks` 强制停掉。iOS 上有任务在推进时 hub 持有 `PlatformBackgroundTask`，到点只暂停在跑的、不动等审批的（不声明后台模式，同 5b）。
   - **每个任务一条自己的 exec 通道**（`SSHSessionManager.agentService(for:secret:taskID:)`），不要改回按主机共用的 `service(for:)`：任务能并行之后，A 的命令超时 `close()` 会掐断 B（硬约束 6 + 5c 的级联）。`dropSession(hostID:)` 连任务通道一起丢（4b）；控制器在 send 前比对主机凭据，变了就重建 runtime。回收时 `releaseAgentService`。`AgentLaneTests` 守着。

5f. **主机运行态只用一条命令采集**（`Core/Probe/RemoteProbe.swift`：后台 Job、tmux 会话、tmux 里的外部 CLI agent）。不要拆成逐项查询——看板要同时刷好几台主机。三条踩出来的约束：
   - `RemoteProbe.script` 与 `tests/shell/run_tests.sh` 第 16 组的 heredoc **逐字一致**（`RemoteProbeTests.testShellTestUsesExactScript` 守着），jobs 段与 `JobTools.statusCommand` 逐字一致。改一处必须同步另一处，再在两个平台上跑 shell 测试。
   - tmux `-F` 输出用**制表符**分隔：tmux 会把控制字符转义成字面的 `\037`（3.4 实测），0x1F 传不出来；可能为空的字段放最后，否则 `read` 会合并空字段。我们自己打印的 pane 行才用 0x1F。
   - 外部 agent 的状态是从屏幕末尾文字**猜**的，UI 只能写「看起来在等输入」，不能写成事实（同硬约束 4）。新增 agent 种类时，`ExternalAgentKind` 与脚本里抓屏那行的 `case` 模式要一起改。

5g. **本机任务通知**（`Core/Notify/TaskNotifier.swift`）：任务等审批 / 完成 / 失败 / 自己停下时，若不是「App 在前台且正看着这个任务」就发一条本地通知；点通知走 `AppState.openTask`（pendingTaskID + 切标签页，4f），Mac 主窗口消费 pendingTaskID 开标签页。三条约束：
   - **文案不放命令、代码、工具输出、错误详情**——通知上锁屏。`TaskNotice.make` 的签名就不接这些，不要加回去。
   - 用户主动停止不通知；`AgentRuntime.stoppedNote` 是「被叫停」的标记，iOS 后台宽限期到期由 `TaskRunHub` 单独发 `.suspended`。
   - 只用本地通知、不经任何服务器，与「明确不做：推送通知」（自建推送后端）不冲突。权限在第一次发任务时才要。

5h. **「运行中」看板**（任务页顶部分段，`RunBoard` / `RunBoardModel` / `RunBoardView`）：按服务器列出活跃 AI 任务、外部 agent、后台 Job、tmux 会话。AI 任务是实时的，其余来自 `AppDatabase.probes`（`probes.json`）的**最后已知**快照，界面必须写出采集时间。约束：
   - **不轮询**。进入看板只刷「最近 10 分钟连过的 + 有 AI 任务在跑的」主机（`RunBoard.autoRefreshHostIDs`），下拉才刷全部，节头按钮刷单台，回前台刷一次。不要为了「看着新鲜」加定时器（同 4c / 6c）。
   - 每台主机独立超时、独立失败，失败时**保留上次快照**并在节尾标「连不上」，不清空。
   - 快照回写 Job 状态时，只有完整快照（见到结束标记）能把没提到的 Job 判成「记录已清理」（`AppDatabase.probeJobScope`）。
   - 看板不放创建任务的入口（4e）。
   - **Mac**：看板与总管都借用任务窗格的机制开成标签页（固定 id `RunBoard.paneID` / `CoordinatorState.id`，`TaskPaneView` 按 id 分派），侧边栏「AI 任务」分组顶上各一行。看板里点任务经环境值 `runBoardOpenTask` 开成另一个标签页（iPhone 不设，走 `NavigationLink`）；「在终端里接上」经 Mac 的 `ConsoleView` 转发到 `openTmuxSession`，开一个 `TerminalPane.Kind.tmux` 窗格——会话名来自远端，不参与 `TmuxNaming` 槽位分配。Mac 没有下拉刷新，嵌入时多一行「刷新全部服务器」。

5i. **任务邮件**（`Core/Tools/MailTools.swift` + `Features/Tasks/TaskMailCourier.swift` / `TaskInboxView.swift`，docs/CONTROL_PLANE.md §6）：任务之间用 `send_mail` 写信，写给工作区就在那里新建任务。约束：
   - 收件人与「自动批准」都经 `MailBridge` **现查**数据库，不是 runtime 装配时的快照。
   - 附件必须过 `PathGuard.resolveCanonical` 并**复制**进收件工作区的 `sshfox-attachments/`；不要改成让收件方读发件方路径（6d）。
   - 默认收信进收件箱、发信要审批。两项自动化按任务开、默认关；自动批准**只**免 `send_mail`。`MailAutomation` 的轮数与频率上限不能去掉——两边都开时那是唯一挡住两个 AI 无限来回的东西。
   - 通知不放主题与正文（那是另一个 AI 写的，同 5g）。

5j. **总管**（`Features/Coordinator/`，docs/CONTROL_PLANE.md §6b）：一个看全部任务的对话，工具箱是 `CoordinatorToolbox`（经 `AgentToolbox` 协议接进同一个 `AgentRuntime`）。约束：
   - **不能审批、不碰 SSH、不碰文件、不轮询。** 它的工具只读本机数据库与看板的最后已知快照；`CoordinatorToolsTests` 守着工具清单全是只读的。加工具前先回 §6b 看三条红线。
   - `task_summary` 只给用户与 AI 的文字、每条截到 500 字，**不给工具输出**（可能有密钥）；等审批只给动作类别，不给命令原文。
   - 总管不是 `TaskRecord`，状态在 `coordinator.json`（字段全 Optional），转录以固定 id `CoordinatorState.id` 存。不要为了复用把 `TaskRecord.workspaceID` 改成可选。
   - 顶部菜单（选模型 / 改名 / 清空）走 `taskChatChrome`，不用 `.toolbar`：Mac 上往窗口工具栏加项会把隐藏的标题栏撑回来（17）。

5k. **Mac 的「本机」是一台虚拟主机**(`SSHHost.local`,固定 id `SSHHost.localID`,2026-11-20)。AI 任务可以在这台 Mac 上建工作区、跑命令,侧边栏「服务器」第一行就是它。约束:
   - **不进 `hosts.json`**:`AppDatabase.host(id:)` 按固定 id 现造,`upsertHost` / `deleteHost` 对它是空操作。任务相关的主机列表(新建任务、看板、总管、邮件收件人、备份恢复工作区)用 `agentHosts`;服务器管理、文件面板、缓存文件夹、备份里的主机仍只用 `hosts`。iPhone 上 `agentHosts == hosts`,本机不存在。
   - 执行与文件走 `Core/Local/LocalExecService.swift`(`SSHService` + `RemoteFileService` 的本地实现,`SSHSessionManager` 按 `isLocal` 分派,`AppState.hostSecret` 给空串)。**上层工具一行不改**——PathGuard 的 realpath、写保护、审批、RemoteProbe 原样生效。要给本机加特例,先想能不能放进这个实现里。
   - 命令用登录 shell `-l -c`(非 POSIX shell 换 `/bin/zsh`)、独立进程组、信号处置还原默认;超时 / 取消给整组发 SIGHUP(和 SSH 断线一致,`nohup` 的 Job 活下来);进程退出后管道只等 2 秒。`LocalExecServiceTests` 在真 shell 上守着这几条。
   - **审批仍是唯一边界(硬约束 4),而且在本机上后果更直接**:App 不开沙盒,批准的命令就是以用户身份在这台 Mac 上执行。
   - 侧边栏每台服务器(含本机)有展开箭头,默认收起、不跨启动记住。展开后列 AI 任务(实时)+ 看板快照(`RunBoard.section(for:)`,与看板同源);展开时快照缺失或超过 60 秒才刷这一台,另有行尾刷新按钮,**不轮询**(5h)。
   - 本机工作区的终端是 `LocalShellSession` + 同一套 tmux 引导命令(会话名同 `TerminalSession.name`);右侧文件 / 缓存面板对本机不显示(访达就是本机的文件管理)。

5b. **终端跑在服务器的 tmux 会话里，不是裸 shell。** 命令的生命周期不能挂在 SSH 连接上——切屏、锁屏、地铁断网都会让连接断掉，裸 shell 里正在跑的命令收到 SIGHUP 就死了，跑了二十分钟的构建切出去看一眼消息回来就没了。这是手机上用 SSH 最劝退的一件事，也是 iOS 后台限制**绕不过去**的那部分（`UIBackgroundModes` 没有"让我一直跑"这一项，为此去声明 `audio`/`location` 是 App Review 的经典拒绝理由）。解法不是让手机后台运行，是**让命令根本不依赖手机**——和 `JobTools` 用 `nohup` 同一个思路。见 `Features/Terminal/TerminalSession.swift`。三条配套约束：
   - 引导命令**自带降级**（`command -v tmux` 不成立就跳过），不要改成"连接前先探测一次"——那要多一趟往返，还会因为探测失败误判成不支持。
   - `set -g mouse on` 不是锦上添花：进 tmux 后滚动由它接管，不开的话 SwiftTerm 里的滑动滚屏会失灵，用户体感是"终端坏了"。
   - 会话名按工作区算且必须**稳定**（`TerminalSession.name`）。算出不同的名字就会新开一个会话，上一次跑的命令再也找不回来——那正是这个功能要解决的问题。

5c. **命令失败必须分类，不能一律当"连接中断"并丢连接。** 见 `ExecFailure` / `ExecFailureClassifier`。落进 `run()` catch 的至少四类错误里，**三类连接是好的**：取消（用户切屏 / 退出页面）、命令非零退出（常见于生成的命令有 shell 语法错误）、输出超上限。只有真正的传输故障才 `dropClient`。

   这条是对着一次真实级联写的：一条正常退出码 2 的命令被报成"连接中断" → 连接被丢 → 重连后又断在命令中途 → 28 分钟后任务死掉。错误分类的代价是双重的——**给模型假信息**（它会无意义重试，白烧 token）和**摧毁健康连接**（会话抖动放大失败）。不要图省事退回 catch-all。

5d. **`CancellationError` 绝不能写进转录。** `AgentRuntime` 执行工具的 catch 必须先 `catch is CancellationError` 并重新抛出。曾经被 catch-all 吞掉，于是用户一切屏就在转录里永久留下一条「工具执行失败:…CancellationError()」——转录只追加，模型此后**每一轮**都会看到这条假消息并以为远端坏了。正确的中断说明由 `appendMissingToolResults` 负责。

6. **exec、PTY、文件（SFTP）是三条独立 SSH 连接**（`CitadelSSHService` 内部）。命令超时必须 `close()` 连接才能解除 NIO 阻塞，共用一条会掐断用户正开着的终端或传了一半的文件。不要合并。文件连接只在文件页打开时才建。

6c. **SFTP 会话每列 64 次目录就换新的**（`CitadelSSHService.listingsPerSFTPSession`）。Citadel 0.12 的 `listDirectory` 打开目录句柄后从不关闭，不换会话的话长时间浏览会撞上服务器的 `ulimit -n`。有传输在进行时不换。Citadel 修好后可删。
   - **文件页不轮询。** 刷新时机是进入页面 / 进目录、下拉或 ⌘R、自己的上传与增删改之后、App 回到前台。SFTP 没有变更通知，轮询就是定时 readdir：蜂窝网下纯消耗，还会加速上面那个句柄泄漏。要加回来先想清楚为什么这几个时机不够。
   - 传输失败留在列表里可重试，不能一闪就没；iOS 切后台用 `PlatformBackgroundTask`（`beginBackgroundTask`）争取收尾时间，到点取消，**不**声明后台模式（同 5b）。
   - 拖出到访达 / 「文件」走 `FileBrowserModel.dragItem`，放下时才下载；目录不支持拖出与递归下载。
   - SFTP 的接口是独立协议 `RemoteFileService`（不并进 `SSHService`，测试替身不用跟着实现），实例走 `SSHSessionManager.fileService(for:secret:)`，与 AI 共用同一套凭据比对与失效规则。
   - 上传新文件先写同目录的 `.名字.sshfox-part-xxx` 再改名：工作区里的附件随时可能被 AI 读，不能让它读到半截。覆盖已有文件则直接截断写入（改名会丢原文件权限，同硬约束 8）。
   - 删除只删文件与**空**目录，不做递归删除。

6d. **缓存文件夹（`SSHHost.cacheFolder`）只给人用，AI 碰不到。** 每台服务器一个，服务器之间收发文件的落脚点：默认 `~/sshfox-cache`，设置里可改（存储字段沿用 `sharedFolderPath`，JSON 键不能改，见硬约束 2；早先开过「公共文件夹」的用户，原来的目录就是现在的缓存文件夹）。用到时才以 0700 建出来。
   - **它的前身是「公共文件夹」（`@shared/…`，AI 可自动读）**，2026-11-17 由用户拍板整个撤掉：AI 的可读范围重新只有工作区，`PathGuard` / `SystemPrompt` / `AgentRuntime` / `ToolRouter` / `TaskChatViewModel` 全部回到引入它之前的样子。**不要再给 AI 开工作区以外的读取范围**——要让 AI 用某个文件，走对话附件或把文件挪进工作区。
   - 位置只做词法校验（`CacheFolder.validate`：拒绝 `/`、`~`、含 `..`、系统目录本身、敏感目录、`.sshfox` / `.git`），因为面板里能删文件，根设到 `/etc` 一次手滑就是事故。
   - **对话附件**（`Features/Files/ChatAttachments.swift`，输入栏回形针 / 拖到输入栏）传进**当前任务工作区**的 `sshfox-attachments/`，消息末尾附工作区相对路径，AI 用现有文件工具去读，不需要任何额外的读取范围。目录第一次建出来（0700）时放一个内容为 `*` 的 `.gitignore`，让附件对 git 隐身。同名一律改名、**永不覆盖**；有附件在传时禁用发送（否则消息里少一个引用，用户却以为带上了）。AI 读不了图片内容，文案不要暗示它「看得到」。
   - **发送到另一台服务器**（`FileBrowserModel.send` / `relay`，菜单 `SendToMenu`，选目录 `SendDirectoryPicker`）：落点可选对方的缓存文件夹（不存在就建）、家目录、或自选目录（必须已存在，不替用户在对方机器上造目录）。**由 App 中转**（下到本机临时目录再传上去，临时副本成败都删），两台服务器之间不建连接、不交换凭据——不要改成让 A 直接 scp 到 B，那要把 B 的凭据放到 A 上。同名改名、**永不覆盖**（`RemoteUpload.uploadUnique`，与附件共用）；只发文件不发目录。

6e. **加密备份（`Core/Backup`）**：PBKDF2-SHA256 60 万次 + AES-256-GCM，口令**不保存**、忘了就恢复不了。备份含主机（含指纹）、工作区、模型配置、本机 Skills，可选含凭据；**不含任务与转录**（设置页承诺过任务记录只在本机）。导入按 id 合并、不整库替换，写凭据走 `AppState.setHostSecret`（联动丢会话，硬约束 4b），本机已有模型时不抢默认位。信封里的迭代次数有上下限，防弱参数文件与卡死 App 的文件。

6b. **建连必须共享 in-flight Task，不能写成「读锁拿 nil → await connect → 写锁存回」。** 读锁与写锁之间隔着 await，两个并发调用会各建一条连接、后者覆盖前者，先建的那条永远不会 `close()`（服务器上留悬空会话，TOFU 也跑两遍）。`disconnect()` 要取消 in-flight，`establishClient` 写回前检查 `Task.isCancelled`。
   按当前架构这更接近保险而非止血——工具调用是串行的，监控与对话也不会同时开着；它真正会被踩到是在 P1「`AgentRuntime` 提升到 `AppState`、多任务并行」之后。不要因为"现在触发不了"就把它改回简单写法。

7. **裁剪上下文时不能删除 tool 消息**，只能截断正文。OpenAI 兼容接口要求每个 `assistant.tool_calls` 都有配对的 tool 结果，少一条整轮请求会被拒绝。见 `AgentRuntime.pruneForRequest`。

8. **远端读写文件统一走 `Core/Tools/RemoteFile.swift`。** 写入是分块 base64 + `cat >` 覆盖：不要退回"整个文件 base64 塞进一条命令"（逼近 ARG_MAX），也不要用 `mv`（会丢掉目标文件原有的权限和属主）。

   `RemoteFile` 的每个命令构造器都刻意把多步合成一条，**不要为了可读性拆回多次往返**：蜂窝网下一趟就是几百毫秒，而这些都在用户等待路径上。尤其 `commitCommand` 的「解码 + 字节校验 + 覆盖 + 清理」必须在同一条命令里——拆开的话连接抖动会让「校验通过」与「实际写入」错开。同理 `PathGuard.canonicalizeCommand` 一次解析根与目标。当前往返：`read_file` 2 次、`apply_patch` 6 次。

8b. **`apply_patch` 的备份写在工作区 `.sshfox/backups`，不是 `/tmp`。** `/tmp` 在多用户服务器上共享，默认 umask 下备份对其他用户可读，固定名字还可能被抢先创建成符号链接。目录用 `mkdir -m 700`，里面放一个内容为 `*` 的 `.gitignore` 让它对 git 隐身，并滚动保留最近 50 份。`.sshfox` 也在 `grepExcludeDirectories` 里，否则 `search_files` 会命中备份里的旧副本。
   - `PatchTool.backupScript` **先拒绝符号链接**（`.sshfox`、`backups`、`.gitignore` 任一是链接就不做）。仓库里提交一个 `.sshfox/backups -> ~`，滚动清理就会在家目录里删文件。
   - 备份没真正落盘（哨兵不是 `backupOK`）就**放弃修改**，不能再回「备份:xxx」骗人。
   - `cp -p` 之后必须 `touch`：`-p` 带过来源文件的旧 mtime，新备份会在 `ls -t` 里排到最旧、被当场清理。

8d. **写入类工具不许碰 `.git/` 与 `.sshfox/`**（`PathGuard.writeProtectedDirectories`，`apply_patch` 走 `resolveCanonical(forWriting: true)`，`create_file` 总是带写保护，文件名也不能是 `.git`）。这是代码执行问题而非隐私问题：`.git/config` 里的 `core.fsmonitor`、`.git/hooks/*` 会让此后**自动放行**的 `git_status` / `git_diff` 执行任意命令。读取不受限。

8e. **写入类工具的审批卡片必须展示将写入的内容**（`ApprovalRequest.detail`，由 `AgentRuntime.approvalDetail` 生成：`apply_patch` 逐处 `-`/`+`，`create_file` 正文，超长部分明确标注省略）。审批是唯一安全边界，只给路径等于盲批。

8f. **`run_command` 的命令放在子 shell `( )` 里**（`CitadelSSHService.wrap`），不能用 `{ }`。命令里的 `exit` 会退掉整个 shell，退出标记打不出来，Citadel 抛 `CommandFailed`，输出整段丢失。与 8c 是同一个坑，shell 测试第 1 组守着。

8c. **后台 Job 在 `~/.sshfox/jobs`，不是 `/tmp`；命令必须包在子 shell 里。** Job 的全部意义是"活得比这次连接久"，放 `/tmp` 与之相抵：重启清空、tmp 清理器几天扫掉日志、多用户机器上构建输出对别人可读。

   `inner` 写成 `( <命令> ); echo $? > exit-code`，那对括号不能去掉——写成 `<命令>; echo $?` 的话，任何以 `exit` 结尾的命令（`pytest || exit 1`、脚本末尾的 `exit 0`）会直接终止 shell，退出码永远不落盘，Job 永久停在「状态未知」。真机 shell 测试第 14 组守着这一条。

   Job 启动后通过 `ToolContext.onJobStarted` 回调登记进 `jobs.json`（工具层不认识数据库，taskID 只有 `TaskChatViewModel` 知道）。UI 显示的是**最后已知状态**，刷新走 `JobTools.statusCommand` 一条命令查全部——不要改成逐个 job 查询。

9. **`TerminalAccessoryBar` 必须用 `autoresizingMask = .flexibleHeight`**，不能关掉 autoresizing 改用约束，否则键盘上方会塌成 0 高。

10. 所有面向用户的文案是**中文**，代码注释也是中文。保持一致。

11. **工作区 SKILL.md 是不可信的第三方输入。** 注入 system prompt 和 `load_skill` 结果时都必须经 `SkillCatalog.workspaceBodyFence*` 围栏包裹并保留来源警示文案；工作区 skill 永远不自动启用，需用户显式勾选。不要移除围栏或警示。

12. **`SkillCatalog.discoverWorkspaceSkills` 必须保持单条 SSH 命令**（find -exec 一次带回路径+头部，本地 `parseDiscoveryOutput` 切分）。不要改回"find 之后逐文件 head"——那是最坏 41 次网络往返。工作区 skill 正文在 `TaskChatViewModel.workspaceSkillCache` 按任务缓存，选择变更时失效；不要在每次 send 时无缓存地重新加载。

14. **链接导入的 skill 同属第三方内容。** `SkillImporter` 的候选必须经预览确认页人工过目才入库，`LocalSkill.sourceURL != nil` 的 skill 注入时与工作区 skill 一样加围栏（`SkillCatalog.localSnippet` 置 `isThirdParty`）。不要加"跳过确认直接安装"，也不要让导入的 skill 绕过围栏。

13. **任务执行中变更 skill 选择不打断任务**（`needsRuntimeRebuild` 延迟到 runFinished 后重建 runtime）。system prompt 每次 send 都会刷新，runtime 里固化的只有 list_skills 的展示信息，不值得为它掐掉运行中的任务。

15. **付费墙只卡「新增」与「规模」，门槛全部集中在 `Core/Store/Entitlements.swift`。** 免费版必须能走完整个核心闭环（连接→任务→审批→Diff），Diff、审批、所有模型供应商、Face ID 永远免费，不要往 Pro 里加。已超额的老数据不删不锁；远端任务拉取时自动建的工作区也不拦（那是同步，不是新增）。后台 Job 只撤 `start_background_job`——`read_job_log` / `kill_job` 永远可用，否则退订的人停不掉远端还在跑的 Job。内购走 StoreKit 2（`PurchaseManager`），产品 ID `dev.ninesun.SSHFox.pro.monthly`（$0.99/月）与 `dev.ninesun.SSHFox.pro.lifetime`（$9.99 买断），本地测试配置 `StoreKit/SSHFox.storekit`。

16. **iPad 与 iPhone 共用同一套页面，只换外壳。** `RootTabView` 按 `horizontalSizeClass` 分叉：紧凑宽度（手机、iPad 的 Slide Over 与 1/3 分屏）走底部标签栏，常规宽度（iPad 全屏与 1/2 分屏）走 `NavigationSplitView` 侧边栏。分页、页内导航栈、`AppState.selectedTab` 这个跨页跳转出口都是共用的；标签标题与图标统一由 `MainTab` 提供，不要在两个外壳里各写一份。不要为 iPad 复制页面出来——那两份会立刻开始各自长歪。`TARGETED_DEVICE_FAMILY = "1,2"`，iPad 四个方向都要支持（否则系统拒绝 Split View）。对话流与输入栏用 `ChatMetrics.readableWidth` 居中限宽，付费墙与引导页同理：iPad 横屏铺满时一行排一百多个汉字，眼睛跟不上换行。

17. **macOS 端(`SSHFoxMac` target)与 iPhone 共享整个 `Core`(除 `AppLock`)、`AppState`,以及任务对话 / Skills / Diff / 模型配置这几组 SwiftUI 页面,按路径列在 `mac/project.yml` 里。** 终端、标签页、分屏、主机管理、备忘录、剪贴板是 Mac 专属,写在 `SSHFoxMac/`。改共享文件时**两个 target 都要编译**(iOS 用 `-destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO`,不依赖模拟器),`tests/SSHFoxTests` 也编进了 `SSHFoxMacTests`,在 Mac 上直接跑。配套约束:
   - 共享页面里**不要散落 `#if os(...)`**。macOS 上被标为 unavailable 的修饰符走 `DesignSystem/Theme.swift` 里的 `inlineNavigationTitle()` / `.trailingBar`;Mac 上压根不存在的(`keyboardType`、`Color(.secondarySystemBackground)`、`PaywallView`、`ConsoleView`)由 `SSHFoxMac/Compat` 与 `SSHFoxMac/Views/TaskViews.swift` 给出同名实现。任务页顶部的标题菜单与 Skills / Diff 按钮走 `taskChatChrome`:iOS 实现(`Features/Tasks/TaskChatChrome.swift`,只编进 iOS)放导航栏,Mac 实现(`SSHFoxMac/Compat/TaskChatChrome+Mac.swift`)放窗格自己的头部栏——Mac 上所有任务标签页同时在层级里,往窗口工具栏塞会叠成好几组。
   - Mac 产物名是 **SSHFox**(与 iPhone 同名,图标 `AppIcon-Mac` 由 iOS 图标加 macOS 圆角模板生成),但**模块名保持 `SSHFoxMac`**、bundle id 保持 `dev.ninesun.SSHFoxMac`:前者是测试的 `@testable import`,后者决定钥匙串与数据目录。测试 target 的 `TEST_HOST` 因此要手写。
   - `PurchaseManager.isPro` 在 macOS 上恒为 true(Mac 版没有内购商品)。上架前要定 Mac 版怎么收费,改那一处。
   - 钥匙串 service 在 macOS 上是 `dev.ninesun.SSHFoxMac`(`AppState.init`),沿用 Mac 第一版,别改,否则已存凭据读不回来。
   - **任务标签页隐藏而不销毁**(`MainWindowView.tabArea` 用 ZStack 叠放全部标签页)。`TaskChatView` 离开层级会 `detach()` runtime,只渲染选中标签页的话切去终端看一眼任务就停了。隐藏标签页里的任务等批准时,标签上有橙点。
   - 最低 macOS 15:Citadel 的 `withPTY` 在 macOS 上标注为 15+。**不开 App Sandbox**,本地 shell 才是完整的 shell;代价是不能上 Mac App Store。
   - SSH 终端窗格**每个窗格一个 `CitadelSSHService`**,不要改成按主机复用:service 内只有一条终端连接,一个窗格的 shell 结束会把同主机其它窗格一起断掉。AI 任务仍走 `AppState.sshSessions` 的 exec 连接,与终端互不影响。
   - tmux 会话名:普通 SSH 窗格按「主机 + 槽位」取 `sshfox-mac-N`(`TmuxNaming`,最小空闲编号,关掉重开接回原会话);任务页「打开终端」开的是工作区终端,用 `TerminalSession.name(workspaceID:)`,同一工作区只开一个窗格。
   - 终端视图归 `TerminalPane` 所有,`NSViewRepresentable` 只负责挂载。本地 shell 关闭发 `SIGHUP`(交互式 shell 忽略 SIGTERM)。SSH 窗格的 OSC 52 默认关,本地窗格不拦。
   - 往终端送文本统一走 `TerminalPane.paste`:括号粘贴模式下包 `ESC[200~…ESC[201~`,只有「片段 → 运行」才补回车。
   - 剪贴板历史**只记文本**,跳过 `org.nspasteboard.ConcealedType` 等敏感标记;**未置顶的只在内存**,置顶的才写盘。不要改成默认落盘——终端里复制的常是 token 和连接串。删主机时它的备忘转为全局,不跟着删。
   - **右侧面板三段**(`ToolPanelView`,`VSplitView` 可拖高度,新窗口默认展开):目录树 | 缓存文件夹 | 剪贴板·备忘录·片段。前两段的主机**跟随左侧当前聚焦窗格**(SSH 终端的主机 / AI 任务工作区的主机;本机终端 → 不显示、不建连接),面板顶部下拉可手动换,手动换的保留到左侧下次切换为止。**不跨启动记住**(刚打开时左侧是本机终端,右侧却连着上次的服务器——用户报过的 bug,2026-11-17)。模型按主机缓存在 `FilePanelState`,切走再切回保留传输与展开状态。目录树只在展开时列子目录、刷新只重列展开着的节点,**不轮询、不顺手扫整棵树**(硬约束 6c)。缓存文件夹段不往根以上走。
   - **凭据在数据保护钥匙串里**(`kSecUseDataProtectionKeychain`,`SSHFoxMac.entitlements` 的 `keychain-access-groups`,2026-11-20)。文件式登录钥匙串按条目 × 代码签名授权,每台服务器各弹一次 Mac 登录密码框,看板「刷新全部」一次弹 N 个。老条目在**读到时搬**:新的里没有才去老的读,搬完删老的;查老条目只取属性、不取数据(不弹框)。老钥匙串的查询必须显式写 `kSecUseDataProtectionKeychain = false`——不写的话新版 macOS 会两边一起查,「删老条目」会把刚搬的新条目删掉。没 entitlement(`errSecMissingEntitlement`)时整体退回老钥匙串。这是受限权限,命令行构建要带 `-allowProvisioningUpdates` 让自动签名生成描述文件。进程内缓存(`SecretCache`)保留:写入与删除同步更新缓存,只缓存读成功的值。**拖入本机文件统一走 `localFileDrop`**(`Core/Platform/PlatformFileDrop.swift`):macOS 上 `dropDestination(for: URL.self)` 接不住访达拖来的文件,改用 `onDrop(of: [.fileURL])`。
   - **整窗深色、隐藏标题栏**:配色集中在 `SSHFoxMac/Views/MacStyle.swift` 的 `Palette`(从 `TerminalTheme.background` 推出),Mac 的 `Color(.secondarySystemBackground)` 等也映射到同一色系。三栏自己排,不用 `NavigationSplitView` 与窗口 `.toolbar`——加任何窗口工具栏项都会把标题栏撑回来、和顶栏的标签打架;隐藏标题栏后空白处要拖窗口,用 `.windowDragArea()`。
   - 数据目录是 `Application Support/<bundle id>/sshfox-db`(`JSONStore` 的 `#if os(macOS)` 分支,不碰 `~/Documents`,否则会触发系统授权弹窗)。

---

## 目录速览

```
SSHFox/
  App/            入口、AppState（依赖容器 + MainTab 选页）、RootTabView（四页）
  Core/
    Domain/       SSHHost / Workspace / TaskRecord / JobRecord / ProviderMessage
    Persistence/  JSONStore + AppDatabase（本地优先，无后端）
    Security/     KeychainStore（凭据）+ AppLock（Face ID / 隐私遮挡）
    SSH/          SSHService 协议 + Citadel 实现（唯一依赖点）+ HostKeyUtil
    Local/        LocalExecService（Mac「本机」：SSHService + RemoteFileService 的本地实现）
    ModelProvider/ OpenAI-compatible 流式 Provider + OpenAIStreamDecoder（纯逻辑，可测）
    Agent/        AgentRuntime 多轮工具循环 + SystemPrompt
    Policy/       PolicyEngine 权限判定
    Tools/        ToolRouter + PathGuard + RemoteFile（远端读写共用层）
                  + File/Exec/Patch/CreateFile/Job 各工具
    Backup/       加密备份（BackupCrypto 纯函数 + BackupArchive 采集/合并）
  Features/
    Files/        FileBrowserView（SFTP 文件管理，两端共用）+ 缓存文件夹设置 + 对话附件 + 发送到另一台服务器
    Hosts/        ServerListView（第一页）+ ServerDetailView + ServerMetricsSection + HostEditView
    Workspaces/   RemoteDirectoryPickerView（选工作区目录）
    Tasks/        TaskTabView（第二页，跨服务器列表）+ TaskRowViews（共用行）
                  + TaskChatView + TaskChatViewModel + ChatComponents
    Terminal / DiffViewer / Skills / Settings / Onboarding
tests/SSHFoxTests/  纯逻辑单元测试
SSHFoxMac/          macOS 多终端管理器(标签页 + 分屏,本机 shell / SSH / AI 任务混排;备忘录、剪贴板、片段面板)
tests/SSHFoxMacTests/ macOS 端纯逻辑测试;SSHFoxTests 也一并编进来,本机直接跑
```

工具集：`read_file` `list_directory` `search_files` `run_command` `apply_patch` `create_file` `git_status` `git_diff` `start_background_job` `read_job_log` `kill_job` `list_skills` `load_skill`。只读工具自动放行，写入与命令执行需用户批准。

`apply_patch` 只改已有文件，`create_file` 只建新文件（不覆盖，父目录须已存在）——分成两个工具是因为它们的路径校验方式不同（见硬约束 3），不要合并。

### Skills（混合模式）

- **本机**：`skills.json`（`AppDatabase.localSkills`），第三页 Skills Tab 里 CRUD（**唯一入口**，设置里那条已删）；`enabledByDefault` 在任务 `enabledSkillKeys == nil` 时自动启用。内置 skill 见 `BuiltinSkills`，首次启动播种一次，默认都不自动启用。
- **工作区**：扫描 `{workspace}/.agents/skills|/.claude/skills|/.grok/skills|/skills/**/SKILL.md`；任务里勾选或模型 `load_skill`。
- **任务字段**：`TaskRecord.enabledSkillKeys`：`nil`=本机默认，`[]`=全关，非空=显式键列表（`local:<uuid>` / `ws:<相对路径>`）。
- **注入**：`SystemPrompt.build(..., skills:)` + `SkillCatalog` 预算截断；改 skill 后 `TaskChatViewModel` 会丢弃 runtime 以便下次带新 context。
- **安全**：`load_skill` 工作区路径必须落在约定 skills 目录的 `SKILL.md`，不能当任意读文件旁路。

---

## 下一步（按优先级）

**P0 — 先做**

1. 保持模拟器构建与单元测试通过；依赖升级后优先核对上表 API。
2. 真机端到端验证五件事：连接 Mac mini 跑 `git status` → DeepSeek 流式 tool call → Agent 读文件回传 → `apply_patch` + Diff → `create_file` 建一个新文件。
3. TOFU 实测：已有主机先「重置指纹」再连一次，确认多把公钥都被记录；改错主机地址确认拒绝连接的文案正确。新建主机时先点「测试连接」再保存，确认指纹这时就已记录（`draftID` 保证测试与保存是同一个 host id）。
3b. 顺带验证本轮改动在真机上的表现：`.sshfox/backups` 生成且 `git status` 干净；一边开监控页一边跑任务，确认只建一条 exec 连接（服务器 `ss -tnp | grep ssh` 或 `who` 看会话数）。
3c. 文件管理实测：上传 / 下载一个上百 MB 的文件看速度与进度，中途取消确认远端没有留下 `.名字.sshfox-part-*`；传输中切后台确认到点取消并可重试；Mac 上从 Finder 拖入、拖出到 Finder 各一次；对话里传一张截图确认它进了工作区的 `sshfox-attachments/` 且 `git status` 干净；把一个文件「发送到」另一台服务器的缓存文件夹与自选目录各一次。

**P1 — 已知欠账**

4. ~~`AgentRuntime` 提升到 `AppState`~~ **2026-11-20 已完成**（控制台改造第一阶段，见硬约束 5e 与 `docs/CONTROL_PLANE.md`）。真机上要补验：任务跑着时返回列表、另开一个任务并行；等审批时离开，角标亮起、回来卡片还在；切后台 30 秒后在跑的任务转为暂停。
4b. 控制台改造后续阶段（RemoteProbe → 本机通知 → 运行中看板 → 任务邮件均已完成；webhook 待拍板），顺序与待拍板事项见 `docs/CONTROL_PLANE.md` §7–8。
5. stdout / stderr 分离。当前在 shell 层用 `2>&1` 合并，架构文档要求分离。
6. 更强的上下文压缩（例如让模型做阶段性总结），当前只是把较早的工具结果正文截断到 400 字。
7. 网络切换 / 锁屏后的 SSH 会话失效表现实测，必要时给 `SSHSessionManager` 加失效重建。

**P2**

8. Ollama / 局域网模型、任务导出、Demo Mode、中英双语。

**明确不做**（V1 之前）：自建后端、账户系统、云同步、多人协作、推送通知、自动 Git Push、完整代码编辑器。

---

## 给 agent 的工作方式建议

- 改动前先看本文件的「硬约束」，每一条背后都有一个已经踩过的坑。
- 纯逻辑改动请同步补 `tests/SSHFoxTests/` 用例；`PathGuard` 是安全边界，改它必须加测试。
- 新增 Swift 文件后提醒用户跑 `xcodegen generate`（iPhone 用 `ios/`，Mac 用 `mac/`，两边各生成各的）。
- 不确定 Citadel / SwiftTerm 的 API 时，直接读 `Vendor/SwiftTerm/Sources/` 和 SPM 检出的 Citadel 源码确认签名，不要猜。
