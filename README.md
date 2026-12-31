<p align="center">
  <img src="resources/appicon.png" width="96" alt="SSHFox">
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

两个分支独立构建。当前页面介绍 **Windows 版**。跨设备对话接续目前限 Apple 端。

## 从一个项目开始

假设你同时为两家企业做品牌研究。两家可以共用公开行业资料，各自的内部文件、作业记录和交付物需要分开。先为每家企业建立项目，再决定哪些资源可以复用。

1. **接入设备。** 在「节点」添加主机，用密码或私钥连接。首次连接通过可信渠道核对指纹。需要长期连接时，可以给密钥登录的节点单独授权自动接入。
2. **创建工作项目。** 点击「工作项目」旁的「＋」，填写企业和项目名称。一个企业可以有多个项目，未分配节点归个人空间。
3. **分配资源。** 从「资源授权」设置下表中的权限。切换项目后，任务候选、作业列表和当前窗口内的对话随项目切换。
4. **安排工作。** 在设置中配置 DeepSeek 或兼容 OpenAI 接口的模型服务，也可以直接使用手动作业、终端和文件面板。

| 授权方式 | 允许的用途 |
| --- | --- |
| 企业专属 | 同一企业内明确获准的项目可以调度该节点 |
| 共享执行 | 不同企业的授权项目可在同一节点提交作业 |
| 仅监控 | 查看指标，不参与命令执行或双跳测试 |
| 仅导出 | 导出单独获准共享的已校验副本，不授予作业执行权 |

## 在对话框里验证一个方案

当项目有至少四台在线、可执行且指标有效的节点时，可以试试这条指令。

> 检查这些服务器的网络，选择两个入口和两个出口，验证轮询分流和模拟故障切换。失败时调整组合，最后汇报结果。只验证，不部署。

客户端按项目过滤节点，测量 SSH 命令响应，再由模型选择候选入口和出口。双跳检查向 `example.com` 发送 HTTPS HEAD 请求。模拟切换仅从测试候选集合移除节点，不中断现有服务。结果可用于比较这次采样的路径，不能代表持续带宽或生产故障恢复表现。

普通 AI 作业在你核对账号、目录和命令后执行。客户端会读取退出码和过滤后的日志片段，交给所选模型复核。只有批准范围内的只读替代命令可以自动重试，最多两次。超出范围需重新确认。

## 保存资料和回收结果

- **后台作业。** 远端需要 POSIX sh 和 nohup。个人作业保存在 `~/.sshfox/jobs`，项目作业保存在 `~/.sshfox/projects/<项目编号>/jobs`。关闭窗口后，远端进程能否持续运行取决于主机策略。重连后先查记录，避免重复提交。
- **文件副本。** 打开「数据资源」，登记主源普通文件或数据库导出快照，选择目标，点击「同步并校验」。Windows 中转文件，按内容保留历史版本，导出前重新校验。需要保持客户端在线，目前手动触发，不提供实时数据库复制。
- **家庭节点。** 家庭端先主动建立受限的 OpenSSH 回连，桌面端通过已核验的中继独立验证家庭主机。参阅[数据与中继指南](docs/DATA_PROTOCOL.md)。

## 使用客户数据前

项目授权约束应用内调度。共享 SSH 账号仍可能直接访问其他项目文件。真实客户应使用独立账号、存储权限或隔离环境。本机管理员可管理主机、终端和 SFTP。模型可能收到输入文本、匿名指标和日志片段，请勿粘贴秘密。

配置默认位于 `%LOCALAPPDATA%\SSHFox`。模型密钥和获准托管的私钥口令由 Windows 当前用户的 DPAPI 保护。使用项目或数据目录前请备份 `hosts.json`，较旧的客户端可能不支持新版配置。副本按普通文件保存，重要资料还需独立备份和恢复演练。

## 从源码运行

准备 Go 1.26+、Node.js 22.12+、npm 和 Microsoft Edge WebView2 Runtime。项目构建脚本使用 Wails v2.17.4。请在 Windows PowerShell 中运行。

```powershell
git clone --branch windows https://github.com/Ninesun9/sshfox.git sshfox-windows
Set-Location sshfox-windows
.\scripts\build.ps1
.\build\bin\SSHFox.exe
```

开发模式使用 `.\scripts\build.ps1 -Dev`。本地测试使用临时回环 SSH/SFTP 服务，作业脚本测试需要 Git Bash。首次运行 Go 检查前先生成前端资源。

```powershell
npm --prefix frontend ci
npm --prefix frontend run build
node --test frontend/src/*.test.js
go test ./... -timeout 5m
go vet ./...
```

[产品设计](docs/PRODUCT.md) · [架构](docs/ARCHITECTURE.md) · [资源监控](docs/MONITOR.md) · [验证记录](docs/VERIFICATION.md) · [路线图](docs/ROADMAP.md)
