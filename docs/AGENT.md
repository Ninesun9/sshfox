# 节点端执行与客户端接续

第一版面向 Linux x86_64、systemd 和已授权的 root SSH 账号。节点程序位于 `~/.sshfox/bin/sshfox-node-v1`。一个 Go 可执行文件包含两种运行模式，无新增网络监听或开机服务。

- 提交时，Windows 先检查项目执行授权。Controller 通过既有 SSH 会话从标准输入接收命令，按项目和任务编号独占创建目录，交给 systemd 启动独立的 Agent。主机未安装程序时继续使用原有 nohup 路径。安装后如果确认失败，先刷新，禁止盲目重提。
- Agent 在指定目录运行 /bin/sh，继承系统服务环境，不保证交互式登录环境变量可用。stdout.log 独占创建，重复启动同一编号不会再次运行命令。started 和 finished 为 UTC 时间，exit-code 原子写入。远程作业使用登录账号的权限，项目目录不能隔离同一 root 账号。命令和日志在远端以普通文件保存，勿写入秘密。
- 重新打开客户端并切回原项目，在远端任务中点击任务查看输出。每台主机列出最近修改的 90 项，界面读取日志末尾 8000 字节。没有退出记录时应核验，不保证主机重启后继续运行。不要将提交确认当作执行成功。
- 目前只有已提交的单机任务可独立运行。选机、审批、跨节点编排、模型复核和重试仍需要桌面端在线。未下发模型密钥或 SSH 私钥。

## 六节点专用验收

仅在已确认当前本机配置与目标列表时使用。安装及卸载工具只编入 livecheck 测试，选择当前配置的六台主机，每台使用第一个允许执行的项目。通过托管凭据和已有指纹连接，绝不自动接纳新指纹。

1. 在项目根目录使用 Go 交叉编译。设置 GOOS=linux、GOARCH=amd64、CGO_ENABLED=0 后执行 `go build -trimpath -ldflags "-s -w" -o build/sshfox-node-v1.linux ./cmd/sshfox-node`。后续操作恢复 Windows 环境，保留原始二进制以便核对。
2. 设置 SSHFOX_AGENT_CHECK 为 probe、install 或 uninstall，执行 `go test -tags livecheck -run '^TestAgentNodes$' -count=1 -v .`。安装先核对 SHA-256，再发布文件，不替换不同内容。回退仅删除摘要一致的节点程序，保留作业记录和既有 SSH 配置。操作完成后清除测试环境变量。
3. 构建前端后，设置 SSHFOX_DESKTOP_PHASE 为 submit，执行 `go test -tags desktop,production,desktoptest,livecheck -run '^TestAgentDesktop$' -count=1 -v .`。隐藏的 Wails 进程通过正式后台接口提交固定测试，不调用模型。确认退出后等待至少 50 秒，将阶段改为 read 再启动同一测试。读取阶段不会提交，校验起止时间、状态和唯一标记，并通过正式前端切换项目、点击任务和读取日志。
4. 本地 build/agent-trials.json 保存本轮编号和随机标记，重复 read 可再次验证。新一轮提交前单独归档原清单。若提交未确认，请先核查远端目录。

## 2026-12-31 验收记录（UTC）

六台主机，三个项目，六个独立的 45 秒任务。07:32:02.642 提交阶段结束，执行进程退出。Agent 记录的结束时间介于 07:32:44.750 和 07:32:46.240。07:33:26 启动第二个 WebView2 进程，07:33:48.648 回读通过。每条作业仅有一对起止标记、退出码 0。各主机时钟独立。

节点二进制 SHA-256 为 `23a1ffe7fd305023cbf5386b95e3897b96f5a91b5fa8c240cdbd890b0ab2d633`。
