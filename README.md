# SSHFox

SSHFox 是一个纯 iPhone、本地优先、BYOK（用户自带 API Key）的远程 AI 开发工作台。

它通过标准 SSH 连接用户自己的 Mac mini、Linux 主机或云服务器，让用户用自然语言完成读取项目、搜索代码、修改文件、运行命令、查看测试结果和审查 Git Diff 等操作。

> Connect your server. Give AI a task. Review the result.

## 产品定位

SSHFox 不是传统 SSH 终端的简单换皮，也不是手机上的完整 IDE。它将移动端开发操作从“输入 Shell 命令”转换为“创建任务、审批操作、审查结果”。

核心原则：

- 纯手机端，不依赖 SSHFox 自建后端。
- 远程主机只需开启标准 SSH，不强制安装 Companion。
- 用户自带 DeepSeek 或其他兼容模型的 API Key。
- SSH 私钥、API Key 和任务记录保存在设备本地。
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

## 文档

- [完整产品设计](docs/PRODUCT_DESIGN.md)
- [技术架构](docs/TECHNICAL_ARCHITECTURE.md)
- [MVP 与开发路线](docs/MVP_ROADMAP.md)

## 暂定技术栈

- SwiftUI
- Swift Concurrency
- SwiftData 或 SQLite
- Keychain / LocalAuthentication
- SwiftNIO SSH 或经过验证的 SSH 实现
- OpenAI-compatible Model Provider
- 原生 Unified Diff 查看器
- SwiftTerm 交互式终端组件

## 当前状态

产品定义阶段。下一步是创建 iOS 工程并验证：SSH 连接、模型流式响应、工具调用和 Patch/Diff 闭环。
