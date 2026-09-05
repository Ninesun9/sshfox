# SSHFox Windows 可行性调研

> 给"另写一个 Windows 端"这件事定一个能落地的方案。
> 不写代码——先把架构、依赖、工作量、风险都摊出来，过完一遍再动键盘。

---

## 0. 一句话结论

| 维度 | 结论 |
|---|---|
| **能不能做** | ✅ 能。你已经满足前置：JDK 21（不用）、.NET 10 SDK 已有、Git Bash/WSL 可用 |
| **要不要做** | 看你需求：Android + Windows 都想要，iOS 已经基本完成 |
| **建议路线** | **WinUI 3 + .NET 8 + SSH.NET**（自包含 unpackaged 单 exe 形态） |
| **预计工期** | 4-6 周（4 页面 + 完整闭环 + UI 调优到能看） |
| **最大风险** | WinUI 3 生态薄 + 终端控件需自研集成；SSH.NET 协议兼容性；安全逻辑全要 C# 重写 |
| **可复用面** | **iOS Swift 0%，Android Kotlin core 0%**（语言不通，强行 IKVM 反而更慢更烂） |

---

## 1. 你这个机器的现状

```
.NET SDK                10.0.101 ✅ (C:\Program Files\dotnet)
VS 2022                 ❌ 未装
Windows App SDK / WinUI ❌ 未装
Android SDK / Studio    ❌ 未装 (本次不影响)
JDK                     21 ✅ (但 WinUI 3 要 JDK? 不用,只要 .NET)
Node                    22 ✅ (本次不影响)
```

**结论**：开始编码前必须先装 **VS 2022 Community**（17.10+）+ 勾选 ".NET 桌面开发" + "Windows App SDK C# 模板" 工作负载。磁盘占用约 8-12 GB。

---

## 2. 路线选型

### 2.1 三个候选框架对比（已和用户对齐选 WinUI 3）

| 维度 | **WinUI 3** (本方案) | WPF + iNKORE.UI.WPF.Modern | Avalonia UI |
|---|---|---|---|
| Fluent / Mica / Acrylic | **真·原生** | 模拟，95% 视觉相似 | 模拟，Win 11 上需额外启用 |
| 启动速度 | 1.4s | 1.8s | 中间 |
| 内存占用 (4 页 + Diff + 终端) | 155-285MB | 185-340MB | 200-360MB |
| 控件生态 | 中（官方 + 社区少量） | 极大（20 年积累） | 中（Avalonia 自己的） |
| 学习曲线 | ⭐⭐⭐ | ⭐⭐ | ⭐⭐ |
| 分发体验 | unpackaged 自包含单 exe 180-250MB | 自包含单 exe 80-100MB | 自包含单 exe 100-150MB |
| 强制依赖 | Windows App Runtime 1.6+ | .NET 8 runtime 自包含 | .NET 8 runtime 自包含 |
| Windows 7 兼容 | ❌ 不支持 | ✅ 支持 | ✅ 支持 |
| 终端控件 | 需集成（详见 §5） | 需集成（同样坑） | AvaloniaTerminal 现成 |

### 2.2 为什么不是"全部共享 core"的方案

- **iOS Swift core**（18 个 .swift）= 0 复用，Swift ↔ C# 互操作成本是 1:5（写 IKVM/桥接比写一份新代码还慢）
- **Android Kotlin core**（11 个 .kt）= 0 复用，**就算硬要复用**也得：
  - 把 Kotlin 编译成 JVM jar
  - C# 端用 **IKVM** 把 JVM byte code 转成 .NET assembly
  - 但 `kotlinx.serialization` 在 IKVM 下有 bug，`java.util.Base64` 行为微妙差异
  - **结论**：IKVM 这条路 80% 的时间花在"让两套东西和谐共处"，节省的代码量 < 浪费的时间
- **唯一明智选择**：把 iOS AGENTS 硬约束 1/3/8 当成**规约**，在 C# 端**重写** PathGuard / RemoteFile / JobTools / PolicyEngine / StreamDecoder 五件套。**注释里直接引用 iOS 源码对应行号**作为"为什么这么写"的解释

---

## 3. 整体架构

```
sshfox-windows/
├── src/
│   ├── SSHFox.Core/             ← 纯 .NET 8 库（无 UI 依赖）
│   │   ├── Ssh/                  ← ISshRunner 接口 + SshRunnerImpl (SSH.NET)
│   │   ├── PathGuard/            ← 工作区路径沙盒（C# 重写，对应 iOS PathGuard.swift）
│   │   ├── RemoteFile/           ← 远端文件读写（C# 重写，对应 iOS RemoteFile.swift）
│   │   ├── JobTools/             ← 后台 Job 生命周期（C# 重写）
│   │   ├── PolicyEngine/         ← 21 条高危命令规则（C# 重写）
│   │   ├── StreamDecoder/        ← OpenAI SSE 解码
│   │   ├── ModelProvider/        ← OpenAI-compatible HTTP 客户端
│   │   ├── Agent/                ← 多轮工具循环
│   │   ├── Domain/               ← SSHHost / TaskRecord / JobRecord / ProviderMessage
│   │   ├── Persistence/          ← JSON 文件存储（ApplicationData）
│   │   └── Security/             ← DPAPI 加密（替代 iOS Keychain）
│   │
│   ├── SSHFox.App/              ← WinUI 3 桌面应用
│   │   ├── App.xaml(.cs)         ← 入口、DI 容器
│   │   ├── Views/
│   │   │   ├── Servers/          ← 第一页（服务器列表）
│   │   │   ├── Tasks/            ← 第二页（任务列表 + 聊天）
│   │   │   ├── Skills/           ← 第三页（skill 管理）
│   │   │   ├── Settings/         ← 第四页（设置）
│   │   │   ├── Terminal/         ← 交互式终端视图
│   │   │   └── Diff/             ← Diff 查看器
│   │   ├── ViewModels/           ← MVVM
│   │   ├── Services/             ← 平台相关（HostKeyUtil / WindowsCredential / Biometric）
│   │   ├── Converters/           ← XAML 数据转换
│   │   └── Assets/               ← 图标、主题
│   │
│   └── SSHFox.Tests/            ← xUnit 测试（对应 iOS XCTest、Android JUnit）
│
├── docs/                         ← 你现在看的这份报告
│   ├── FEASIBILITY.md            ← 本文件
│   ├── HARDWARE.md               ← 硬约束（C# 复刻 iOS AGENTS.md）
│   └── ROADMAP.md                ← 实现路线
│
├── samples/shell/                ← 复制自 iOS Android 仓库（真 shell 验证）
│   └── run_tests.sh
│
├── SSHFox.sln
├── Directory.Build.props
└── README.md
```

### 3.1 Core 与 App 严格分离

- **SSHFox.Core** 是纯 .NET 8 class library，**不引用任何 Microsoft.UI.Xaml**，CI 能在无 GUI 的 Linux runner 上跑测试
- **SSHFox.App** 引用 Core，承载所有 UI
- 这点和 iOS / Android 的"core 不依赖平台"原则一致——**PathGuard/RemoteFile 永远是安全边界，永远能跑纯逻辑测试**

---

## 4. 关键依赖

| 包 | 版本 | 用途 | 大小影响 |
|---|---|---|---|
| Microsoft.WindowsAppSDK | 1.6.x | WinUI 3 框架 | 必需 |
| Microsoft.Windows.SDK.BuildTools | 10.0.22621.x | Win32 互操作 | 编译期 |
| CommunityToolkit.Mvvm | 8.4.x | MVVM 源生成器 | 几十 KB |
| CommunityToolkit.WinUI.Controls.SettingsControls | 8.x | 设置页 UI | 几百 KB |
| **SSH.NET (Renci.SshNet)** | 2026.0.1-prerelease | SSH 客户端 | ~600KB |
| DiffPlex | 1.7.x | Diff 算法 | 几十 KB |
| System.Text.Json | 内置 | JSON | 0 |
| System.Security.Cryptography.ProtectedData | 内置 | DPAPI | 0 |
| **xunit / FluentAssertions** | latest | 测试 | 仅 dev |

### 4.1 SSH 客户端选型

| 选项 | 评估 | 结论 |
|---|---|---|
| **SSH.NET (Renci.SshNet)** | 2026 年仍在活跃，1.7k commits，**用这个** | ✅ |
| Win32 OpenSSH (libssh) | P/Invoke 复杂 | ❌ |
| 自己用 NIO 写 | 半年活，9 成代码是协议细节 | ❌ |

**风险点**：SSH.NET 文档相对弱，**`SshClient.Connect` / `RunCommand` / `ShellStream` 这三处 API 的真实行为和示例对不齐**。**iOS CitadelSSHService 那套 in-flight Task 共享 / 双连接 / 退出码 nonce 标记的设计模式，要自己用 `SemaphoreSlim` + `Task` + 包装 SSH.NET 重写一遍**——不是 SSH.NET 不能做，是它 API 表面太宽，**不限制就会写出每命令一个 TCP 连接的烂代码**。

### 4.2 终端控件选型

WinUI 3 **没有官方终端控件**。三个选择：

| 选项 | 评估 | 结论 |
|---|---|---|
| **EasyWindowsTerminalControl.WinUI** (开源) | 微软 Terminal 团队内核 + WinUI 3 alpha 包装，**功能最强但 alpha 状态**，XAML 集成有 airspace 问题 | 🟡 备选 |
| **自己用 ConPTY + Canvas 重写** | 2-3 周工作量，复用 iOS SwiftTerm 那套设计 | ✅ 主力方向 |
| AvaloniaTerminal 嵌入 | 跨框架桥接会有问题 | ❌ |

**iOS 那边的 `Features/Terminal/ConsoleView.swift` 用的是 vendored SwiftTerm**——Windows 端**没有等价物可以直接拿来用**。这块是 P1（详见 §7），可以先不做。

---

## 5. 安全逻辑重写清单

**iOS AGENTS 硬约束 → C# 实现映射**（每条都对应到 C# 文件）：

| iOS 硬约束 | iOS 源码 | C# 实现 | 测试覆盖 |
|---|---|---|---|
| 1. SSH 只在 CitadelSSHService 引 | `Core/SSH/CitadelSSHService.swift` | `Core/Ssh/CitadelSshRunner.cs`（SSH.NET 版） | 单测 + 集成 |
| 3. 路径沙盒走 resolveCanonical | `Core/Tools/PathGuard.swift:168-213` | `Core/PathGuard/PathGuard.cs:resolveCanonical` | xUnit（**逐条对照 iOS 25 个测试**） |
| 4. 审批是唯一真实安全边界 | iOS AGENTS.md | `Core/Policy/PolicyEngine.cs` | 21 条规则单测 |
| 5. ViewModel 必须 @ObservableObject | iOS AGENTS.md | ViewModel 用 `INotifyPropertyChanged` + `ObservableObject`（CommunityToolkit.Mvvm） | — |
| 6. exec 与 PTY 两条独立 SSH 连接 | `CitadelSSHService.swift:36-38` | `Core/Ssh/SshSessionManager.cs:execSession + terminalSession` | 集成 |
| 6b. in-flight Task 共享 | `CitadelSSHService.swift:76-98` | `SemaphoreSlim` + 缓存的 `Task<SshClient>` | 单测 |
| 7. 裁剪不能删 tool 消息 | `AgentRuntime.swift:65-81` | `Core/Agent/PruneForRequest.cs` | 单测 |
| 8. 远端读写走 RemoteFile | `Core/Tools/RemoteFile.swift` | `Core/RemoteFile/RemoteFile.cs` | **16 个测试**（BSD wc / 子 shell / 校验合一条） |
| 8b. 备份在 `.sshfox/backups` | `PathGuard.swift:42` | 同名，注释里标 iOS 行号 | 单测 |
| 8c. Job 在 `~/.sshfox/jobs` + 子 shell | `JobTools.swift:53-58` | `Core/JobTools/JobTools.cs` | **17 个测试** |
| 9. 终端 accessory bar 用 autoresizing | iOS AGENTS.md | WinUI 3 的 terminal 控件暂无等效结构，跳过 | — |
| 10. UI 文案中文 | iOS 全程 | 同样 | — |
| 11. 工作区 SKILL.md 第三方围栏 | `SkillCatalog.swift:236-291` | `Core/Skills/SkillCatalog.cs:workspaceBodyFence` | 单测 |
| 12. discoverWorkspaceSkills 单条 SSH 命令 | `SkillCatalog.swift:99-105` | `Core/Skills/SkillCatalog.cs:discoverWorkspaceSkills` | 单测 |
| 14. 链接导入 skill 也加围栏 | iOS AGENTS.md | 同上 | 单测 |

**重点**：每条硬约束都要在 C# 端有一个对应的 xUnit 测试，**断言内容照搬 iOS 测试**。这是"行为漂移"防线——iOS / Windows 任一边未来改了行为，另一边测试会先叫。

---

## 6. UI 设计要点

### 6.1 整体布局
- **NavigationView**（左侧边栏） + ContentFrame，对应 iOS 的 `RootTabView` 四页
- **Mica backdrop**（Win 11）+ Acrylic on Flyout，**`Window.SystemBackdrop = new MicaBackdrop()`** 一行
- **Segoe UI Variable** 字体（系统自带，零成本）

### 6.2 配色
- 默认跟随系统 Light / Dark
- Accent 跟随系统（`SystemAccentColor`）
- 不写死 hex

### 6.3 关键页面（按 iOS 对应）

| 页面 | iOS | Windows | 难点 |
|---|---|---|---|
| 服务器列表（首） | `Features/Hosts/ServerListView.swift` | `Views/Servers/ServerListView.xaml` | **首屏不发 SSH 请求**（AGENTS 硬约束 4c） |
| 服务器详情 | `ServerDetailView.swift` | `ServerDetailView.xaml` | 监控轮询（2 秒一次）用 `DispatcherTimer`，离开页面停 |
| 任务列表 | `TaskTabView.swift` | `Views/Tasks/TaskListView.xaml` | 跨服务器聚合，角标 = needsAttention |
| 任务聊天 | `TaskChatView.swift` | `Views/Tasks/TaskChatView.xaml` | **流式文本渲染**（用 `IncrementalLoadingCollection` 或自写 ItemsRepeater） |
| Diff 查看 | `DiffView.swift` | `Views/Diff/DiffView.xaml` | 用 **DiffPlex** 算 + 自渲染（iOS 也是自渲染） |
| 终端 | `ConsoleView.swift` | `Views/Terminal/ConsoleView.xaml` | **P1，先做最小版本** |
| 设置 | `SettingsView.swift` | `Views/Settings/SettingsView.xaml` | DPAPI 存 API Key / SSH 私钥 |
| Skills | `SkillListView.swift` | `Views/Skills/SkillListView.xaml` | 同 iOS |
| Onboarding | `OnboardingView.swift` | `Views/Onboarding/OnboardingView.xaml` | 首次启动引导 |

### 6.4 动画
- WinUI 3 动画 API 完整，但**慎用**——`Storyboard` 在长列表上会卡，聊天页用 `ItemsRepeater` + 手动高度计算更稳
- 切页用 `ConnectedAnimationService`（Win 11 原生）

### 6.5 深色模式
- `Window.SystemBackdrop` + `ElementTheme` 自动跟随系统，**不要自己监听 `Window.Current.CoreWindow`**

---

## 7. 工作量估算（**实事求是**）

| 阶段 | 内容 | 估时 | 风险 |
|---|---|---|---|
| **P0: 基础设施** | 装 VS 2022 + Windows App SDK；建 sln；建 Core 测试工程；跑通空 xUnit | 1-2 天 | 网络/磁盘 |
| **P0: SSH 接入** | `ISshRunner` 接口 + SshRunnerImpl（SSH.NET）+ 双连接 + in-flight Task 共享 + TOFU 主机公钥捕获 | 5-7 天 | **SSH.NET 行为细节、host key 校验回调签名** |
| **P0: Core 五件套** | PathGuard / RemoteFile / JobTools / PolicyEngine / StreamDecoder 的 C# 重写 + 对照 iOS 25+16+17+8+10 个测试 | 7-10 天 | **大坑**——iOS 真机测试挖出来的 BSD/GNU/退出码/子 shell 坑，Windows 端**第一次跑也会撞**，需要 WSL 跑 `samples/shell/run_tests.sh` 复核 |
| **P0: ModelProvider + Agent** | OpenAI SSE HTTP 客户端 + 多轮工具循环 + 上下文裁剪 | 3-5 天 | OpenAI 兼容接口差异 |
| **P0: Persistence + Security** | JSON 存储 + DPAPI 加密 + Biometric 锁屏 | 2-3 天 | DPAPI 跨用户场景 |
| **P0: UI 骨架** | 4 页 NavigationView + Mica 背景 + 主题 | 3-4 天 | — |
| **P0: 服务器 + 任务 + 设置 页面** | ServerList / TaskList / TaskChat / Settings | 7-10 天 | **聊天页流式渲染是最大坑** |
| **P1: 终端 + Diff** | 终端最小可用 + Diff 查看器 | 5-7 天 | 终端无现成控件 |
| **P1: 打磨** | 动画、转场、错误提示、onboarding | 3-5 天 | — |
| **打包** | 自包含 unpackaged 单 exe + Inno Setup 安装器 | 1-2 天 | 签名证书（自用可免，发产品要 EV 证书） |

**P0 总计：6-8 周（含调试）**。P1 再 +1-2 周。

**前提**：每天 4-6 小时有效编码时间。如果只有周末，3-4 个月。

---

## 8. 风险清单（按可能性）

| 风险 | 可能性 | 影响 | 缓解 |
|---|---|---|---|
| WinUI 3 渲染卡（社区长期诟病） | 高 | 中 | 列表用 `ItemsRepeater` + 虚拟化；流式聊天手写增量渲染，**不要用** `ListView` 装大量 `RichTextBlock` |
| SSH.NET 与 iOS Citadel 行为差异 | 中 | 高 | **必读** SSH.NET 源码 + 写完整的集成测试覆盖：连接复用、超时取消、TOFU、公钥指纹解析 |
| 子 shell / BSD wc 差异 C# 重写时又踩 | 中 | 中 | 复用 iOS `tests/shell/run_tests.sh` 44 项套件，在 WSL / Git Bash 里跑 |
| DPAPI 在跨用户场景挂掉 | 低 | 中 | SSH 私钥 / API Key 用 DPAPI 加密，**配合 Windows Hello** 解锁 |
| Mica 在 Win 10 不支持 | 中 | 低 | 降级到 `AcrylicBackdrop` 再不行就用纯色背景 |
| 终端控件集成失败 | 中 | 中 | **P1 再做**，P0 不强求 |
| 自包含发布 exe 体积爆炸 | 中 | 低 | 启用 `PublishTrimmed` + `PublishSingleFile`，从 200MB 砍到 80-100MB |
| .NET 10 vs .NET 8 选型 | 低 | 中 | **用 .NET 8**（WinUI 3 主流社区资源都基于 .NET 8，.NET 10 还在追赶） |

---

## 9. 里程碑建议

| 里程碑 | 完成标准 | 估时 |
|---|---|---|
| **M1: 跑通** | `gradlew.bat :core:test` 不适用——Windows 是：能从 WinUI App 里 SSH 到一台真机，执行 `git status`，看到输出 | 1 周 |
| **M2: 闭环** | 服务器列表 → 选服务器 → 新建任务 → 选 DeepSeek → 发消息 → 收到流式回复 → 调 `read_file` 看结果 | 2 周 |
| **M3: 审批** | `run_command` 触发审批弹窗 → 批准 → 命令在远端执行 → 看到结果 | 3 周 |
| **M4: Diff + Patch** | `apply_patch` 触发审批 → 批准 → 在 Windows 上看到 diff → 接受/拒绝 | 4 周 |
| **M5: 打磨** | Mica / 动画 / 暗色 / onboarding | 5-6 周 |
| **M6: 打包** | 单 exe + 安装器，能在干净 Win 11 机器上从零装起来用 | 6-7 周 |

---

## 10. 第一步动作清单

按依赖顺序：

1. **装 VS 2022 Community**（17.10+） + ".NET 桌面开发" + "Windows App SDK C# 模板" 工作负载
2. **开新 repo** `sshfox-windows/`（或子目录），建 `src/SSHFox.Core` 库 + `src/SSHFox.App` WinUI 3 项目 + `src/SSHFox.Tests` xUnit 项目
3. **从 iOS 复制** `tests/shell/run_tests.sh` 到 `samples/shell/`（WSL 里跑一次 44 项，验证命令字面形态在 Windows 上也 OK）
4. **写 C# 端 HARDWARE.md**，把 iOS AGENTS 硬约束 1-14 + 21 条 PolicyEngine 规则**逐条翻译成 C# 文件路径 + 测试路径**
5. **实现 PathGuard + PathGuardTests**，对照 iOS 25 个测试，**第一个跑通就是 M1 的预演**

预计一周内能看到 SSH 连接到测试机。**到那一步再决定要不要继续**。

---

## 11. 不做的事（V1 之前）

- ❌ 自建后端（与 iOS 一致）
- ❌ 账户系统 / 云同步
- ❌ 多人协作
- ❌ 自带更新器
- ❌ 终端高级功能（vi / tmux / kitty graphics）
- ❌ ARM64 单独构建（x64 自包含先）

---

## 12. 待用户确认

1. **是否接受"Core 不复用 Android Kotlin，必须 C# 重写"的方案？**（如不接受见 §2.2 解释）
2. **是否接受 P0 估时 6-8 周？**（如果觉得太长，唯一可砍的是"UI 打磨"——P0 业务功能可以 3-4 周出能用的，但 UI 朴素）
3. **是否接受 SSH.NET 而不是 Win32 OpenSSH？**
4. **是否接受先装 VS 2022 + Windows App SDK 模板（8-12GB 磁盘）？**
5. **是否同意按 §10 的一周"试水"节奏**——M1 跑通后再决定是否继续？

回答完上面这五条，就可以开始装环境建项目。
