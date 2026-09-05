# SSHFox Windows 硬约束

> 对应 iOS 仓库 `AGENTS.md` 的"硬约束 1-14"和 `PolicyEngine` 21 条规则。
> C# 端的对应实现 + 测试路径都在这里——**改代码前必读，违反会造成真实损害**。
>
> 每条都标注了 iOS 源码行号作为规约来源。

---

## 1. SSH 只在 SshRunnerImpl 里依赖 SSH.NET

iOS: `AGENTS.md` 硬约束 1；实现 `SSHFox/Core/SSH/CitadelSSHService.swift`。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/Ssh/SshRunnerImpl.cs`（**唯一** `using Renci.SshNet;` 的地方） |
| 其他代码 | 依赖 `src/SSHFox.Core/Ssh/ISshRunner.cs` 接口 |
| 测试 | `src/SSHFox.Tests/Ssh/SshRunnerTests.cs`（用 `FakeSshRunner` 跑逻辑层） |
| 集成测试 | `src/SSHFox.Tests/Ssh/SshRunnerIntegrationTests.cs`（连真实测试机） |

**为什么**：SSH.NET 版本升级时只需要修这一个文件，其余代码只依赖接口。

---

## 2. 持久化模型只能加 Optional 或带默认值的字段

iOS: `AGENTS.md` 硬约束 2；实现 `SSHFox/Core/Persistence/JSONStore.swift`。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/Persistence/JsonStore.cs` + `src/SSHFox.Core/Domain/Models.cs` |
| 存储位置 | `%LOCALAPPDATA%\SSHFox\db\`，标记 `isExcludedFromBackup`（Win 等价 `FileAttributes.NotContentIndexed`） |
| 迁移 | 老版本在 Documents 的数据由 `MigrateIfPossibleAsync` 搬运 |
| 失败处理 | `LoadResult` 解码失败时把原文件隔离成 `.corrupt-{timestamp}.json` 并通过 `AppDatabase.StorageWarning` 提示用户——**绝不能改回静默返回 null** |

**为什么**：返回 null 会被下一次保存整体覆盖老数据。

---

## 3. 文件类工具的路径必须走 `PathGuard.ResolveCanonical`

iOS: `AGENTS.md` 硬约束 3；实现 `SSHFox/Core/Tools/PathGuard.swift:168-244`。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/PathGuard/PathGuard.cs:ResolveCanonical` |
| 测试 | `src/SSHFox.Tests/PathGuard/PathGuardTests.cs`（**逐条对照 iOS 25 个测试**） |

**重写要点**：
- `realpath` 在 GNU 和 BSD 上对不存在的路径行为不同（已在 iOS 真机验证）。**C# 端第一次跑也会撞**，必须用 `UnresolvedMarker` 哨兵在一次往返里区分
- `search_files` 必须带 `grepExcludeArguments` 排除敏感文件，并对结果跑 `filterGrepOutput`
- 创建**尚不存在**的文件走 `ResolveCanonicalForNewFile`：父目录必须已存在（不让"自动 `mkdir -p` 一路创建"）

---

## 4. 审批是唯一真实的安全边界

iOS: `AGENTS.md` 硬约束 4。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/Policy/PolicyEngine.cs` + `src/SSHFox.App/Views/Tasks/ApprovalDialog.xaml` |
| 测试 | `src/SSHFox.Tests/Policy/PolicyEngineTests.cs`（**21 条规则全部覆盖**） |

**UI 文案约束**：不能暗示"没标红就是安全"——文案必须明确说"用户批准后命令在远端就是普通 shell 命令"。

---

## 4b. 改密码/私钥/重置 Host Key 后必须 DropSession

iOS: `AGENTS.md` 硬约束 4b。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/Ssh/SshSessionManager.cs:ResetHostSecretAsync` / `ResetHostKeyAsync` |
| 联动 | `SetHostSecret` / `ResetHostKey` 联动丢弃会话；`SshSessionManager` 比较 secret |

**为什么**：凭据在 DPAPI，会话里缓存了旧 secret；不丢会话下次会拿着旧密码重连。

---

## 4c. 服务器列表页（第一页）不许发任何 SSH 请求

iOS: `AGENTS.md` 硬约束 4c。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.App/Views/Servers/ServerListView.xaml` + `ViewModels/ServerListViewModel.cs` |
| 监控 | **仅在服务器详情页**采集（`ServerMetricsViewModel`，2 秒 `DispatcherTimer` 轮询，由详情页的 `.Loaded` 启动，`.Unloaded` 停） |

**重写要点**：
- 监控被拆成两段渲染——概览（系统负载）在终端与工作台之上，流量与趋势图在其下
- 状态必须由 ViewModel 持有在详情页，**不能退回视图内的局部变量**
- 不要为了"顺手看一眼负载"在列表页偷偷拉一次

---

## 4d. 导航路由只存 id，不存值

iOS: `AGENTS.md` 硬约束 4d。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.App/AppShell.xaml` + `ViewModels/NavigationStore.cs` |

**重写要点**：
- `ServerRoute` / `TaskRoute` 只存 `HostId` / `TaskId`
- `SSHHost` / `TaskRecord` 是 record 类型，放进导航路径后用户在详情页改了名字，路径里那份就成了旧快照
- 存 id 在目标页现查，顺带能优雅处理"页面还开着但对象已被删除"

---

## 4e. 新建任务的唯一入口是任务页右上角的「＋」

iOS: `AGENTS.md` 硬约束 4e。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.App/Views/Tasks/NewTaskFlowView.xaml`（选服务器 → 选/建工作区 → 直接落地对话） |
| 入口 | 仅任务页"+"按钮；服务器详情页工作区分组的"+新任务"按钮**已撤掉** |

---

## 5. ViewModel 必须用 `ObservableObject`，不能当普通参数传

iOS: `AGENTS.md` 硬约束 5。

| 维度 | 内容 |
|---|---|
| C# 实现 | 全部 ViewModel 用 `CommunityToolkit.Mvvm.ComponentModel.ObservableObject` + `[ObservableProperty]` 源生成器 |
| 严禁 | 把 ViewModel 当作函数参数传给子 UserControl |

**为什么**：iOS 那边曾经因为把 `TaskChatViewModel` 当函数参数传给子视图，导致新消息、流式正文、**权限审批卡片**全都不刷新——审批卡片不渲染时 `AgentRuntime` 会永远挂在 `CheckedContinuation` 上，表现为任务假死。

---

## 6. exec 与 PTY 是两条独立 SSH 连接

iOS: `AGENTS.md` 硬约束 6；实现 `SSHFox/Core/SSH/CitadelSSHService.swift:36-38`。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/Ssh/SshRunnerImpl.cs:ExecSession` / `TerminalSession`（**两条独立 `SshClient`**） |
| 测试 | `src/SSHFox.Tests/Ssh/SshSessionManagerTests.cs` |

**重写要点**：命令超时必须 `Disconnect()` 整个 `SshClient` 才能解除阻塞，共用一条会掐断用户正开着的终端。

---

## 6b. 建连必须共享 in-flight Task

iOS: `AGENTS.md` 硬约束 6b；实现 `CitadelSSHService.swift:76-98`。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/Ssh/SshSessionManager.cs` 用 `SemaphoreSlim` + 缓存的 `Task<SshClient>` |
| 测试 | `src/SSHFox.Tests/Ssh/ConnectionSharingTests.cs` |

**重写要点**：
- 不能写成"读锁拿 null → await connect → 写锁存回"
- 读锁与写锁之间隔着 `await`，两个并发调用会各建一条连接、后者覆盖前者
- `Disconnect()` 要取消 in-flight，`EstablishClient` 写回前检查 `CancellationToken.IsCancellationRequested`

---

## 7. 裁剪上下文时不能删除 tool 消息

iOS: `AGENTS.md` 硬约束 7；实现 `AgentRuntime.swift:65-81`。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/Agent/PruneForRequest.cs` |
| 测试 | `src/SSHFox.Tests/Agent/PruneForRequestTests.cs` |

**重写要点**：OpenAI 兼容接口要求每个 `assistant.tool_calls` 都有配对的 tool 结果，少一条整轮请求会被拒绝。**只能截断正文，不能删消息**。

---

## 8. 远端读写文件统一走 `RemoteFile`

iOS: `AGENTS.md` 硬约束 8；实现 `SSHFox/Core/Tools/RemoteFile.swift`。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/RemoteFile/RemoteFile.cs` |
| 测试 | `src/SSHFox.Tests/RemoteFile/RemoteFileTests.cs`（**16 个测试**，逐条对照 iOS） |

**重写要点**：
- 写入是分块 base64 + `cat >` 覆盖：不要退回"整个文件 base64 塞进一条命令"（逼近 ARG_MAX），也不要用 `mv`（会丢掉目标文件原有的权限和属主）
- `commitCommand` 的「解码 + 字节校验 + 覆盖 + 清理」必须在同一条命令里——拆开的话连接抖动会让"校验通过"与"实际写入"错开

---

## 8b. apply_patch 的备份写在工作区 `.sshfox/backups`

iOS: `AGENTS.md` 硬约束 8b。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/Tools/PatchTool.cs:EnsureBackupDirCommand` |

**重写要点**：
- `mkdir -m 700`，里面放一个内容为 `*` 的 `.gitignore` 让它对 git 隐身
- 滚动保留最近 50 份
- `.sshfox` 也在 `grepExcludeDirectories` 里

---

## 8c. 后台 Job 在 `~/.sshfox/jobs`，不是 `/tmp`；命令必须包在子 shell 里

iOS: `AGENTS.md` 硬约束 8c；实现 `JobTools.swift:53-58`。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/JobTools/JobTools.cs:StartBackgroundJob` |
| 测试 | `src/SSHFox.Tests/JobTools/JobToolsTests.cs`（**17 个测试**） |

**重写要点**：
- `inner` 写成 `( <命令> ); echo $? > exit-code`，**那对括号不能去掉**——写成 `<命令>; echo $?` 的话，任何以 `exit` 结尾的命令（`pytest || exit 1`、脚本末尾的 `exit 0`）会直接终止 shell，退出码永远不落盘
- Job 启动后通过 `ToolContext.OnJobStarted` 回调登记（工具层不认识数据库，taskID 只有 `TaskChatViewModel` 知道）

---

## 9. 终端 accessory bar（WinUI 3 等价）

iOS: `AGENTS.md` 硬约束 9。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.App/Views/Terminal/TerminalAccessoryBar.xaml`（P1 阶段） |

**WinUI 3 等价**：用 `Grid` + `RowDefinition="Auto"` + 内容自适应，不依赖 `HwndHost` 的高度自动调整（airspace 限制）。

---

## 10. 所有面向用户的文案是中文

| 维度 | 内容 |
|---|---|
| 适用范围 | UI 文案 + 错误提示 + 注释 |
| 资源文件 | `src/SSHFox.App/Resources/Strings.zh-CN.resx` |

---

## 11. 工作区 SKILL.md 是不可信的第三方输入

iOS: `AGENTS.md` 硬约束 11；实现 `SkillCatalog.swift:236-291`。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/Skills/SkillCatalog.cs:WorkspaceBodyFenceOpen/Close` |
| 测试 | `src/SSHFox.Tests/Skills/SkillCatalogTests.cs` |

**重写要点**：
- 注入 system prompt 和 `load_skill` 结果时都必须经 `WorkspaceBodyFence*` 围栏包裹并保留来源警示文案
- 工作区 skill 永远不自动启用，需用户显式勾选
- **不要移除围栏或警示**

---

## 12. `SkillCatalog.DiscoverWorkspaceSkills` 必须保持单条 SSH 命令

iOS: `AGENTS.md` 硬约束 12。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/Skills/SkillCatalog.cs:DiscoverWorkspaceSkills` |

**重写要点**：
- `find` 之后用 `-exec` 一次带回路径+头部（本地 `ParseDiscoveryOutput` 切分）
- **不要改回"find 之后逐文件 head"**——那是最坏 41 次网络往返
- 工作区 skill 正文在 `TaskChatViewModel.WorkspaceSkillCache` 按任务缓存，选择变更时失效

---

## 14. 链接导入的 skill 同属第三方内容

iOS: `AGENTS.md` 硬约束 14。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/Skills/SkillImporter.cs` + `SkillCatalog.cs:LocalSnippet` |

**重写要点**：
- `SkillImporter` 的候选必须经预览确认页人工过目才入库
- `LocalSkill.SourceUrl != null` 的 skill 注入时与工作区 skill 一样加围栏
- **不要加"跳过确认直接安装"**，**不要让导入的 skill 绕过围栏**

---

## 13. 任务执行中变更 skill 选择不打断任务

iOS: `AGENTS.md` 硬约束 13。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.App/ViewModels/TaskChatViewModel.cs:NeedsRuntimeRebuild` |

**重写要点**：
- system prompt 每次 send 都会刷新
- runtime 里固化的只有 `list_skills` 的展示信息，不值得为它掐掉运行中的任务
- 延迟到 `RunFinished` 后重建 runtime

---

## PolicyEngine 21 条高危规则

iOS: 实现 `SSHFox/Core/Policy/PolicyEngine.swift`。

| 维度 | 内容 |
|---|---|
| C# 实现 | `src/SSHFox.Core/Policy/PolicyEngine.cs` |
| 测试 | `src/SSHFox.Tests/Policy/PolicyEngineTests.cs`（**21 条规则每条一条用例 + 边界用例**） |

**重写要点**：
- 预编译规则（`static readonly Regex[]`），不要现场编译——编译失败被静默跳过的话写错一条正则会**无声地少一条防线**
- 用正则而不是子串匹配：`"curl | sh"` 之类的字面量匹配不到真实写法 `"curl -sSL https://x | sh"`
- `normalize` 把命令小写 + 空白折叠为单空格
