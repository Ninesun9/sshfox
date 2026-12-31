<p align="center">
  <img src="SSHFox/Assets.xcassets/AppIcon-Mac.appiconset/icon_256x256.png" width="96" alt="SSHFox">
</p>

<h1 align="center">SSHFox</h1>

<p align="center">简体中文 · <a href="README.en.md">English</a></p>
<p align="center">
  <a href="https://github.com/Ninesun9/sshfox/tree/mac">Mac · iPhone · iPad</a> ·
  <a href="https://github.com/Ninesun9/sshfox/tree/windows">Windows</a>
</p>

SSHFox 把 AI 对话、SSH 终端、文件传输和后台作业放在同一个工作台。你可以只用一台主机，也可以根据任务需要选择计算、网络和存储资源。终端与 SFTP 可以独立使用，AI 功能由你选择模型服务。

| 选择版本 | 适合的工作 | 源码 |
| --- | --- | --- |
| Mac、iPhone、iPad | 在 Mac 上检查代码和运行测试，出门后用手机接续对话、查看远端进度 | [mac](https://github.com/Ninesun9/sshfox/tree/mac) · SwiftUI |
| Windows | 按企业项目授权节点，让 AI 比较路径、复核作业结果，给重要文件保存多份副本 | [windows](https://github.com/Ninesun9/sshfox/tree/windows) · Go + Wails |

两个分支独立构建。当前页面介绍 **Apple 版**。跨设备对话接续目前限 Apple 端。

## 在 Mac 上开始，在手机上跟进

假设你要接手一个陌生的项目。先在 Mac 上选择本机目录或远端工作区，再把目标写进对话框。

> 找到项目的启动入口、依赖和测试命令，列出依据的文件路径。先只读检查，等我确认后再运行测试。

![Mac 任务页，左侧为任务与节点，中央选择工作区和工作类型](docs/images/mac-chat.png)

1. **选定环境。** 在「节点」添加主机，或从 `~/.ssh/config` 导入。首次连接先通过可信渠道核对主机指纹。Mac 的「任务 → 新对话」可用 `@` 指定主机。
2. **给助手划定范围。** 在设置中添加 DeepSeek 或兼容 OpenAI 接口的服务。Mac 也能使用本机已登录的 [Codex CLI 或 Claude Code](docs/LOCAL_CLI_MCP.md)。确认工作目录，检查拟写入的内容和完整命令。
3. **检查结果。** 用 Git Diff 审阅修改，在分屏终端对照日志。耗时构建可作为后台作业运行，之后从「运行中」核对退出码和输出。

在 iPhone 或 iPad 上，从「服务器」建立连接，或在「任务」页点「＋」选择服务器和目录。需要从 Mac 继续工作时，先判断要接回什么。

| 希望继续的内容 | 使用方式 |
| --- | --- |
| AI 对话 | 使用同一 SSH 账号，两端分别配置模型并开启[跨设备接续](docs/HANDOFF.md)。原任务结束或停止后，再在另一端拉取记录。 |
| 交互式会话 | 在远端使用 tmux，重连后接回原会话。普通 Shell 断线后无法靠同步对话恢复。 |
| 长时间运行的命令 | 使用后台作业，稍后查看日志和退出码。待审批操作不会随对话迁移。 |

## 手头有多台机器时

Mac 的[资源中心](docs/RESOURCE_CENTER.md)可以按任务推荐主机。计算看核数和负载，下载参考带宽与流量，归档关注可用磁盘。生产机可以移出自动调度池，保留手动访问。

![Mac 资源监控，按节点展示负载、磁盘和采样时间](docs/images/mac-monitor.png)

需要多机接力时，可让两到三台已配置并登录 Codex CLI 的服务器并行工作，或按下载、计算、归档依次执行。接力时先检查上一步结果，再确认下一步。指定文件由 Mac 中转。详见[远端 Codex 作业](docs/MAC_CODEX.md)。

## 数据和权限

- SSH 凭据与模型密钥保存在系统钥匙串。模型服务可能收到对话、相关源码和工具输出，使用本机 CLI 也要考虑其服务商的数据处理方式。
- 开启接续后，远端账号的 `~/.sshfox/tasks` 会保存明文对话和工具输出。关闭接续不会清除已经上传的内容。
- 文件工具有工作区边界，获批的 Shell 命令具有执行账号的权限。核对命令涉及的实际目录、主机和账号后再批准。

## 从源码运行

支持 macOS 15+、iOS 17+ 和 iPadOS 17+。在 Mac 上安装 Xcode 与 [XcodeGen](https://github.com/yonaskolb/XcodeGen)，按目标平台生成工程。

```bash
git clone --branch mac https://github.com/Ninesun9/sshfox.git sshfox-mac
cd sshfox-mac
brew install xcodegen

# Mac
(cd mac && xcodegen generate)
open mac/SSHFoxMac.xcodeproj

# iPhone 和 iPad
(cd ios && xcodegen generate)
open ios/SSHFox.xcodeproj
```

在 Xcode 中选择设备和签名团队。两个工程共用 [Swift 核心](SSHFox/Core)，Mac 窗口与调度逻辑在 [SSHFoxMac](SSHFoxMac)，移动端和复用组件在 [Features](SSHFox/Features)。工程配置请修改 [mac/project.yml](mac/project.yml) 或 [ios/project.yml](ios/project.yml)。

[跳板机与端口转发](docs/CONNECTIONS.md) · [任务看板](docs/CONTROL_PLANE.md) · [Skills 示例](docs/SKILLS_EXAMPLE.md) · [测试指南](docs/RELEASE_TESTING.md) · [开发约定](AGENTS.md)
