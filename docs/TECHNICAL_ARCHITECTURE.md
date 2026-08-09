# SSHFox 技术架构

## 1. 架构目标

SSHFox 采用纯手机端、本地优先架构。iPhone 直接连接模型 API 和用户的 SSH 主机，不经过 SSHFox 自建服务器。

```text
iPhone App
├─ SwiftUI
├─ Agent Runtime
├─ Model Provider
├─ Policy Engine
├─ Tool Router
├─ SSH Transport
├─ Local Database
└─ Keychain
     ├──→ DeepSeek / compatible API
     └──→ Mac mini / Linux server
```

## 2. 模块

### Presentation

- SwiftUI 页面和组件
- 对话、任务时间线、权限卡片、Diff、终端
- ViewModel 只消费结构化事件，不解析原始 SSH 输出

### Agent Runtime

- 维护消息上下文
- 调用模型并接收流式事件
- 解析 tool calls
- 管理多轮工具循环
- 限制最大步数、Token 和费用
- 在每个稳定状态生成 checkpoint
- 对超长结果进行摘要和截断

### Model Provider

统一接口：

```swift
protocol ModelProvider {
    var capabilities: ModelCapabilities { get }
    func stream(request: AgentRequest)
      -> AsyncThrowingStream<ModelEvent, Error>
}
```

能力声明至少包括：

- Tool calling
- 并行工具调用
- Structured Output / JSON Schema
- Reasoning 输出
- 最大上下文
- 流式协议差异

不要假设所有 OpenAI-compatible API 完全一致。

### SSH Transport

- 密钥和密码认证
- Host Key 验证
- Keepalive
- SFTP 或安全文件传输
- Exec Channel
- PTY Channel
- 网络变化后的重连
- 并发通道和取消

### Policy Engine

在工具执行前判断：

- 工具类型
- 命令可执行文件和参数
- 管道、重定向和子 Shell
- 工作目录
- 文件路径和符号链接
- 是否联网
- 是否写入或删除
- 是否涉及提权、部署或数据库

Policy Engine 的结果是：自动允许、询问用户、强确认或阻止。

### Tool Router

第一版工具：

- `list_directory`
- `read_file`
- `search_files`
- `apply_patch`
- `run_command`
- `start_background_job`
- `read_job_log`
- `git_status`
- `git_diff`

## 3. 工具规则

### 文件工具

- 所有路径基于 workspace root 解析。
- 规范化真实路径并阻止 `..` 越界。
- 检查 symlink 最终目标。
- 限制文件大小和返回行数。
- 二进制文件默认不上传给模型。
- 敏感文件默认拒绝读取或先脱敏。

默认敏感项：

```text
.env
.env.*
*.pem
*.key
id_rsa
id_ed25519
.ssh/
.aws/credentials
```

### Patch

- 模型只能提交结构化 Patch。
- 修改前验证上下文仍匹配。
- 保存修改前哈希和本地回滚信息。
- 修改后立即生成 Diff。
- 文件发生并发变化时拒绝静默覆盖。

### 命令

- 每个命令都有明确 cwd。
- 设置超时和输出上限。
- stdout、stderr 和 exit code 分开记录。
- 支持取消。
- 禁止模型通过编码、嵌套 Shell 等方式绕过风险判断。

## 4. 长任务

iOS 后台不能保证 SSH socket 持续运行，因此测试和构建等长命令必须作为远程后台 Job 启动。

建议目录：

```text
/tmp/sshfox/<task-id>/<job-id>/
├─ stdout.log
├─ stderr.log
├─ exit-code
└─ pid
```

App 保存 Job 元数据，重连后读取 PID、退出码和新增日志。

不能确认是否执行成功的非幂等命令不允许自动重试，例如部署、支付操作或数据库迁移。

## 5. 断线恢复

不能承诺 SSH 永不掉线，应承诺状态可恢复。

每次稳定状态保存：

```json
{
  "task_id": "task_123",
  "phase": "waiting_for_tool_result",
  "model_message_id": "msg_18",
  "pending_tool_call_id": "call_9",
  "remote_job_id": "job_5",
  "last_known_git_hash": "abc123"
}
```

恢复流程：

```text
App 回到前台
→ 加载 checkpoint
→ 重新建立 SSH
→ 查询远程 Job
→ 补取日志和退出码
→ 检查 Git 状态
→ 构造恢复上下文
→ 继续模型对话
```

## 6. 数据模型

### Host

- id
- name
- hostname
- port
- username
- authenticationReference
- hostKeyFingerprint
- lastConnectedAt

### Workspace

- id
- hostId
- name
- remotePath
- gitRoot
- defaultModelId

### ModelConfiguration

- id
- providerType
- baseURL
- modelId
- apiKeyReference
- capabilities

### Task

- id
- workspaceId
- title
- status
- permissionProfile
- checkpoint
- createdAt
- updatedAt

### Message

- id
- taskId
- role
- content
- sequence
- tokenUsage

### ToolCall

- id
- taskId
- type
- arguments
- status
- approvalStatus
- outputSummary

### RemoteJob

- id
- taskId
- pid
- logPath
- status
- exitCode

## 7. 凭据安全

- API Key 和 SSH 私钥进入 Keychain，不进入 SwiftData。
- 支持 Face ID 解锁敏感凭据。
- 日志必须对密码、Token 和私钥内容脱敏。
- 首次连接必须确认 Host Key。
- Host Key 变化强制阻断并解释风险。
- App 切换器快照应遮挡敏感终端和代码内容。
- 支持用户一键删除所有本地数据和 Keychain 条目。

## 8. 权限等级

| 等级 | 示例 | 默认行为 |
|---|---|---|
| 低 | `pwd`、`ls`、`git status` | 自动允许 |
| 中 | 测试、构建、安装依赖 | 用户确认 |
| 高 | 删除、部署、数据库修改 | 强确认 |
| 禁止 | 绕过路径沙盒、读取系统密钥 | 阻止 |

## 9. 原始终端

原始终端使用独立 PTY Channel，不与结构化工具输出混合。终端退出不应终止已经转为 Remote Job 的任务。

## 10. 推荐工程结构

```text
SSHFox/
├─ App/
├─ Features/
│  ├─ Tasks/
│  ├─ Workspaces/
│  ├─ Hosts/
│  ├─ Models/
│  ├─ DiffViewer/
│  └─ Terminal/
├─ Core/
│  ├─ Agent/
│  ├─ Models/
│  ├─ SSH/
│  ├─ Tools/
│  ├─ Policy/
│  ├─ Persistence/
│  └─ Security/
├─ DesignSystem/
└─ Tests/
```

## 11. 测试重点

- Wi-Fi 与蜂窝网络切换。
- 锁屏和前后台切换。
- App 被系统终止后的恢复。
- SSH Host Key 变化。
- 超长和二进制输出。
- 路径穿越和 symlink 逃逸。
- 命令注入及 Shell 绕过。
- Patch 上下文冲突。
- 非幂等命令重复执行保护。
- API 流中断和 tool call 增量解析。
