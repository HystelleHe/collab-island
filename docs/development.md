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
(cd app && mkdir -p .build && swiftc -module-cache-path .build/floating-module-cache \
  Sources/CollabIsland/FloatingState.swift Sources/CollabIsland/StepColumns.swift \
  tools/floating/check.swift -o .build/floating-check && .build/floating-check)
(cd app && ./build.sh --no-install)
codesign --verify --deep --strict app/build/CollabIsland.app
./scripts/check-sensitive.sh
# git add 后也可直接扫描暂存区
./scripts/check-sensitive.sh --staged
```

额度与 MCP 验证用隔离 HOME。本地验证涵盖写入并发、旧数据目录兼容、CLI 发现与登录状态、MCP 握手、进程回收、提案审批和事务恢复。无刘海屏离线检查直接编译 Swift 源码，覆盖 Chrome 全屏标签关闭键坐标、顶边停留、拖动和点击冷却、动画反转、减弱动态及结束提示。分列检查覆盖真实任务、演示并行派发、八步宽度和窄宽度裁列。发版检查扫描 Git 跟踪与未忽略文件，报告命中类别与行号。自制 App 图标使用固定 SHA-256，重新生成后应审阅图标并更新校验值。

如需用已登录的 `codex` 和 `agy` 做集成测试，可为专用测试目录授权，再运行 `cd app && tools/mcp-runtime/real_cli_check.sh <项目ID> '<可核对的问题>' '<预期单行答案>'`。加 `--collaborate` 会额外创建待审提案。手验 App 时运行「演示」并检查卡片是否显示并行步骤、鼠标移入卡片后是否保持展开、移出后是否收起。

### 无刘海屏手验

先退出当前运行的协同岛。从 `app/` 启动刚打包的版本，在终端查看几何判定日志。

```sh
COLLAB_DEBUG=1 ./build/CollabIsland.app/Contents/MacOS/CollabIsland
```

1. 合盖，仅保留外接屏。运行演示或一轮真实任务。检查菜单栏正中黑岛紧贴屏顶、高度与菜单栏一致、下角为圆角。图标分布、主控位置、空闲变暗、等待倾斜和 `+N` 应与内置屏一致。跨侧交接光点应飞过中央留空，错误用原有红色状态提示，待审批用琥珀色图标。卡片关闭时点击应穿过黑岛。空闲时黑岛淡出并移除。
2. 将指针顶到屏幕最上沿 2 pt 内、中央左右各 100 pt 内，停住约 250 ms 应展开。快速掠过、在岛内但离顶边超过 2 pt、按住任意鼠标键拖动、点击后 500 ms 内都应保持关闭。全屏 Chrome 里在顶部正中下方停住并点击标签关闭键，确认不会展开。检查岛与卡片过渡顺畅，贴顶卡片上角为直角，额度、审批和右键菜单可用。
3. 从卡片和 2 pt 顶边带甩开鼠标。日志 `leave` → `collapse animation start` 应约 100 ms，随后约 200 ms 到 `window closed`。分别在宽限内、收回中移回卡片或顶到最上沿，确认取消或平滑反转，同一轮只有一条开窗日志。卡片收回后，有活动时黑岛恢复。启用系统「减弱动态效果」后，卡片应在宽限结束时直接收起，黑岛保持静止。
4. 在任务运行中切入原生全屏，再测试浏览器视频或应用自己的铺满全屏。动态图应消失，退出全屏后恢复。普通桌面也测试菜单栏自动隐藏，确认菜单栏收起时动态图随之消失。对于程序化窗口变化，系统已授权辅助功能时会额外接收窗口缩放和焦点通知，基础检测使用前台应用、Space、菜单栏和鼠标窗口操作事件。
5. 在桌面和全屏各完整结束一轮任务。鼠标停在屏幕下方，最后任务结束约 2 秒后卡片应出现一次，约 1.8 秒后自动收回。第二次让鼠标在展示期间移入，确认卡片保持展开，移出后收起。展示期间继续在原应用输入，确认键盘焦点未切换。再测试两秒内开始新任务、清除演示记录、启动时只有旧完成记录和失联超时，确认无额外提示。
6. 鼠标跨屏甩开后确认卡片收起。展开或收回途中开盖切到内建刘海屏，旧面板应关闭。刘海两侧图标和原来的 300 ms 展开、350 ms 收起行为应正常。两种屏幕的步骤链都应横排。起点相差至多 5 秒并且与列首确实重叠的步骤同列，最多三行。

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
| `COLLAB_RENDER_STYLE=floating` | 在浅色背景上渲染贴顶卡片，显示直角、侧边及底边描边 |
| `COLLAB_RENDER_STYLE=indicator` | 渲染复用两侧 logo 的模拟刘海静态预览 |
| `COLLAB_RENDER_MENU_BAR=light\|dark` | 选择预览的菜单栏背景，默认 `light` |
| `COLLAB_RENDER_STATUS=live\|error\|review` | 分别预览运行、错误或审批，默认展示混合状态和 `+N` |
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
for menu_bar in light dark; do
  COLLAB_RENDER="$PWD/.build/indicator-$menu_bar.png" COLLAB_RENDER_STYLE=indicator \
    COLLAB_RENDER_MENU_BAR="$menu_bar" .build/debug/CollabIsland
done
open .build/floating-light.png .build/indicator-light.png .build/indicator-dark.png
```

## 维护入口

无刘海屏的触发区、停留、点击冷却、收回和结束提示在 `FloatingState.swift`，窗口位置和系统事件订阅在 `FloatingIsland.swift`。菜单栏黑岛与全屏判定在 `FloatingMenuBar.swift`，两侧的图标和飞行动效在 `Views.swift`，显示信号来自 `Store.swift` 的活动、飞行光点和审批计数。两种屏幕共享 `StepColumns.swift` 的分列规则和宽度常量。最近八步各占一列时共 376 pt，宽度不足时从最早一列起裁掉。更改这些规则后重跑离线检查。结束提示要求任务有明确回执，使用事件的 `round` 或 `round_start` 标记去重。旧日志无轮次标记时，每次从忙碌转为稳定空闲视为一轮。贴顶卡片的描边和圆角在 vendored DynamicNotchKit 的 `NotchlessView.swift`。

调整刘海交互看 `app/Sources/CollabIsland/main.swift` 和 `Views.swift`。数据目录规则同时维护 `app/Sources/CollabMCP/CollabPaths.swift` 与 `scripts/collab_paths.py`。改额度采样看 `scripts/collab_quota.py` 和 `Quota.swift`，改 CLI 策略看 `MCPAdapters.swift`，改审批看 `MCPReviewWindow.swift` 与 `Sources/CollabMCP/` 的事务实现。更新 DynamicNotchKit 时复核鼠标跟踪、收起和展开过渡以及第三方许可。

新增运行脚本时同步检查 `app/build.sh` 的打包清单。更新后重新构建，用上面的验证命令和本地演示验收。
