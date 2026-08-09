---
name: VPS 跑分(YABS)
description: 用 yabs.sh 给远程主机做 CPU / 内存 / 磁盘 / 网络基准测试并解读结果。用户问「这台机器性能怎么样」「跑个分」「磁盘快不快」「带宽多少」时用。
---

## 它测什么

YABS(`yabs.sh`,github.com/masonr/yet-another-bench-script)一次跑四组:

- **系统信息** — CPU 型号/核数/内存/磁盘/虚拟化类型;并把本机公网 IP 发给 `ip-api.com` 换取 ASN 与地理位置
- **磁盘** — fio 随机读写,块大小 4k/64k/512k/1m,每档 30 秒
- **网络** — iperf3 对 7 个公共节点双向测速(伦敦/纽约/洛杉矶/新加坡/塔什干等)
- **CPU** — Geekbench 6(默认版本)

不需要 root,也不安装任何东西:缺 fio/iperf3 时下载预编译二进制到临时目录,结束时 `rm -rf` 清掉。

## 跑之前必须先告诉用户三件事

不要直接把命令丢进审批卡就完事——这三点用户看命令本身看不出来:

1. **这是 `curl | bash`**。整段脚本从网络取回后直接交给 shell 执行,以该 SSH 账号的全部权限运行。SSHFox 会把它标成高风险,这个标记是对的。用户信任这个项目才继续。
2. **Geekbench 默认带 `--upload`**,跑分结果会上传到 Primate Labs 并生成一个**公开可访问**的 browser.geekbench.com 链接,内容包括 CPU 型号与系统配置。不想公开就加 `-g` 跳过 Geekbench。
3. **要跑 10~20 分钟**,且期间 CPU 与磁盘会被打满。生产机上跑之前先问清楚。

## 在 SSHFox 里怎么跑

**必须用 `start_background_job`**,不要用 `run_command`——它远超 60 秒上限。

**必须在命令里先 `cd /tmp`**。YABS 把临时目录建在**当前工作目录**(脚本里是 `YABS_PATH=./$DATE`),磁盘测试文件 2GB(ARM 上 512MB)。后台任务的起始目录是工作区根,不切走就会在用户的项目里拉一个 2GB 文件和一堆临时目录。

先确认空间,再起任务:

```
run_command:        df -h /tmp
start_background_job: cd /tmp && curl -sL yabs.sh | bash
```

空间不足 2GB 就加 `-f` 跳过磁盘测试。起完任务后用 `read_job_log` 查进度,**不要反复空转轮询**——报告一次当前状态,让用户稍后再问。

## 常用参数

管道执行时参数要用 `bash -s --` 传:`curl -sL yabs.sh | bash -s -- -r -g`

| 参数 | 作用 |
|---|---|
| `-r` | 网络只测 3 个节点(最省时间的提速手段) |
| `-g` | 跳过 Geekbench(同时避免公开上传) |
| `-f` | 跳过磁盘测试(空间不足或不想压磁盘时) |
| `-i` | 跳过网络测试 |
| `-n` | 不查公网 IP 归属(不把 IP 发给 ip-api.com) |
| `-4` `-5` `-7` `-9` | 换 Geekbench 4/5/7 或同时跑 4+5;`-4` 用于 32 位或内存 ≤1GB |
| `-b` | 强制用项目预编译的 fio/iperf3,忽略系统已装的 |
| `-j` / `-w 文件` / `-s URL` | JSON 输出到屏幕 / 写文件 / POST 到指定地址 |

想快速看个大概:`cd /tmp && curl -sL yabs.sh | bash -s -- -r -g`,约 3~5 分钟。

## 怎么读结果

- **4k 随机读写**是 VPS 日常体验最相关的一档,比顺序速度有意义得多。跑数据库看这个。
- **Geekbench 单核**对大多数 Web 服务比多核更重要;多核只在并行构建、转码这类场景才是瓶颈。
- **某个 iperf 节点是 0 或空白**通常是那个公共节点当时不可达或限流,不代表本机网络差。看整体分布,不要单点下结论。
- 结果里的 `VM Type` 能看出是 KVM 还是容器(LXC/OpenVZ)——容器上的内存和磁盘数字经常是宿主机的,不可全信。

## 常见失败

- `You do not have write permission in this directory` — 没 `cd` 到可写目录,回到上面的 `cd /tmp`
- Geekbench 无输出 — 内存 ≤1GB(改用 `-4`)、或只有 IPv6(cdn.geekbench.com 仅 IPv4)
- 整段没反应 — 目标机没有 `curl`/`wget`,或出网被防火墙挡住;先 `run_command` 验证 `curl -sI https://yabs.sh`
