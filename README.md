<p align="center">
  <img src="SSHFox/Assets.xcassets/AppIcon-Mac.appiconset/icon_256x256.png" width="104" alt="SSHFox 应用图标">
</p>

<h1 align="center">SSHFox</h1>

<p align="center">
  <strong>在 iPhone、iPad 和 Mac 上，通过 SSH 让 AI 协助开发。</strong><br>
  代码留在自己的主机上，随时查看修改、审批命令、审查 Git Diff。
</p>

<p align="center">
  <a href="#第一个任务">快速上手</a> ·
  <a href="#工作台">功能概览</a> ·
  <a href="#数据与权限">数据与权限</a> ·
  <a href="#从源码构建">从源码构建</a>
</p>

SSHFox 是一款本地优先的原生开发工作台。通过标准 SSH 连接 Mac mini、Linux 开发机或云服务器，使用自己的模型 API Key，在同一个任务里完成从定位问题到验证修复的全过程。无需部署 SSHFox 后端，也无需在远端安装专用代理。

## 第一个任务

假设项目里有一条刚刚失败的测试。即使手边只有手机，也可以直接从失败用例开始排查。

1. **连接主机**　在「服务器」中添加 SSH 主机，首次连接时核对主机公钥指纹。
2. **配置模型**　在「设置」中添加 DeepSeek 或其他兼容 OpenAI 接口的模型。Mac 也可以使用已登录的 [Codex CLI 或 Claude Code](docs/LOCAL_CLI_MCP.md)。
3. **选择项目**　在 iPhone 的「任务」页点右上角「＋」，选择服务器和项目目录作为工作区。
4. **描述问题**　把失败用例的名称和预期行为告诉 AI，例如：

   > 登录测试里，过期令牌现在返回了 500，预期是 401。先找出原因，给出最小修复，再单独运行这条测试。最后列出改动和测试结果。

在对话中查看 AI 找到的代码，逐项核对拟写入的内容和测试命令。批准后，直接对照命令输出和 Git Diff 检查修复是否符合预期。

## 工作台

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

- [跳板机、端口转发、远程编辑与断点续传](docs/CONNECTIONS.md)
- [跨设备接续、终端搜索与分屏快捷键](docs/HANDOFF.md)
- [Mac 本机 CLI 配置与只读 MCP 授权](docs/LOCAL_CLI_MCP.md)
- [任务看板、任务邮件与总管](docs/CONTROL_PLANE.md)
- [技术架构](docs/TECHNICAL_ARCHITECTURE.md) · [构建、测试与开发约束](AGENTS.md)
