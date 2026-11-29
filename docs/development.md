# 构建与维护 / Development

需要 macOS 14 或更高版本、Swift 6 工具链和 `/usr/bin/python3`。本地演示不需要安装或登录模型 CLI。

```sh
cd app
swift build
./build.sh --no-install
open build/CollabIsland.app
```

打包产物位于 `app/build/CollabIsland.app`，使用本机 ad-hoc 签名。省略 `--no-install` 会更新 `~/Applications/CollabIsland.app`。SwiftPM 无法在受限运行环境里启动内层沙箱时，可分别使用 `swift build --disable-sandbox` 和 `./build.sh --no-install --disable-sandbox`。

## 验证

从仓库根目录运行。

```sh
(cd app && swift build)
(cd app && /usr/bin/python3 -B tools/quota/verify.py)
(cd app && /usr/bin/python3 -B tools/mcp-runtime/verify.py)
(cd app && ./build.sh --no-install)
codesign --verify --deep --strict app/build/CollabIsland.app
./scripts/check-sensitive.sh
# git add 后也可直接扫描暂存区
./scripts/check-sensitive.sh --staged
```

额度与 MCP 验证用隔离 HOME。本地验证涵盖写入并发、旧数据目录兼容、CLI 发现与登录状态、MCP 握手、进程回收、提案审批和事务恢复。发版检查扫描 Git 跟踪与未忽略文件，报告命中类别与行号。自制 App 图标使用固定 SHA-256，重新生成后应审阅图标并更新校验值。

如需用已登录的 `codex` 和 `agy` 做集成测试，可为专用测试目录授权，再运行 `cd app && tools/mcp-runtime/real_cli_check.sh <项目ID> '<可核对的问题>' '<预期单行答案>'`。加 `--collaborate` 会额外创建待审提案。手验 App 时运行「演示」并检查卡片是否显示并行步骤、鼠标移入卡片后是否保持展开、移出后是否收起。

## 调试变量

下表用于 SwiftPM 的 debug 构建。应将渲染路径指向 `.build/` 或自己的测试目录。

| 变量 | 用途 |
| --- | --- |
| `COLLAB_RENDER` | 展开卡片 PNG 的输出路径，完成后退出 |
| `COLLAB_HOVER_STEP` | 渲染卡片时预选步骤 |
| `COLLAB_SETTINGS_RENDER` / `COLLAB_SETTINGS_TAB` | 导出设置窗口 PNG，可指定设置页索引 0 到 3 |
| `COLLAB_MCP_REVIEW_JOB` / `COLLAB_REVIEW_RENDER` | 打开某个审批回执并导出窗口 PNG |
| `COLLAB_CLAUDE_SETTINGS` | 用测试文件替代 Claude Code 用户配置 |
| `COLLAB_MCP_TESTING` / `COLLAB_MCP_TEST_TIMEOUT` | 在隔离 HOME 下启用假 CLI 与可缩短的任务超时 |

`tools/mcp-runtime/verify.py` 还使用内部的 `COLLAB_MCP_TEST_*` 变量，调用 debug App 的配置和审批测试入口。实际 CLI 手验与发布包使用系统沙箱。

## 维护入口

调整刘海交互看 `app/Sources/CollabIsland/main.swift` 和 `Views.swift`。数据目录规则同时维护 `app/Sources/CollabMCP/CollabPaths.swift` 与 `scripts/collab_paths.py`。改额度采样看 `scripts/collab_quota.py` 和 `Quota.swift`，改 CLI 策略看 `MCPAdapters.swift`，改审批看 `MCPReviewWindow.swift` 与 `Sources/CollabMCP/` 的事务实现。更新 DynamicNotchKit 时复核鼠标跟踪、收起和展开过渡以及第三方许可。

新增运行脚本时同步检查 `app/build.sh` 的打包清单。更新后重新构建，用上面的验证命令和本地演示验收。
