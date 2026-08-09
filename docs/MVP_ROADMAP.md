# SSHFox MVP 与开发路线

## 1. MVP 目标

验证单一核心闭环：

```text
SSH 连接
→ 选择项目
→ 模型理解任务
→ 读取和搜索代码
→ 用户批准 Patch
→ 运行测试
→ 查看 Diff
```

## 2. V0.1 技术验证

范围：

- 单台 SSH 主机
- 密钥和密码登录
- Host Key 验证
- 远程目录选择
- 一个 OpenAI-compatible Provider
- 流式对话
- `read_file`
- `search_files`
- `run_command`
- `apply_patch`
- `git_diff`
- 本地任务记录

验收标准：

- 能在真实 iPhone 上连接 Mac mini。
- 能选择一个 Git 项目。
- 能通过自然语言修改一个真实文件。
- 修改前需要批准。
- 修改后可以查看完整 Diff。
- 能运行测试并显示退出码。

## 3. V0.5 TestFlight

- 多主机和多工作区
- DeepSeek 预设
- 自定义兼容 Provider
- 权限策略
- 远程后台 Job
- 自动重连
- Checkpoint 恢复
- 原始终端
- Token 和费用提示
- Face ID
- 深色模式
- Dynamic Type
- 基础数据导出和删除

## 4. V1.0 App Store

- 完整 onboarding
- Demo Mode
- 中文和英文
- 隐私清单
- App 切换器隐私遮挡
- 网络切换恢复
- 崩溃恢复
- 完整错误文案
- 安全测试
- App Review 说明与演示材料

## 5. 暂不开发

- 自建后端
- 用户账户系统
- 云同步
- 多人协作
- 推送通知
- MCP 市场
- 自动部署
- 自动 Git Push
- 完整代码编辑器
- 本地编译环境
- 对全部 AI CLI 的深度适配

## 6. 建议时间线

### 阶段一：基础连接，2–3 周

- Xcode 工程和模块结构
- SSH 连接
- Keychain
- Host Key 验证
- 目录浏览
- 命令执行
- 基础终端

### 阶段二：Agent，2–3 周

- Model Provider
- 流式事件
- Agent Runtime
- Tool Router
- 文件读取和搜索
- 权限请求

### 阶段三：修改和恢复，2–3 周

- Patch
- Git Diff
- 后台 Job
- Checkpoint
- 自动重连
- 任务历史

### 阶段四：发布准备，约 2 周

- 视觉打磨
- 动效和触觉反馈
- 无障碍
- Demo Mode
- 安全检查
- TestFlight

个人开发者实现可用 TestFlight 版本，预计 8–10 周。

## 7. 开发优先级

P0：

- SSH 安全连接
- 模型工具调用
- 工作区路径保护
- Patch 和 Diff
- 权限确认
- 本地任务保存

P1：

- 后台 Job
- 断线恢复
- 原始终端
- 多工作区
- Token 使用量

P2：

- Ollama/局域网模型
- 高级终端
- 任务导出

## 8. 第一轮技术 Spike

在正式做 UI 前完成四个独立验证：

1. iPhone 通过 SSH 执行 `pwd`、`git status` 和带 stdout/stderr 的命令。
2. DeepSeek/OpenAI-compatible API 流式返回文本和 tool call。
3. Agent 能调用 SSH 工具读取文件并将结果返回模型。
4. Patch 写入远程文件后，能生成和显示 Unified Diff。

如果四项都能稳定运行，再进入完整产品界面开发。

## 9. 早期用户测试任务

邀请 5–10 位拥有 Mac mini 或云服务器的开发者完成：

- 添加主机
- 添加模型 API
- 选择一个真实项目
- 让 AI 修复一个小问题
- 拒绝一次命令请求
- 批准一次 Patch
- 查看 Diff
- 锁屏后恢复任务

重点记录：

- 哪一步最难理解
- 用户是否信任权限提示
- Diff 是否能在手机上快速看懂
- 断线恢复是否符合预期
- 用户是否愿意在第二天继续使用
