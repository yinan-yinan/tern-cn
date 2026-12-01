# AGENTS.md — Tern 简体中文插件维护指南 (`tern-cn`)

> [!IMPORTANT]
> **归档说明**：本项目已随 Tern `v0.9.40` 原生内置 43 种界面语言（含简体中文）正式停止更新并归档（最终版本 `v0.6.0`，仅适配 Tern `0.9.33 – 0.9.39`），不再跟进 Tern `0.9.40+` 的设置项、动作列表与 DOM 布局变更。

本仓库是个人维护的 Tern 简体中文汉化插件（基于上游 `upstream`: `maosasagawa/tern-chinese-plugin`），已通过热链接挂载到本机 Tern 插件目录。

## 核心文件职责

| 文件 | 职责 |
| :--- | :--- |
| `plugin.toml` | 插件元数据清单（`id = "tern-cn"`、版本号、描述），声明入口脚本 `window = "window.luau"` 与样式 `styles = ["style.css"]`。 |
| `window.luau` | 窗口级 Luau 主入口：加载词典与更新器模块；构建交互式「中文设置中心」「快捷键管理」与「插件更新」Canvas 面板（含分类导航、搜索、分页、延迟预热 `cx.settings:describe` 缓存、热重载自动重接管、实时写入 `settings.json`）；注册「中文菜单」「检查 Tern 插件更新」与全部内置动作的中文命令面板入口；通过 `tern.override("preferences", ...)` 实现可选接管 `Ctrl+,`。 |
| `plugin_updater.luau` | 插件更新模块：全异步扫描已安装/链接 Tern 插件，基于 `git ls-remote` 与 `raw.githubusercontent.com` / `HEAD.atom` 防限流检测更新，支持可选代理透传、启动延迟静默检查、选择性/批量更新及本地开发链接保护。 |
| `i18n_actions.luau` | 内置动作汉化词典：定义 `M.groups`（9 个功能分组）、`M.actions`（内置 action ID → 分组与中文译名）、`M.palette_commands`（高频命令面板条目）及 `M.get_action_info()` 回退查询。 |
| `i18n_settings.luau` | 设置项汉化词典：定义 `M.categories`（12 个设置分类）、`M.common_enums`（通用枚举值译名）、`M.items`（设置键 → 分类、中文标题、说明与专属 `enums`），以及 `M.get_meta()`（按前缀自动归类未收录键）和 `M.format_enum()`。 |
| `style.css` | 原生界面 CSS 汉化层：通过嵌套 CSS 伪元素替换原生设置弹窗（侧栏与 14 个设置页的标题、说明、分节脚注 `.pf-fn > p`、分段按钮、操作按钮）、命令面板页签/底栏、标签栏按钮与远程主机作用域切换文案。 |
| `tern.d.luau` | 本地生成的 Luau API 类型声明文件（由 `tern plugin types .` 生成，已列入 `.gitignore`，不提交到 Git）。 |

## 本机 Tern 环境信息

- **可执行文件**：`<Tern 安装目录>\tern.exe`（可按本机实际安装路径调整）
  - 后续 Tern 版本升级时，可通过该可执行文件或其内置资源/运行时提取最新设置项列表、内置动作列表及设置面板 DOM 结构，用于对齐 `i18n_settings.luau`、`i18n_actions.luau` 和 `style.css`。
- **用户配置目录**：Windows 为 `%APPDATA%\Tern\`（存放 `settings.json` 及 `plugins\tern-cn` 热链接）。
- **同步上游参考**：原仓库 remote 名为 `upstream`，可按需 `git fetch upstream` 比对上游更新。

## 修改 `style.css` 的防错位原则

1. **优先结构与锚点定位，避免脆弱的纯位置偏移**
   - 跨页面作用域通过 `.pf-nav:has(... .nav-row:nth-of-type(N).on) + .pf-scroll > .pf-doc` 限定，确保进入搜索态（无 `.nav-row.on`）时自动退出分类覆盖。
   - 面对条件渲染的分节或行，优先使用控件结构特征（如 `:has(.pf-sw)`、`:has(.pf-seg:not(.tn-at))`、`:has(.pf-status.tn-up-line)`）、相邻兄弟选择器（`+ section.pf-sec`）及首尾反向锚点（`:first-of-type`、`:last-of-type`、`:nth-last-of-type()`），避免仅依赖易漂移的顺序 `nth-of-type()`。
2. **兼容 Windows 与跨平台 DOM 差异**
   - 同一设置页在 Windows / macOS / Linux 下存在条件项增减（例如 Windows 无内置 `Browser`、无 `Three-finger swipes`、无 macOS 专属 `Thicken text` / `Option as Alt` / `Secure keyboard entry` / `macOS 权限` 或 Linux 驱动脚注；Git 仓库页存在条件分节）。修改任何分节、行或 `.pf-fn > p` 脚注时，必须核对 Windows 实际渲染数量并保持前后锚点闭合，防止整体错位。
   - 隔离远程主机作用域切换控件 `.pf-seg.tn-at`（所有普通分段按钮选择器统一写 `.pf-seg:not(.tn-at)`）。
   - 所有设置行选择器保留 `:not(.pf-key)`，跳过快捷键绑定列表以防误匹配并降低样式重算开销。
3. **防竖排换行与防升级空白**
   - 仅对已明确映射的节点设置 `font-size: 0`，切勿全局隐藏未映射文本，确保 Tern 升级新增设置项时自动回退显示原生英文而非空白行。
   - 对 `.pf-sec-t`、`.pf-lbl > .t`、`.pf-lbl > .h`、`.pf-fn > p` 隐藏原文时，必须同时设置 `max-width: none`（并在通用 `::before` 规则上指定宽度上限），避免与 Tern 0.9.39+ 的 `max-width: 60ch` 叠加产生 `60ch = 0px` 单字竖排问题。
   - 保留包含动态数据的节点原文（如当前版本号、当前绘制设备、会话统计、已安装插件名、远程主机名），不要用伪元素遮挡。
4. **控制样式体积**
   - 保持使用嵌套 CSS，确保 `style.css` 远低于 Tern 的 256 KiB 插件样式大小上限。

## 修改与验证规范

- **每次修改代码或样式后，必须执行以下命令验证零错误**：
  ```powershell
  tern plugin reload tern-cn
  ```
- 必要时执行 `tern plugin list` 确认 `tern-cn` 处于 `ready` 状态且无加载报错。
- 若 Tern 升级后插件 API 有变动，重新运行 `tern plugin types .` 刷新本地 `tern.d.luau`。
