# SSHFox Windows 路线图

> M0 已经完成（仓库 + 文档骨架）。M1 开始动键盘。

## M0：基础设施就绪 ✅

- [x] `D:\code\SSHFOX\sshfoxwin\` 独立 git 仓库
- [x] 目录结构（`src/SSHFox.Core`、`App`、`Tests`、`samples/shell`、`docs`）
- [x] `.gitignore`
- [x] `README.md` 装环境指南
- [x] `docs/FEASIBILITY.md`（可行性调研）
- [x] `docs/HARDWARE.md`（硬约束 C# 映射表，**每天写代码时翻**）
- [x] `docs/ROADMAP.md`（本文件）

## M1：SSH 试水（1 周）

**目标**：建空解决方案 + 写 `SshRunnerImpl` + 跑通真实 SSH 连接。

### 第 1-2 天：环境

- [ ] **用户**：装 VS 2022 Community 17.10+
  - 工作负载：".NET 桌面开发" + "Windows App SDK C# 模板"
- [ ] **用户**：装 .NET 8 SDK（`winget install Microsoft.DotNet.SDK.8`）
- [ ] AI：建 `SSHFox.sln` + `src/SSHFox.Core`（`net8.0` class library）+ `src/SSHFox.Tests`（`net8.0` xUnit）
- [ ] AI：在 `Directory.Build.props` 配 `LangVersion=latest`、`Nullable=enable`
- [ ] AI：跑通空 xUnit（一个永远绿的 `Assert.True(true)`）

### 第 3-4 天：SSH.NET 试水

- [ ] AI：在 `SSHFox.Core` 装 `SSH.NET` 包
- [ ] AI：建 `src/SSHFox.Core/Ssh/ISshRunner.cs` 接口（对应 iOS `SSHService` 协议）
- [ ] AI：建 `src/SSHFox.Core/Ssh/SshRunnerImpl.cs` —— 调 SSH.NET 跑通**最简 exec**：
  - 接收 `SSHHost`（地址/端口/用户名/auth method）+ `secret`（密码或私钥字符串）
  - 提供 `Task<CommandResult> RunAsync(string command, string? cwd, TimeSpan timeout)`
  - 处理 host key 校验（**TOFU 首次接受并捕获**）
- [ ] AI：写一个控制台测试程序 `samples/SshSmoke/Program.cs`，读硬编码配置 → 跑 `echo hello && pwd` → 打 stdout + exitCode
- [ ] AI：跑通

### 第 5 天：iOS 设计模式移植

- [ ] AI：建 `src/SSHFox.Core/Ssh/SshSessionManager.cs`，实现：
  - **两条独立连接**（exec + terminal）
  - **in-flight Task 共享**（`SemaphoreSlim` + 缓存 `Task<SshClient>`）
  - **退出码 nonce 标记**（`__SSHFOX_EXIT_<nonce>:<code>__`）
- [ ] AI：写 `src/SSHFox.Tests/Ssh/ConnectionSharingTests.cs`，覆盖：
  - 两个并发 `RunAsync` 共享同一条 SSH 连接
  - `Disconnect()` 取消 in-flight
  - 退出码解析不混淆 nonce 不同的命令

### 第 6-7 天：shell 套件复核 + 集成测试

- [ ] AI：把 iOS 的 `tests/shell/run_tests.sh` 复制到 `samples/shell/`
- [ ] 用户：在 WSL / Git Bash 里跑 `samples/shell/run_tests.sh` 44 项
- [ ] AI：写 `src/SSHFox.Tests/Ssh/SshRunnerIntegrationTests.cs`（**只在本机有 SSH 主机时才跑**，CI 跳过）
- [ ] AI：写**进度报告**到 `docs/M1_REPORT.md`：哪些假设通过、哪些坑真实存在、哪些需要改设计

### M1 通过标准

- [ ] `dotnet test` 跑通（含集成测试）
- [ ] 控制台 smoke 程序能从真实 SSH 主机拿到 `pwd` 输出 + exit code
- [ ] iOS `CitadelSSHService.swift` 的 5 个关键设计模式在 C# 端全部有对应测试

**如果 M1 第 3 天卡死**（如 SSH.NET ED25519 私钥解析失败）→ 立即评估替换方案（libssh-net / 直接 P/Invoke libssh），不无限调试。

---

## M2：核心安全逻辑（2 周）

- [ ] PathGuard（C# 重写）+ 25 个 xUnit 测试
- [ ] RemoteFile（C# 重写）+ 16 个 xUnit 测试
- [ ] JobTools（C# 重写）+ 17 个 xUnit 测试
- [ ] PolicyEngine（C# 重写）+ 21 条规则测试
- [ ] StreamDecoder（C# 重写）+ 10 个 xUnit 测试
- [ ] Domain Models（SSHHost / TaskRecord / JobRecord / ProviderMessage）
- [ ] Persistence（JSON 存储 + DPAPI 加密 + 迁移）

**M2 通过标准**：`dotnet test src/SSHFox.Core` 全绿，且**逐条对照 iOS 25+16+17+8+10 个测试**（断言内容相同）。

---

## M3：模型层 + Agent（1 周）

- [ ] OpenAI SSE HTTP 客户端
- [ ] ModelProvider
- [ ] AgentRuntime（多轮工具循环 + 上下文裁剪 + 修复 dangling tool calls）
- [ ] SystemPrompt（含 Skills 注入与围栏）

---

## M4：UI 骨架 + 4 页（2-3 周）

- [ ] AppShell.xaml（NavigationView + Mica 背景）
- [ ] ServerListView（首）—— **不发 SSH 请求**
- [ ] ServerDetailView（含监控 2 秒轮询）
- [ ] TaskListView + TaskChatView（**流式聊天，ItemsRepeater**）
- [ ] SettingsView（DPAPI + Windows Hello）
- [ ] SkillsView + SkillImportView
- [ ] OnboardingView

---

## M5：终端 + Diff（1 周）

- [ ] Terminal 视图（ConPTY + 自渲染 / 用 EasyWindowsTerminalControl.WinUI）
- [ ] DiffView（DiffPlex 算 + 自渲染）

---

## M6：打包 + 打磨（1 周）

- [ ] 自包含 unpackaged 单 exe
- [ ] Inno Setup 安装器
- [ ] 错误处理、动画、转场
- [ ] CI（GitHub Actions：跑 core 测试 + Win 11 集成测试）

---

## 不做（V1 之前）

- ❌ 自建后端
- ❌ 账户系统 / 云同步
- ❌ 多人协作
- ❌ 自带更新器
- ❌ 终端高级功能（vi / tmux / kitty graphics）
- ❌ ARM64 单独构建
