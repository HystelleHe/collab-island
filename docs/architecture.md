# 架构 / Architecture

CollabIsland 是 macOS 菜单栏与刘海界面，汇总本机协作交接与订阅额度。主要入口是原生 App、Claude Code 钩子、Claude Desktop 的本地 MCP，以及从终端运行的协作脚本。

| 目录 | 职责 |
| --- | --- |
| `app/Sources/CollabIsland/` | SwiftUI/AppKit 界面、数据监听、接入设置、项目授权与审批 |
| `app/Sources/CollabHook/` | `collab-hook` 的钩子、命令包装器与 MCP stdio 服务 |
| `app/Sources/CollabMCP/` | 共享目录解析、项目授权、变更校验和事务文件 |
| `app/vendor-src/` | 修改过的 DynamicNotchKit Swift 源码和上游许可证 |
| `scripts/` | 事件写入、额度采样、演示和 CLI 协作脚本 |

App 监听共享数据文件，按事件序列推导每个 agent 的工作状态。Swift helper 与 Bash/Python 写入者使用同一锁文件。额度采样和状态更新可独立运行。旧数据按路径优先级原地读取，见[数据格式](data-formats.md)。

`app/build.sh` 将两个可执行文件放入 `Contents/MacOS/`，运行脚本放入 `Contents/Resources/scripts/`。界面从 bundle 启动额度采样和演示。App 将 helper 和同一个包里的脚本复制到应用支持目录的 `bin/` 与 `bin/scripts/`，供 Claude 通过固定路径调用。启动新包会更新这些副本。

Claude Desktop 通过 [MCP 连接器](mcp.md) 提交任务。runner 将过滤后的项目内容交给已安装的 CLI。协作结果以待审批变更保存，最终文件操作由原生 App 处理。[权限与安全](security.md)
