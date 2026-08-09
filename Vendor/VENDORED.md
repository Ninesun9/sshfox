# Vendor 目录说明

这里的第三方代码是**直接随仓库提交的源码副本**（vendored），不是 git submodule。
这样做的理由：`project.yml` 用 `path: Vendor/SwiftTerm` 引用它，克隆下来必须能立刻构建，
不希望多一步 `git submodule update --init` 和一次网络往返。

## SwiftTerm

| 项 | 值 |
|---|---|
| 上游 | https://github.com/migueldeicaza/SwiftTerm.git |
| 版本 | tag `1.2.5` |
| commit | `e2b431dbf73f775fb4807a33e4572ffd3dc6933a`（2023-09-14 "Bump"） |
| 本地改动 | 无（未打补丁，与上游 tag 完全一致） |

### 如何升级到新版本

```bash
cd /tmp
git clone --depth 1 --branch <新 tag> https://github.com/migueldeicaza/SwiftTerm.git
rm -rf <项目>/Vendor/SwiftTerm
cp -R /tmp/SwiftTerm <项目>/Vendor/SwiftTerm
rm -rf <项目>/Vendor/SwiftTerm/.git   # 保持为纯源码副本，避免嵌套仓库
```

升级后更新上表的版本与 commit，然后按 `AGENTS.md` 的构建命令跑一遍
——`Features/Terminal/ConsoleView.swift` 依赖 `TerminalView.installColors`、
`inputAccessoryView` setter、`send(_:[UInt8])` 这几个 public API，升级时优先核对它们。
