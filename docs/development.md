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

### 无刘海屏手验

先退出当前运行的协同岛。从 `app/` 启动刚打包的版本，在终端查看几何判定日志。

```sh
COLLAB_DEBUG=1 ./build/CollabIsland.app/Contents/MacOS/CollabIsland
```

1. 合盖，仅保留外接屏。无运行任务、近期错误和待审批时，屏顶完全隐藏。运行演示或一轮真实任务，菜单栏下沿正中应出现约 120×6 pt 的蓝色呼吸条。任务结束后应隐藏。待审批呈琥珀色，近期失败呈红色。状态重叠时优先显示红色，其次琥珀色。菜单栏按钮应可正常点击。
2. 将指针移到屏顶中央左右各 160 pt、距顶边 30 pt 以内，或指示条附近。停住约 120 ms 应展开，快速掠过应取消，顶到最上面 2 pt 内应立即展开。空闲时也能唤醒。分别在系统浅色和深色模式下检查卡片、额度条和右键菜单。
3. 指针在触发区或卡片窗口及其 8 pt 外扩范围内时，卡片应保持展开。离开两处约 350 ms 后应隐藏或恢复指示条。中途移回应取消收起。让任务结束或审批状态变化，检查窗口尺寸变化后仍按最新边界判断。
4. 有两块无刘海屏时，把鼠标从卡片快速甩到另一块屏，卡片应收起。开盖切回内建刘海屏后，确认面板回到刘海，两侧图标和原有的 300 ms 展开、350 ms 收起行为仍正常。

## 宣传片录屏演示

打开当前版本的协同岛。录屏前在设置里启用 Gemini、GPT、Claude，设 Claude 为主控，并按 **Gemini / GPT / Claude** 排序。这样 Claude 位于刘海右侧，两条派发光点都能跨过刘海，等待时也会朝同一侧倾斜。录屏时保持真实协作空闲，避免与菜单里的「运行演示」同时运行。

```sh
./scripts/collab_showcase.sh
./scripts/collab_showcase.sh --pause --with-review
./scripts/collab_showcase.sh --speed 2  # 快速走查
```

倒计时固定 3 秒，之后每幕会打印实际起始时间。默认分镜约 76 秒，带审批约 79 秒。`--speed 0.5~2` 缩放分镜的停留时间，App 的动效和状态失效时间按原速运行。`--pause` 在每幕开始前等回车，等待也计入实际时间。看到「现在把鼠标移到刘海上」时悬停 10 秒（默认速度）。额度行显示已有缓存，未缓存的服务会省略，演示期间悬停不会触发用量查询 CLI。

`--with-review` 会建立一次性的 README 项目，位置在 `~/Library/Application Support/CollabIsland-showcase.XXXXXXXX`。到审批幕，在刘海卡片点击「项目变更待处理」，或从右键菜单打开「项目变更审批…」，选择终端里提示的 `showcase-…` 项目，依次点「应用改动」和「撤销」。审批段默认预留 9 秒。`--pause` 会等你按回车开始收尾，适合手动录审批。

交接只写 `demo-events.jsonl`，生成的临时项目、授权和审批记录会在收尾或 Ctrl-C 后清理。旧目录 `~/ai-collab/bin` 使用时，需要把同版本的 `collab_showcase.sh`、`collab_event.sh`、`collab_paths.py` 一起复制过去。启用审批还需要 `collab_showcase_review.py`。

调整分镜和时长时改 `scripts/collab_showcase.sh` 的 `scene`、`event`、`hold`，再用 `--speed 2` 走一遍。失联场景依靠 `collab_event.sh` 的 `COLLAB_TS`（Unix 毫秒），写入时间保留在 `recorded_ts` 供步骤链排序。状态窗口见 `app/Sources/CollabIsland/Store.swift`。

## 调试变量

除 `COLLAB_DEBUG` 也支持打包版外，下表用于 SwiftPM 的 debug 构建。应将渲染路径指向 `.build/` 或自己的测试目录。

| 变量 | 用途 |
| --- | --- |
| `COLLAB_DEBUG=1` | 通过 `NSLog` 记录无刘海屏的监听安装、计时开始或取消、展开和收起，附鼠标坐标、触发区命中和卡片 frame |
| `COLLAB_RENDER` | 预览 PNG 的输出路径，完成后退出 |
| `COLLAB_RENDER_STYLE=floating` | 让 `COLLAB_RENDER` 在浅色背景上渲染实际悬浮卡片的黑底、描边和内容 |
| `COLLAB_RENDER_STYLE=indicator` | 渲染悬浮指示条的静态预览 |
| `COLLAB_RENDER_STATUS=live\|error\|review` | 选择指示条预览颜色，默认 `live` |
| `COLLAB_HOVER_STEP` | 渲染卡片时预选步骤 |
| `COLLAB_SETTINGS_RENDER` / `COLLAB_SETTINGS_TAB` | 导出设置窗口 PNG，可指定设置页索引 0 到 3 |
| `COLLAB_MCP_REVIEW_JOB` / `COLLAB_REVIEW_RENDER` | 打开某个审批回执并导出窗口 PNG |
| `COLLAB_CLAUDE_SETTINGS` | 用测试文件替代 Claude Code 用户配置 |
| `COLLAB_MCP_TESTING` / `COLLAB_MCP_TEST_TIMEOUT` | 在隔离 HOME 下启用假 CLI 与可缩短的任务超时 |

`tools/mcp-runtime/verify.py` 还使用内部的 `COLLAB_MCP_TEST_*` 变量，调用 debug App 的配置和审批测试入口。实际 CLI 手验与发布包使用系统沙箱。

从仓库根目录运行下面的命令，可以在刘海屏上导出无刘海屏的样式。额度行读取已有 `quota.json`，也可用 `COLLAB_DATA_DIR` 指向测试数据目录。

```sh
cd app
swift build
COLLAB_RENDER="$PWD/.build/floating-light.png" COLLAB_RENDER_STYLE=floating .build/debug/CollabIsland
for preview_status in live error review; do
  COLLAB_RENDER="$PWD/.build/indicator-$preview_status.png" COLLAB_RENDER_STYLE=indicator \
    COLLAB_RENDER_STATUS="$preview_status" .build/debug/CollabIsland
done
open .build/floating-light.png .build/indicator-*.png
```

## 维护入口

调整刘海交互看 `app/Sources/CollabIsland/main.swift` 和 `Views.swift`。无刘海屏的触发区、计时、窗口位置和指示条在 `FloatingIsland.swift`，状态信号来自 `Store.swift` 与审批计数。卡片配色与圆角在 vendored DynamicNotchKit 的 `NotchlessView.swift`。数据目录规则同时维护 `app/Sources/CollabMCP/CollabPaths.swift` 与 `scripts/collab_paths.py`。改额度采样看 `scripts/collab_quota.py` 和 `Quota.swift`，改 CLI 策略看 `MCPAdapters.swift`，改审批看 `MCPReviewWindow.swift` 与 `Sources/CollabMCP/` 的事务实现。更新 DynamicNotchKit 时复核鼠标跟踪、收起和展开过渡以及第三方许可。

新增运行脚本时同步检查 `app/build.sh` 的打包清单。更新后重新构建，用上面的验证命令和本地演示验收。
