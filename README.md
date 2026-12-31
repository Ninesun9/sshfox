# SSHFox for Windows

**按企业和项目组织工作，让 AI 在授权范围内调度专属和共享资源。** Windows 版沿用 Swift 工作台设计，采用 Go + Wails + xterm.js。SSH 与 SFTP 提供基础通信能力。

[产品设计与验收基准](docs/PRODUCT.md) · [开发路线图](docs/ROADMAP.md) · [验证记录](docs/VERIFICATION.md)

当前对齐源仓库 `main` 的 `7e32838`（2026-12-21）。Windows 实现在独立仓库中，不修改 Swift 源码。

## 工作项目

侧栏「工作项目」旁的加号用于新建项目。可选择已有企业或输入新名称。「资源授权」支持企业专属、共享执行、共享仅监控。未分配的主机归个人空间。撤销全部授权会让节点回到个人空间。授权范围约束 AI 与任务接口，终端、SFTP 和设置仍由本机管理员操作。共享账号不提供操作系统级隔离。

首次保存项目会将 hosts.json 从 v1 升级到 v2。不要用旧客户端同时编辑配置。原作业留在 ~/.sshfox/jobs，重新将节点归入个人空间后可查看。项目作业在 ~/.sshfox/projects/<项目编号>/jobs 中。切换项目保留当前窗口内各自的对话。

## 工作数据与家庭节点

「数据资源」中登记远端文件、选择目标并手动同步。授权其他项目导出前，请核对所有历史版本和未来版本的分享范围。新增「仅导出」节点权限，无需授予作业执行权限。家庭节点通过已核验的 SSH 中继接入。首次保存中继或数据目录会启用 v3 配置。详见[数据协议与操作说明](docs/DATA_PROTOCOL.md)。

## 从任务开始

在「设置 → AI 模型」添加 OpenAI 兼容服务，或在首页点击模型选择器旁的齿轮。可以使用 Swift 版相同的 DeepSeek 预设，也可填写本机运行的服务。填写服务根地址和实际模型 ID，测试成功再保存。服务无鉴权时可留空 API Key。配置只在本机通过 Windows 用户级 DPAPI 保存，换地址不会沿用旧密钥。

首页直接描述目标，例如“比较在线节点，哪台适合编译？”。默认自动选机，可手动限定一台。模型会收到当前对话和匿名资源指标，用户输入的文本会原样发给所选服务，请勿填写口令。聊天仅保留在本次窗口内。模型提出作业时，核对目标、账号、目录和完整命令后才能提交。批准 AI 作业后会将经过过滤的日志片段交给当前模型复核。新建任务会清空当前对话。

没有模型时可用「查看可用算力」和「手动作业」。在「节点」中接入已有主机，同一私钥可批量解锁。选择自动接入后，启动会恢复已授权节点。点击已接入节点可单独打开终端与 SFTP。

作业依赖远端 POSIX sh 和 nohup。命令与日志保存在目标用户的 ~/.sshfox/jobs 下。关闭客户端后由服务器继续运行，受服务器会话清理策略影响。服务器重启不会自动续跑，失联时请先查原作业。

## 当前功能

- 主机添加、编辑、搜索与删除；启动仅恢复用户明确授权的节点。
- 密码或私钥文件认证，加密私钥支持输入口令。
- 首次核对 SHA256 主机指纹后连接；已信任算法的指纹变化拒绝连接；可显式重置。
- 多标签交互式 SSH 终端，支持中文、ANSI、终端尺寸同步与粘贴。
- 独立 SFTP 连接浏览目录，显示隐藏文件、文件大小、链接与修改时间提示。
- 单文件上传与下载、进度记录、取消传输。上传同名文件拒绝覆盖。
- 主机配置保存到 `%LOCALAPPDATA%\SSHFox\hosts.json`。配置损坏提示错误并禁止覆盖。
- 服务器密码不保存。选择自动接入后，私钥口令由 Windows 当前用户 DPAPI 保护，可在设置中逐台撤销。私钥文件保留在用户选择的位置。

分屏、本地 PowerShell/ConPTY、SSH config 导入、跳板机、端口转发、目录传输、远端编辑和多项目 AI 编排在后续阶段移植，详见 [路线图](docs/ROADMAP.md)。

## 开发与构建

需要 Go 1.26+、Node.js 22.12+ / npm 和 Microsoft Edge WebView2 Runtime。项目锁定 Wails v2.17.4，不混用 v3 API。

```powershell
# 打包 Windows GUI 应用
powershell -ExecutionPolicy Bypass -File scripts/build.ps1

# 开发模式
powershell -ExecutionPolicy Bypass -File scripts/build.ps1 -Dev
```

产物：`build/bin/SSHFox.exe`。运行时依赖 WebView2。

脚本优先使用 PATH 中的 Go；若相邻工作区的 `../.tools/go/bin/go.exe` 存在，也可直接使用。本次开发工具缓存位于工作区 `.tools`，未修改系统安装或系统 PATH。

```powershell
# 首次检出先构建界面，生成 Go 内嵌资源
npm --prefix frontend ci
npm --prefix frontend run build
go test ./... -timeout 60s
go vet ./...
```

测试自带只监听 `127.0.0.1` 的临时 SSH/SFTP 服务，使用临时主机密钥和内存文件系统，不依赖用户服务器或用户凭据。它验证实际 SSH 握手、PTY、SFTP、信任流程、传输与取消；仍需对 Linux/OpenSSH 服务器进行人工兼容性验收。

## 代码结构

| 路径 | 作用 |
|---|---|
| `app.go` | 桌面桥接、会话生命周期、信任确认、文件传输 |
| `internal/domain` | 主机模型与输入校验 |
| `internal/store` | 本地配置、指纹持久化与损坏保护 |
| `internal/transport` | SSH / PTY / SFTP 适配层 |
| `internal/transfer` | 有界缓冲、进度节流与取消 |
| `internal/testserver` | 本机协议集成测试服务 |
| `frontend` | 三栏桌面界面、xterm.js、标签页与传输列表 |
| `docs/legacy` | 保留的旧 C# 方案，仅作历史参考 |

[架构与技术选择](docs/ARCHITECTURE.md) · [路线图](docs/ROADMAP.md) · [验证记录与待验收项](docs/VERIFICATION.md) · [开发约束](AGENTS.md)

Windows 页面已按 Swift Mac 版重新设计，具体的颜色、组件来源与交互对应见 [页面设计说明](docs/DESIGN.md)。

资源监控的使用方式、指标口径与后续协作协议草案见 [资源监控](docs/MONITOR.md)。
