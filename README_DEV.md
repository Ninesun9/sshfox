# SSHFox 开发说明

> **V0.5 增量已合入(第二批交付)**,新增内容见文末「V0.5 增量」一节。新增了 Swift 文件,**需要重新运行 `xcodegen generate`** 再编译。

# SSHFox V0.1 骨架 · 开发说明

这是按 `docs/PRODUCT_DESIGN.md`、`docs/TECHNICAL_ARCHITECTURE.md`、`docs/MVP_ROADMAP.md` 搭出的 V0.1 完整工程骨架。代码在云端环境中编写,**未经 Xcode 实机编译验证**,首次构建预计需要少量修正(风险点已集中隔离,见下文)。

## 一、构建步骤

```bash
# 1. 安装 XcodeGen(只需一次)
brew install xcodegen

# 2. 生成 Xcode 工程(两端各一份,共享源码在仓库同一处)
cd ~/Desktop/vibecoding/sshfox
(cd ios && xcodegen generate)   # → ios/SSHFox.xcodeproj
(cd mac && xcodegen generate)   # → mac/SSHFoxMac.xcodeproj

# 3. 打开工程
open ios/SSHFox.xcodeproj
```

首次打开后 Xcode 会自动拉取 SPM 依赖(Citadel)。选择你的开发者签名 Team 即可跑真机。

要求:Xcode 15.4+,iOS 17.0+ 部署目标。

## 二、V0.1 已实现范围(对照 MVP 路线图)

- ✅ 单台/多台 SSH 主机管理,密码 + ed25519 私钥登录
- ✅ 远程目录浏览与工作区选择(自动检测 git root)
- ✅ OpenAI-compatible Provider,DeepSeek 预设,SSE 流式 + tool_calls 增量解析
- ✅ Agent 多轮工具循环(最多 24 步)
- ✅ 工具:read_file / list_directory / search_files / run_command / apply_patch / git_status / git_diff
- ✅ Policy Engine 平衡模式:只读自动放行,写入/命令需批准,高危命令强提示
- ✅ 权限确认卡片(动作、目录、风险等级、允许一次/拒绝)
- ✅ 路径沙盒(词法 `..` 防越界)+ 敏感文件默认拒绝(.env、*.pem、id_rsa、.ssh/ 等)
- ✅ apply_patch:old/new 精确替换、唯一性校验、修改前备份到 /tmp/sshfox-backups、改后回传 diff
- ✅ 单栏 Unified Diff 查看器
- ✅ 任务与完整对话转录本地持久化(杀进程后重进可恢复上下文)
- ✅ 凭据只进 Keychain(kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)

## 三、已知风险点(首次编译重点看这里)

**1. Citadel API 签名(`Core/SSH/CitadelSSHService.swift`)** — 全工程唯一 import Citadel 的文件。三处可能随版本变动:
- `SSHClient.connect(host:port:authenticationMethod:hostKeyValidator:reconnect:)`
- `Curve25519.Signing.PrivateKey(sshEd25519:)`(OpenSSH ed25519 私钥解析)
- `client.executeCommand(_:)` 返回 `ByteBuffer`

若签名不匹配,在 Xcode 里按 Citadel 当前版本的 README 调整这一个文件即可,协议 `SSHService` 隔离了其余全部代码。

**2. Host Key 校验是 TOFU 占位(P0)** — ✅ **已在 V0.5 增量中闭环**(首次连接捕获 + 之后 trustedKeys 传输层强校验),见文末。

**3. 退出码采用标记法** — 命令被包装为 `{ cmd ; } 2>&1; printf '__SSHFOX_EXIT:%d__' "$?"`,从合并输出解析退出码,不依赖库的 exit status 行为。副作用:stdout/stderr 合并(架构文档要求分离,V0.5 再拆)。

**4. 长命令是前台执行** — ✅ **已在 V0.5 增量中缓解**:新增 start_background_job/read_job_log/kill_job 后台 Job 工具,System Prompt 强制长命令走后台,见文末。

## 四、骨架相对文档的取舍

| 文档设想 | 骨架现状 | 原因 |
|---|---|---|
| SwiftData/SQLite | JSON 文件存储(`JSONStore`) | 零编译风险,数据量小;接口集中在 `AppDatabase`,后续可平移 |
| stdout/stderr 分离 | shell 层合并 | 避开库 API 不确定性,V0.5 用 executeCommandPair 拆 |
| 后台 Job / 断线恢复 | 未做(转录可恢复,Job 不可) | 属 V0.5 范围 |
| 交互式终端 | 已完成 | Citadel PTY + SwiftTerm |
| Face ID / 隐私遮挡 | 未做 | 属 V0.5 范围 |

## 五、建议的下一步(对应路线图阶段一收尾)

1. 真机跑通四个 Spike:连接 Mac mini 执行 `git status` → DeepSeek 流式 tool call → Agent 读文件回传 → apply_patch + Diff。
2. 补 Host Key TOFU 强校验(风险点 2)。
3. 给 `PathGuard`、`DiffParser`、`PolicyEngine`、SSE 解析写单元测试——这四个是纯逻辑,最值得测。
4. 网络切换/锁屏场景实测 SSH 会话失效后的表现,把 `SSHSessionManager` 加上失效重建。

## 六、工程结构

```
sshfox/
├─ ios/project.yml          # XcodeGen 配置(iPhone;SPM: Citadel)
├─ README_DEV.md            # 本文件
├─ docs/                    # 产品与架构文档(原有)
└─ SSHFox/
   ├─ App/                  # 入口、AppState、TabView
   ├─ Core/
   │  ├─ Domain/            # Host/Workspace/Task/ProviderMessage 等模型
   │  ├─ Persistence/       # JSONStore + AppDatabase
   │  ├─ Security/          # KeychainStore
   │  ├─ SSH/               # SSHService 协议 + Citadel 实现(唯一依赖点)
   │  ├─ ModelProvider/     # OpenAI-compatible 流式 Provider
   │  ├─ Agent/             # AgentRuntime 工具循环 + SystemPrompt
   │  ├─ Policy/            # PolicyEngine 权限判定
   │  └─ Tools/             # ToolRouter + PathGuard + 各工具实现
   ├─ Features/
   │  ├─ Hosts/  Workspaces/  Tasks/  DiffViewer/  Settings/
   └─ DesignSystem/         # 状态徽章与配色
```

---

# V0.5 增量(第二批交付)

## 新增能力

### 1. Host Key TOFU 强校验(原 P0 风险点已闭环)
- 首次连接:接受连接后读取远端 `/etc/ssh/ssh_host_*.pub`,记录公钥与 SHA256 指纹。
- 之后每次连接:用已存公钥构建 `trustedKeys` 在**传输层**强校验,不匹配直接拒绝连接。
- 主机编辑页新增「主机身份」区:展示指纹、可重置(服务器重装系统场景)。
- TOFU 的固有限制:首次连接本身无法防中间人,与 OpenSSH 首次连接行为一致。

### 2. SSH 断线自动重置
- 命令执行遇到连接类错误时自动丢弃失效会话,下一次调用自动重连。
- **故意不自动重试当前命令**:避免非幂等命令(部署、迁移)重复执行,错误信息提示用户重试。
- 主机配置(地址/认证/已信任公钥)变化时,SSHSessionManager 自动重建会话。

### 3. 远程后台 Job(解决 iOS 后台限制)
- 新工具:`start_background_job`(需批准)/ `read_job_log`(只读自动)/ `kill_job`(需批准)。
- 长命令 nohup 后台化,stdout+stderr、exit-code、pid 落盘 `/tmp/sshfox-jobs/<job_id>/`。
- job_id 通过对话转录持久化:锁屏、断网、杀 App 后重进任务,模型可凭 job_id 继续查询。
- System Prompt 已加规则:超过 60 秒的命令必须走后台 Job。

### 4. 专业交互式 SSH 终端
- 工作区页每台主机提供「打开控制台」，建立持续的 `xterm-256color` PTY shell。
- Citadel 负责双向 SSH 字节流与窗口尺寸同步，SwiftTerm 负责 ANSI/VT100 渲染、光标、
  滚屏、文本选择、剪贴板、链接、控制键和 iOS 键盘。
- 支持 `vim`、`htop`、`tail -f`、远端 AI CLI 等交互式程序，断线后可显式重连。

## 新增文件

```
Core/SSH/HostKeyUtil.swift            # OpenSSH 公钥解析 + SHA256 指纹
Core/Tools/JobTools.swift             # 后台 Job 三个工具
Features/Terminal/ConsoleView.swift   # SwiftTerm 交互式 PTY 终端
```

## 本批新增的风险点(编译不过先看这里)

1. **`import NIOSSH` 与 `NIOSSHPublicKey(openSSHPublicKey:)`**(CitadelSSHService.swift):
   用于 trustedKeys 强校验。若该初始化器不存在,查 swift-nio-ssh 当前版本的公钥构造 API。
2. **`SSHHostKeyValidator.trustedKeys(Set<NIOSSHPublicKey>)`**:同文件,若签名不符查 Citadel 文档。
## 建议测试顺序

1. 重跑 `xcodegen generate`,编译。
2. 已有主机先「重置指纹」再连一次,确认指纹出现在主机编辑页;改错主机地址试一次连接失败提示。
3. 控制台验证方向键、Ctrl/ESC、窗口缩放，并运行 `vim`、`htop` 或 `tail -f`。
4. 内置 Agent 任务里让它「后台跑一个 sleep 90 && echo done」,批准后锁屏 2 分钟,回来让它查进度。

---

# V0.5 增量二(第三批交付)

## 新增能力

### 1. Face ID 解锁 + 隐私遮挡(`Core/Security/AppLock.swift`)
- 设置 → 安全 → 「解锁需要 Face ID」开关(默认关)。开启后启动与回到前台都需生物识别,失败回退设备密码。
- 无论是否开锁,离开前台时都会盖上模糊遮挡层,App 切换器快照不再泄露代码/终端内容。
- 设备完全没有锁屏保护时不做二次拦截(LAContext canEvaluatePolicy 判定)。

### 2. Token 用量与费用估算
- 请求带 `stream_options.include_usage`,从流式响应末尾统计每轮用量,按任务累计持久化(TaskRecord.tokensIn/Out)。
- 任务页输入栏上方显示「X 入 / Y 出 · 约 ¥Z」;设置 → 用量估算 可配输入/输出单价(¥/百万 token),为 0 只显示 token 数。
- 注意:个别 OpenAI-compatible 服务可能不认识 stream_options——通常忽略,若报 400 把该字段从 OpenAICompatibleProvider.swift 里去掉即可。

### 3. 首次使用 Onboarding(`Features/Onboarding/OnboardingView.swift`)
- 三页:欢迎 → 隐私说明(数据只在 iPhone / 你的主机 / 你选的模型供应商)→ 三步准备清单。
- 清单三项(主机/模型/工作区)完成自动打勾,全部完成按钮变「开始使用」;可跳过,只在首启且无主机时弹出。

## 新增文件

```
Core/Security/AppLock.swift
Features/Onboarding/OnboardingView.swift
```

需要重跑 `xcodegen generate`。

## 测试建议

1. 设置里开 Face ID 锁 → 退后台再回来,验证锁屏与遮挡;App 切换器里确认内容被盖住。
2. 跑一个任务,看输入栏上方出现 token 统计;填 DeepSeek 单价(按官网当前价格)看费用估算。
3. 删 App 重装(或清 UserDefaults)验证 Onboarding 全流程:三步都完成后按钮变「开始使用」。

---

## 第四批补充:shell 命令层实测与修复

用真实 Linux shell(dash,比 macOS 的 sh 更严格)对 App 当前拼接的远端命令做了 12 项验证,
测试脚本在 `tests/shell/run_tests.sh`(在任意 Linux/macOS 上 `sh tests/shell/run_tests.sh` 可复跑)。

**发现并修复了两个真 bug:**
1. **后台 Job 启动竞争**:原命令 `mkdir … && nohup … & echo $! > pid` 中 `&` 会把整条链后台化,
   导致 pid 写入与 mkdir 竞争、且 `$!` 抓错 PID。已改为花括号限制后台化范围:
   `mkdir … && { nohup … & echo $! > pid; }`。
2. **僵尸进程误判存活**:`kill -0` 对僵尸(Z)进程返回成功,read_job_log 已改用
   `ps -o stat=` 并排除 Z 状态判断运行中。

其余全部通过:退出码标记、base64 读写回环(中文/引号/反引号/$()/tab)、wc -c、
grep 单引号转义与 ls -1Ap。

---

# 第五批:代码审阅问题修复

对全量代码做了一轮审阅,修掉了下面这批问题。**新增了文件与测试 target,需要重跑 `xcodegen generate`。**

## 1. JSONStore 静默吞错会导致用户数据被覆盖(最严重)

`load` 原本是 `try? decode` 失败即返回 nil,`AppDatabase` 就以空数组初始化,
下一次任何写操作都会把用户的主机/任务**整体覆盖掉**。
只要以后给模型加一个非可选字段,老用户的数据就会在升级后消失。

现在 `JSONStore.loadResult` 区分「文件不存在」和「解码失败」:
解码失败时把原文件重命名隔离为 `<name>.corrupt-<时间戳>.json`,永远不会被新数据覆盖,
并通过 `AppDatabase.storageWarning` 在设置页告诉用户。
另加 `schemaVersion`,为将来的不兼容迁移留出分支点。

> 约定:给持久化模型加字段一律用 Optional 或带默认值,旧文件才能继续解码。

## 2. TOFU 只存一把 Host Key 会误报「主机身份变化」

原实现按 ed25519 → ecdsa → rsa 取**第一把**存下来,但握手用哪种算法是双方协商的结果,
未必是存下的那一把,下次连接就会因为公钥对不上而拒绝连接。

现在 `HostKeyUtil.parseAll` 捕获远端**全部**主机公钥,`SSHHost.hostPublicKeys` 全部记录、
`trustedKeys` 全部信任,主机编辑页列出全部指纹。旧的单 key 字段保留并自动兼容
(`trustedPublicKeys` / `displayFingerprints`)。

> 残留限制:信任锚点仍然是通过首次(尚未验证的)连接读取的,这是 TOFU 的固有性质,
> 与 OpenSSH 首次连接一致。更彻底的做法是从握手回调里取服务器实际出示的 key,
> 但那要依赖 Citadel/NIOSSH 的 validator 细节,风险高于收益,暂缓。

## 3. 命令超时会掐断用户正开着的终端

Agent 工具与交互式终端原本共用一个 `SSHClient`,而超时处理必须 `client.close()`
才能真正解除 NIO 阻塞——一次工具超时就会顺带杀掉 PTY 会话。
现在 `CitadelSSHService` 内部维护 **exec 与 terminal 两条独立连接**,互不影响。

## 4. 任务状态永远停在「执行中」

`AgentRuntime` 生命周期绑在 `TaskChatViewModel` 上,用户中途退出任务页后没人再推进状态。
现在:
- 冷启动时 `AppDatabase.reconcileInterruptedTasks()` 把 running/waitingApproval 收敛为 paused;
- 离开任务页触发 `TaskChatViewModel.detach()`,停 runtime 并同步状态。

> 更彻底的做法是把 runtime 提到 AppState 里按 taskID 复用(退出页面任务继续跑),
> 属于后续重构,不在本批。

## 5. 转录无限增长

每轮把全量转录发给模型,工具输出(文件内容、grep、diff)是 prompt 膨胀主因。
`AgentRuntime.pruneForRequest` 只把**发送给模型的副本**里较早的工具结果正文截断到 400 字,
保留最近 6 条完整。本地保存的转录不受影响。

> 注意实现约束:不能直接删掉旧的 tool 消息——OpenAI 兼容接口要求每个
> `assistant.tool_calls` 都有配对的 tool 结果,少一条整轮请求会被拒绝,所以只截断正文。

## 6. 高危命令识别形同虚设

原本是字面子串匹配,`"curl | sh"` 匹配不到真实写法 `curl -sSL … | sh`,
`"sudo "` 也会被 tab / 行首绕过。现在先归一化(小写 + 空白折叠)再用带词边界的正则,
覆盖 rm -rf(含 `-r -f` 分写)、管道进解释器、sudo、mkfs/dd、关机重启、
force push / reset --hard / clean -f、drop table、find -delete、xargs rm、凭据文件等。

同时在审批卡片上如实说明边界:**命令一旦批准就是远端一条普通 shell 命令,
工作区沙盒约束不了它**,风险标签只是提示,不代表"没标红就安全"。

## 7. 零散问题

- **模型报 insufficient tool messages**:任务在多工具调用、审批或页面退出期间中断时，
  旧转录可能缺少部分 `tool_call_id` 的结果。Runtime 现在会在中断收尾及下一次请求前补齐取消结果，
  保证 assistant `tool_calls` 与 tool 消息始终一一配对。
- **终端输入行被输入法遮挡**:`ConsoleView` 不再忽略键盘底部安全区。系统键盘及中文候选栏出现时，
  终端卡片会自动缩短，并把新的行列尺寸同步给远端 PTY。
- **删除时不清 Keychain**:`AppDatabase` 现在持有 `KeychainStore`,删除主机/模型配置会连带删除凭据;
  条目命名集中到 `SecretKey`。
- **apply_patch 命令行过长**:整份文件的 base64 曾作为单条命令的变量传输,256 KB 文件约 350 KB 命令行,
  逼近部分系统 ARG_MAX。改为分块(48 KB)追加到远端临时文件 → 解码 → **校验字节数** →
  `cat` 覆盖目标(用 cat 而非 mv,保留原文件权限与属主)。
- **usage 重复累加**:部分兼容服务在多个 chunk 里重复带 usage(累计值),逐条相加会让统计虚高。
  现在只保留最后一次,整轮结束发一次。收尾 chunk 不含 `choices` 字段时也能解析(字段改为可选)。
- **退出码标记可能被输出内容命中**:标记改为带随机 nonce 的 `__SSHFOX_EXIT_<nonce>:`。

## 8. 补了纯逻辑单元测试(新增 test target)

`tests/SSHFoxTests/`,模拟器 Cmd+U 直接跑,不需要真机、不发网络请求:

```
FakeSSHService.swift        # SSHService 测试替身
PathGuardTests.swift        # 安全边界:越界、前缀混淆、敏感文件、符号链接逃逸
PolicyEngineTests.swift     # 高危识别的命中与误报
StreamDecoderTests.swift    # SSE 增量、tool_calls 拼接、usage 去重
CommandOutputTests.swift    # 退出码解析、Host Key 解析、上下文裁剪
```

SSE 解析为此从 `OpenAICompatibleProvider` 抽出成纯逻辑的 `OpenAIStreamDecoder`(不碰网络),
`CitadelSSHService.parse(raw:marker:)` 也改为可测的静态方法。

## 仍未处理(有意留给后续)

- AgentRuntime 提升到 AppState 按 taskID 复用,让任务在离开页面后继续执行。
- stdout/stderr 分离(仍在 shell 层合并)。
- 转录的更强压缩(例如让模型自己做阶段性总结)。
