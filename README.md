# SSHFox Windows

iOS / Android 之外的第三个端。WinUI 3 + .NET 8 + SSH.NET。

> **当前状态**：M0（基础设施就绪）→ M1（SSH 试水）等用户装好 VS 2022 后启动。

## 文档

- [可行性调研](docs/FEASIBILITY.md) — 选型、架构、工作量、风险
- [硬约束](docs/HARDWARE.md) — **iOS 硬约束 1-14 的 C# 映射表**（每条对应 C# 文件路径 + xUnit 测试路径）
- [路线图](docs/ROADMAP.md) — M1-M6 里程碑

## 目录结构

```
sshfoxwin/
├── src/
│   ├── SSHFox.Core/        # 纯 .NET 8 库（无 UI 依赖）
│   ├── SSHFox.App/         # WinUI 3 桌面应用（M1 后建）
│   └── SSHFox.Tests/       # xUnit 测试（M1 后建）
├── samples/shell/          # 复制自 iOS 仓库的 run_tests.sh（真 shell 验证）
├── docs/                   # 可行性 / 硬约束 / 路线
├── README.md
├── Directory.Build.props   # （M1 后建）
└── SSHFox.sln              # （M1 后建）
```

## 开工前清单

按 `docs/FEASIBILITY.md` §10：

- [x] 仓库已建（`D:\code\SSHFOX\sshfoxwin\`）
- [x] 文档骨架已建（`docs/`, `samples/shell/`）
- [ ] **装 .NET 8 SDK**（侧边装，不与 .NET 10 冲突；命令见下文）
- [ ] **装 VS 2022 Community 17.10+**（用户自装）
  - 工作负载勾选：".NET 桌面开发" + "Windows App SDK C# 模板"
- [ ] 装好 VS 后，AI 会建 `SSHFox.sln` + `src/SSHFox.Core` + `src/SSHFox.Tests` 并跑通空 xUnit
- [ ] 然后 M1：在 Core 里写 `SshRunnerImpl` 调通 SSH.NET

## 装 .NET 8 SDK 的命令

```powershell
# 推荐：winget 一行装（与现有 .NET 10 并存）
winget install Microsoft.DotNet.SDK.8

# 装完验证
dotnet --list-sdks
# 期望看到两行：10.0.x 和 8.0.x
```

如果 winget 不可用，去 https://dotnet.microsoft.com/download/dotnet/8.0 下载 `dotnet-sdk-8.0.x-win-x64.exe` 装即可。

## 与 iOS / Android 的关系

- **不复用** iOS Swift 源码——语言不通
- **不复用** Android Kotlin core——IKVM 转译成本 > 重写成本
- **行为规约复用**：iOS 端 `AGENTS.md` 的"硬约束 1-14" + `PolicyEngine` 21 条规则作为规约，C# 端**逐条重写并配 xUnit 测试**，断言照搬 iOS 的 `PathGuardTests.swift` 等

## 计划技术栈

- WinUI 3 + .NET 8（unpackaged 自包含单 exe）
- SSH.NET（Renci.SshNet）
- DiffPlex
- xUnit + FluentAssertions
- CommunityToolkit.Mvvm
