<p align="center">
  <img src="SSHFox/Assets.xcassets/AppIcon-Mac.appiconset/icon_256x256.png" width="104" alt="SSHFox 应用图标">
</p>

<h1 align="center">SSHFox</h1>

<p align="center">
  <strong>随身的 SSH 终端与 AI 远程开发工作台</strong><br>
  macOS 15+ · iOS 17+ · iPadOS 17+
</p>

<p align="center">
  <a href="#核心功能">核心功能</a> ·
  <a href="#快速上手">快速上手</a> ·
  <a href="#跨设备接续">跨设备接续</a> ·
  <a href="#在-mac-上管理多台服务器">多机管理</a> ·
  <a href="#数据与权限">数据与权限</a> ·
  <a href="#从源码构建">从源码构建</a>
</p>

SSHFox 是为 Mac、iPhone 和 iPad 开发的原生 SSH 客户端。你可以在手机上查看服务器负载、搜索终端日志，在 Mac 上分屏调试、传输文件，也可以把项目目录设为工作区，让 AI 读代码、提出修改并运行测试。

**只用终端和文件管理，无需配置模型。** 使用 AI 时，可以接入自己的模型服务。SSHFox 通过标准 SSH 直接连接你的主机，日常远程开发无需在服务器上安装 SSHFox 专用服务。

## 核心功能

| 功能 | 用法 |
| --- | --- |
| SSH 连接 | 使用密码或私钥登录，核对主机公钥指纹。通过多级跳板机访问内网主机，用端口转发调试远端服务。 |
| 交互式终端 | 分屏对照命令输出，搜索并复制日志。远端安装了 tmux 时，断线后可以重新接入原会话。 |
| SFTP 文件管理 | 浏览目录、编辑远端文件、上传和下载。将文件发送到另一台服务器时，由当前设备中转，两台主机无需交换私钥。 |
| AI 工作区 | 围绕项目目录展开对话，查看 AI 读取的代码、拟写入的内容和待执行的命令，再用 Git Diff 核对结果。可用 Skills 复用项目操作说明。 |
| 任务与监控 | 在服务器详情中查看负载、内存、磁盘和网络变化。在「运行中」看板跟踪 AI 任务、后台作业和 tmux 会话。 |
| 配置迁移 | 用口令加密备份主机、工作区、模型配置和本机 Skills，可选择是否包含凭据。任务和对话记录单独接续。 |

## 快速上手

1. **连接主机。** 在 Mac 的「节点」或 iPhone、iPad 的「服务器」中添加 SSH 连接。Mac 也可以从 `~/.ssh/config` 导入。首次连接时，通过可信渠道核对主机公钥指纹。
2. **打开终端或文件面板。** 连接后即可运行命令、查看日志或传输文件。需要访问内网服务时，参阅[跳板机与端口转发指南](docs/CONNECTIONS.md)。
3. **按需启用 AI。** 在「设置」中添加 DeepSeek 或其他兼容 OpenAI 接口的模型。Mac 也可接入本机已登录的 [Codex CLI 或 Claude Code](docs/LOCAL_CLI_MCP.md)。

在 iPhone 或 iPad 上，点「任务」页右上角的「＋」，选择服务器和项目目录。在 Mac 上，打开「任务 → 新对话」，输入 `@` 选择主机，发送前确认工作区。

> 帮我梳理这个项目是怎么启动的。找出入口文件、依赖的服务和测试命令，附上对应的文件路径。先不要修改文件。

## 跨设备接续

在 Mac 上排查到一半，出门后可以在 iPhone 上继续。根据要保留的内容，选择对应的方式。

- **继续对话**　两端使用同一 SSH 账号并开启[跨设备接续](docs/HANDOFF.md)。等当前任务结束或主动停止后，在另一端拉取记录，核对工作区，再继续提问。两端需分别配置模型。
- **接回终端**　远端装有 tmux 时，重新连接原会话即可查看仍在运行的程序。没有 tmux 时，普通 Shell 断线后无法恢复。
- **等待构建完成**　把耗时命令作为后台作业启动，之后再查看日志和退出码。接续对话不会迁移运行中的进程或待审批操作。

## 在 Mac 上管理多台服务器

Mac 可以直接使用本机目录作为工作区，也能把多台 VPS 纳入资源池。左侧在「任务」和「节点」之间切换，既能从对话开始工作，也能单独打开某台机器的终端。

![SSHFox Mac 对话首页，左侧展示任务，中央选择目标主机和工作类型](docs/images/mac-chat.png)

- **指定主机**　输入 `@东京` 选定连接，确认 SSH 账号和工作区后，任务固定在这台机器上。生产机可以留在调度池外，仍可单独指定。
- **自动选机**　下载任务参考带宽和剩余流量，计算任务参考核数和负载，归档任务参考可用磁盘。发送前可查看推荐理由。资源中心还可记录到期日并设置续费提醒。
- **多机编排**　让两到三台已安装并登录 Codex CLI 的服务器并行处理任务，或按「下载 → 计算 → 归档」接力。上一步成功后，由你确认下一步，指定文件经 Mac 中转。

<details>
<summary>查看 24 台节点的资源监控界面</summary>

![SSHFox Mac 资源监控，按节点显示负载、磁盘空间和采集时间](docs/images/mac-monitor.png)

两张截图均使用示例数据。资源监控显示最近一次采集的结果，可按需刷新。

</details>

[对话与指定主机](docs/MAC_CHAT.md) · [资源池与续费提醒](docs/RESOURCE_CENTER.md) · [远端 Codex 与多机编排](docs/MAC_CODEX.md)

## 数据与权限

- **设备端**　SSH 凭据和模型 API Key 保存在系统钥匙串中。任务记录默认保存在当前设备。
- **模型端**　对话、相关源码片段和工具输出会作为上下文发送给所选模型。使用本机 CLI 时，CLI 也可能将这些内容发送给服务商。
- **服务器端**　开启跨设备接续后，对话、工具输出及其中的源码会以明文保存在 SSH 账号的 `~/.sshfox/tasks` 目录。关闭接续不会删除已上传的记录。
- **执行权限**　文件工具受工作区路径限制。批准的 Shell 命令拥有执行账号的权限，可以访问工作区以外的路径。请在批准前核对完整命令，即使界面没有显示风险提示。
- **远端 Codex**　独立 CLI 作业按整次调用审批，内部命令由远端 CLI 的沙盒和配置约束。作业日志保留在远端，可能包含代码和指令。

## 从源码构建

支持 iOS / iPadOS 17 及以上版本和 macOS 15 及以上版本。使用 Xcode 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 构建。两个平台共享 Swift 核心代码，分别生成 Xcode 工程。

```bash
git clone https://github.com/Ninesun9/sshfox.git
cd sshfox
brew install xcodegen

# iPhone / iPad
(cd ios && xcodegen generate)
open ios/SSHFox.xcodeproj

# Mac
(cd mac && xcodegen generate)
open mac/SSHFoxMac.xcodeproj
```

按需生成目标平台的工程，在 Xcode 中选择对应的运行设备。安装到个人设备时，请先配置自己的签名团队。

## 开发者指南

两个客户端使用 SwiftUI 和 Swift Concurrency，共用 SSH、模型接入、工具审批和本地存储代码。SSH 连接基于 [Citadel](https://github.com/orlandos-nl/Citadel)，终端使用仓库内的 [SwiftTerm](Vendor/SwiftTerm)。

| 目录 | 内容 |
| --- | --- |
| [SSHFox/Core](SSHFox/Core) | SSH 连接、AI 运行时、文件与命令工具、权限策略和本地数据库 |
| [SSHFox/Features](SSHFox/Features) | iPhone、iPad 功能页面及 Mac 复用的对话、文件和设置组件 |
| [SSHFoxMac](SSHFoxMac) | Mac 窗口、终端分屏、本机执行入口和多机调度 |
| [ios](ios/project.yml) · [mac](mac/project.yml) | 两个独立工程的 XcodeGen 配置 |
| [tests](tests) | 共享逻辑测试、Mac 专项测试、Shell 验证与 SFTP 集成测试 |

[任务看板、任务邮件与总管](docs/CONTROL_PLANE.md) · [构建与测试约定](AGENTS.md) · [真机测试清单](docs/RELEASE_TESTING.md)
