# SSHFox

SSHFox 是面向 iPhone、iPad 和 Mac 的本地优先 AI 开发工作台。

它通过标准 SSH 连接用户自己的 Mac mini、Linux 主机或云服务器，让用户用自然语言完成读取项目、搜索代码、修改文件、运行命令、查看测试结果和审查 Git Diff 等操作。

> Connect your server. Give AI a task. Review the result.

## 产品定位

SSHFox 不是传统 SSH 终端的简单换皮，也不是手机上的完整 IDE。它将移动端开发操作从“输入 Shell 命令”转换为“创建任务、审批操作、审查结果”。

核心原则：

- 使用设备上的客户端，不依赖 SSHFox 自建后端。
- 远程主机只需开启标准 SSH，不强制安装 Companion。
- 可使用 DeepSeek 或其他兼容模型的 API Key，Mac 还支持本机 Codex 和 Claude Code CLI。
- 凭据保存在本机钥匙串。任务默认保存在本机，按主机开启接续后会把对话和工具输出同步到该服务器。
- 手机连接可以中断，但对话记录和任务状态必须可恢复。
- 所有危险操作都必须可见、可解释、可拒绝。
- 原始终端作为兼容和排障入口保留。

## 核心闭环

```text
连接 Mac mini
→ 选择项目目录
→ 描述开发任务
→ AI 读取和搜索代码
→ 用户批准修改
→ AI 应用 Patch 并运行测试
→ 用户在手机上审查 Diff
```

## 使用指南

- [本机 Codex、Claude Code 与只读 MCP](docs/LOCAL_CLI_MCP.md)
- [Mac 与 iPhone 任务接续、终端搜索和分屏](docs/HANDOFF.md)
- [跳板机、端口转发、远程编辑与断点续传](docs/CONNECTIONS.md)

## 文档

- [完整产品设计](docs/PRODUCT_DESIGN.md)
- [技术架构](docs/TECHNICAL_ARCHITECTURE.md)
- [MVP 与开发路线](docs/MVP_ROADMAP.md)

## 技术栈

- SwiftUI
- Swift Concurrency
- 本机 JSON 文件
- Keychain / LocalAuthentication
- Citadel / SwiftNIO SSH
- OpenAI-compatible Model Provider
- 原生 Unified Diff 查看器
- SwiftTerm 交互式终端组件

## 当前状态

工程由 XcodeGen 生成，两端各是一份独立的工程：`ios/project.yml` → `ios/SSHFox.xcodeproj`（iPhone），`mac/project.yml` → `mac/SSHFoxMac.xcodeproj`（Mac）。共享源码仍在仓库同一处，由两边按路径引用。在对应目录里运行 `xcodegen generate` 后即可在 Xcode 中打开。构建与测试方法见 [AGENTS.md](AGENTS.md)。
