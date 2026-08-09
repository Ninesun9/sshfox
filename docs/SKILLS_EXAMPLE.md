# Skills 样例说明

仓库内放了一份可被 SSHFox **工作区扫描** 的样例：

```text
.agents/skills/quick-check/SKILL.md
```

## 在 App 里怎么用

1. 把本仓库（或任意含该路径的项目）加成 SSH **工作区**。
2. 打开某个 AI 任务 → 点顶部 **Skills** / 工具栏书本图标。
3. 打开「自定义本任务 Skills」→ **扫描工作区 Skills**。
4. 勾选 `quick-check` → 完成 → 再发消息。

发送后 system prompt 会注入该 skill；模型也可随时：

- `list_skills` 查看本机 + 工作区技能  
- `load_skill`，`key` 填 `ws:.agents/skills/quick-check/SKILL.md`

## 拷到本机 Skill 库

设置 → Skills → 新建 → 把 `SKILL.md` 全文粘进「导入」区 → 点解析 → 保存。  
需要默认启用时打开「新建任务时默认启用」。

## 自己加工作区 skill

在项目里新建：

```text
.agents/skills/<名字>/SKILL.md
```

frontmatter 建议：

```yaml
---
name: 简短英文或中文标识
description: 一句话说明何时用
---
```

下面写 markdown 流程即可。SSHFox 还会扫描 `.claude/skills`、`.grok/skills`、`skills` 下同名文件。

## 从链接导入(推荐)

Skills Tab → 「从链接导入」,粘贴以下任意一种:

- GitHub 仓库链接(自动找出其中全部 `SKILL.md`,可多选导入)
- 仓库子目录 / 分支链接(`github.com/o/r/tree/main/skills/pdf`)
- 单个 `SKILL.md` 的 blob 或 raw 链接
- 任意网页(交给你配置的模型自动整理成 skill,带 ✨ 标记)

导入内容属第三方:保存前会进预览确认页,注入模型时自动加来源围栏。
