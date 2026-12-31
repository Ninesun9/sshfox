# Windows 页面与 Swift Mac 版的对应

2026-12-24：参照源仓库 `7e32838` 的实际 Swift 组件及 `docs/images/mac-chat.png`，重做 Windows 界面。

| 来源 | Windows 对应 |
|---|---|
| `SSHFoxMac/Views/MacStyle.swift` 的 Palette | `frontend/src/design.css`：canvas `#10141A`、chrome `#171B22`、raised `#222833`、7% 白色分隔线、低透明度选中态 |
| `MacStyle.sidebarWidth` / `toolPanelWidth` | 248px 侧栏、300px 文件面板，窄窗面板收至 270px |
| `AppIcon-Mac.appiconset` | Windows EXE、标题栏和任务栏使用 `resources/appicon.png` 的蓝色终端图标，页面内保留橙色线框狐狸。|
| `DeskView.swift` 的 FoxBrand | `frontend/src/icons.js` 中按相同几何路径绘制的橙色线框狐狸 |
| `SidebarView.swift` | 分段分类、紧凑导航、稳定主机配色、虚线空状态卡片、底部设置入口 |
| `ChatHome.swift` | 居中品牌标识和标题、18px 圆角抬起卡片、卡片底部选择器及圆形操作按钮；输入区使用自然语言，底部默认自动选机，可切换模型或指定节点。命令与目录输入移入手动作业 |
| `TabBarView.swift` | 36px 紧凑栏、胶囊标签、浅色抬起的选中标签、悬停关闭按钮 |
| `ToolPanelView.swift` | 目录与传输的分段面板、细分隔线、紧凑图标工具栏与当前服务器说明 |
| 共享 `TerminalTheme.swift` | 终端基础色、绿色光标、选中背景和全部 16 个 ANSI 色 |

侧栏按任务和节点分组，默认进入任务工作台。后台控制连接与终端窗口分离。

可操作项包括任务提交、远程状态与日志、节点管理、资源监控、侧栏和文件面板收起，以及设置中的终端字号和文件面板显示。外观偏好只写入本机 localStorage，不含凭据。

Windows 保留系统标题栏、最小化/最大化/关闭和窗口缩放行为；内容区域沿用 Mac 的视觉层次。

## 验证

- Vite 生产构建通过。
- Wails Windows amd64 生产构建通过，产物为 `build/bin/SSHFox.exe`。
- `go test ./... -short -timeout 60s` 通过。
- 在实际 WebView2 桌面窗口观察到完整首页、空主机状态、文件面板和连接入口；设置弹窗正常打开和关闭。

本轮设计没有连接外部服务器、修改 SSH 信任记录或保存用户凭据。
