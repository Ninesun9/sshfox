<p align="center">
  <img src="SSHFox/Assets.xcassets/AppIcon-Mac.appiconset/icon_256x256.png" width="104" alt="SSHFox 应用图标">
</p>

<h1 align="center">SSHFox</h1>

<p align="center">
  <strong>用对话管理服务器，按需调度多台 VPS。</strong><br>
  macOS · iPhone · iPad
</p>

<p align="center">
  <a href="#在-mac-上调度任务">多机调度</a> ·
  <a href="#快速上手">快速上手</a> ·
  <a href="#数据与权限">数据与权限</a> ·
  <a href="#从源码构建">从源码构建</a>
</p>

SSHFox 把 AI 对话、SSH 终端和 SFTP 文件管理放在同一个原生客户端里。连接你的开发机或 VPS，选用自己的模型，就能在对话里排查服务故障、修改代码和审查 Git Diff。普通对话无需在服务器上安装专用代理。

## 在 Mac 上调度任务

**知道要在哪台机器上操作，直接输入 `@`。**

> @东京 检查 Nginx 最近一小时的 502 错误，对照上游服务日志找出原因。先不要重启服务。

SSHFox 会显示目标主机、SSH 账号和工作区。确认后，这段对话就固定在该连接上。生产机可以留在调度池外，只有明确指定时才参与对话。

**只关心资源需求，交给 SSHFox 选机。**

> 找一个空间充足的工作区，把我接下来上传的日志按日期归档，保留原文件。

选择「归档」，填写所需空间。SSHFox 比较资源池中的可用磁盘，列出选机理由。选择「计算」会参考核数和负载，选择「下载」会参考配置的带宽和剩余流量。你可以在发送前核对工作区，在执行前逐条审批 Shell 命令。

![SSHFox Mac 对话首页](docs/images/mac-chat.png)

<details>
<summary>查看 24 个节点的资源监控示例</summary>

![按节点查看负载、磁盘空间和采集时间](docs/images/mac-monitor.png)

界面使用示例数据。快照由手动刷新或任务选机触发，不在后台轮询。

</details>

**需要多台机器协作时**，打开 [AI 编排](docs/MAC_CODEX.md)。可让两到三台服务器并行处理独立任务，或按「下载 → 计算 → 归档」接力。每台参与机器需已安装并登录 Codex CLI。接力时，上游成功后由你确认下一步，指定的文件经 Mac 中转，机器之间无需交换 SSH 私钥。

## 快速上手

先在「设置」中配置 DeepSeek 或其他兼容 OpenAI 接口的模型。Mac 也可以使用已登录的 [Codex CLI 或 Claude Code](docs/LOCAL_CLI_MCP.md)。首次连接时，请通过可信渠道核对服务器公钥指纹。

| 平台 | 连接主机 | 开始对话 |
| --- | --- | --- |
| Mac | 在「节点」添加服务器，或从 `~/.ssh/config` 导入 | 在「任务 → 新对话」中输入指令。按 `@` 选择连接，或使用自动选机。 |
| iPhone / iPad | 在「服务器」添加 SSH 连接 | 在「任务」页点「＋」，选择主机和项目目录后输入指令。 |

同一台机器可以有多个 SSH 登录入口。Mac 按地址、端口和跳板配置归组。域名、局域网地址默认不参与自动选机，可在「节点 → 其他连接」里右键加入。详见 [Mac 对话指南](docs/MAC_CHAT.md)。

## 更多工作方式

| 场景 | 可以做什么 |
| --- | --- |
| 多个项目同时推进 | 在「运行中」看板查看 AI 任务、后台作业和 tmux 会话。通过本机通知获知待审批操作和任务结果。 |
| 临时接手终端 | 打开交互式终端，搜索输出、分屏对照。远端装有 tmux 时，断线后可重新接入原会话。 |
| 访问内网与传输文件 | 通过多级跳板机连接内网主机，使用端口转发访问远端服务，通过 SFTP 编辑和传输文件。 |
| 换设备继续工作 | 在 Mac 和 iPhone 上为同一服务器开启接续。任务结束或停止后，可在另一台设备拉取对话并继续。 |
| 在 Mac 上开发 | 直接选择本机目录作为工作区，也可以通过只读 MCP 向本机客户端提供已授权主机的状态。 |

**断线后能继续什么？** 需要长时间运行的构建可以作为后台作业启动，或放在 tmux 会话中运行。服务器没有 tmux 时，终端会退回普通 shell，断线后无法恢复该会话。跨设备接续只转移任务记录，运行中的进程和待审批操作不会随之迁移。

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

## 深入了解

- [Mac 远端 Codex 与自动分配](docs/MAC_CODEX.md)
- [资源中心、AI 选机与续费提醒](docs/RESOURCE_CENTER.md)
- [跳板机、端口转发、远程编辑与断点续传](docs/CONNECTIONS.md)
- [跨设备接续、终端搜索与分屏快捷键](docs/HANDOFF.md)
- [Mac 本机 CLI 配置与只读 MCP 授权](docs/LOCAL_CLI_MCP.md)
- [任务看板、任务邮件与总管](docs/CONTROL_PLANE.md)
- [技术架构](docs/TECHNICAL_ARCHITECTURE.md) · [构建、测试与开发约束](AGENTS.md)
