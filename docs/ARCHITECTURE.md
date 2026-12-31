# Windows 版架构

源仓库：`Ninesun9/sshfox`，对齐 `7e32838`。平台基准是当前 Mac 桌面版。

## 技术选择

此阶段选择 Go，集中实现 SSH、SFTP、连接取消和后续 Agent 状态机。桌面壳采用 Wails v2.17.4，终端使用 xterm.js，界面通过本机 WebView2 渲染。Rust + Tauri 作为可选方案保留，不同时维护两套核心。

Go 承担网络、认证、文件、本地存储与任务逻辑，JavaScript/CSS 承担界面与终端显示。前后端使用 Wails 桌面桥接。

参考：[Wails Windows 依赖](https://v2.wails.io/docs/gettingstarted/installation/)、[Wails 事件机制](https://v2.wails.io/docs/reference/runtime/events/)、[Go SSH](https://pkg.go.dev/golang.org/x/crypto/ssh)、[xterm.js 插件](https://xtermjs.org/docs/guides/using-addons/)。

## 源功能与迁移顺序

| Mac 模块 | Windows 方向 | 阶段 |
|---|---|---|
| TerminalWorkspace / PaneLayout / TerminalPane | xterm.js 标签页与后续分屏树 | M1 / M2 |
| CitadelSSHService / PrivateKeyAuthentication | internal/transport 的 Go SSH 实现 | M1 |
| HostStore / SSHConfigParser | 本地主机模型、后续导入 ~/.ssh/config | M1 / M2 |
| FileBrowserModel / FileExchange | SFTP 浏览传输，后续跨服务器中转 | M1 / M2 |
| KeychainStore | 用户选择后通过 Windows DPAPI 保护节点私钥口令 | M2 |
| LocalShellSession / LocalExecService | Windows ConPTY / PowerShell 适配 | M2 |
| ModelProvider / AgentRuntime / ToolRouter | Go 的流式模型、任务循环和工具接口 | M3 |
| PathGuard / PolicyEngine / RemoteFile | 迁移行为约束与测试 | M3 |
| TaskRunHub / RunBoard / RemoteProbe | 应用级任务所有权与按需采集 | M4 |
| RemoteTaskStore / ControlProtocol | 与 Mac/iOS 逐项验证格式和协议互通 | M4 |

## 节点和远端作业

nodes.go 为接入的每台主机单独管理 SSH 连接、采样、网络故障退避与状态快照。认证或信任失败不循环尝试。关闭交互终端与后台节点断开是两个独立动作。只有显式授权过的节点在启动时恢复。登录授权与端点、用户、私钥路径和主机指纹绑定，当前 Windows 用户可解锁，本机同一用户下的恶意程序仍是风险。

内部作业接口使用独立 SSH 通道。作业编号对应 ~/.sshfox/jobs 下的独占目录，保存 command.sh、pid、stdout.log 与 exit-code。首页读取远端记录，单次展示至多 90 条，单条日志读取末尾 8000 字节。进程号仅用来辅助推测状态，退出码才是完成依据。传输中断不会自动重提任务。

## 会话和信任

每个终端有独立 SSH 连接。目录浏览另建一个 SSH/SFTP 连接，每次文件传输也有自己的连接。取消传输不会关闭终端。切换标签页只隐藏终端，关闭标签或删除主机才释放连接。

SSH 库交付实际算法与 SHA256 指纹。未知密钥生成五分钟有效、绑定具体主机配置的一次性确认令牌；已知算法不匹配直接拒绝。用户确认后持久化指纹，再重新握手并校验。

主机编辑、删除、指纹重置与连接落地使用配置锁协调，避免旧配置连接在修改完成后重新挂回。配置不接受界面直接提交信任记录。

## 文件与数据

远端路径按 POSIX 处理，此阶段主要面向 Linux/macOS SSH/SFTP 服务。Windows OpenSSH 服务端的盘符路径需要额外适配后再宣称支持。

上传先独占创建同目录 `.名字.sshfox-part-随机ID`，成功后用标准 SFTP Rename 提交，不使用会覆盖目标的 PosixRename。已有同名文件拒绝上传。下载到本机临时文件，完整写入并同步后再改名到用户选择的位置。

取消或失败时清理临时文件；取消导致传输连接关闭时，用五秒短连接尽力清理上传半成品。服务器离线时可能留下隐藏半成品，不能承诺网络不可用时仍能远端清理。

缓冲固定为 128KiB，进度最多每 100ms 推送一次。配置使用同目录临时文件、同步与改名；解析失败或版本不兼容时保留原文件并禁止写入。

## 验收边界

本机集成测试使用真实 SSH/SFTP 协议和内存服务端文件系统，不能替代真实 OpenSSH、大文件、断网、长时间空闲、非默认密钥算法、键盘布局和 WebView2 的验收。

后续接 AI 时，文件工具需要工作区真实路径校验与写保护；模型提出的命令与写入需要用户审批。模型通过本机配置的 Chat Completions 接口返回文字与可选计划。界面展示真实命令，用户批准后才可提交远端作业。
