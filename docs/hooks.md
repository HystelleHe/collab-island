# 钩子与终端脚本 / Hooks

`collab-hook` 由 SwiftPM 构建。打包 App 的「设置 → 接入」可以接入 Claude Code 钩子、安装 `~/.local/bin/collab-island` 命令，以及生成协作技能。

| 入口 | 行为 |
| --- | --- |
| `hook --host claude --agent claude` | 从 stdin 读取 Claude Code 钩子 JSON |
| `emit <event> <from> <to> <task> [summary] [kind]` | 直接追加事件 |
| `match "<命令>"` | 输出单行 JSON，标明派发规则是否命中 |
| `wrap --from <A> --to <B> [--summary s] [--kind k] -- <命令> …` | 执行命令，记录交接并透传退出码。子进程收到 `COLLAB_HANDOFF` |

`UserPromptSubmit` 开始记录一轮，`Stop`、`StopFailure` 和 `SessionEnd` 收尾。Bash 的 `PreToolUse`、`PostToolUse`、`PostToolUseFailure` 配对记录派发、返回或错误。匹配检查命令位置，按生效规则顺序取第一条。标为 `selfLogged` 的命令自行写事件，钩子跳过重复记录。规则保存在应用支持目录的 `rules.json`。

Claude Code 的接入和断开通过用户设置中的管理标记定位条目，保存前会备份现有配置。首次接入时若 App 进程设置了 `COLLAB_DATA_DIR`，托管钩子也使用该目录。已有连接如需切换覆盖值，可用新环境启动 App 后断开并重新接入，已生成的协作技能也可重新安装。

终端调用用法见 [Claude 调度模板](../examples/CLAUDE.md)。`COLLAB_SUMMARY` 可指定简短的显示摘要。`COLLAB_ROUND`、`COLLAB_STEP` 可附在事件上。Codex 的订阅额度从本地 rollout 采样，Gemini 按冷却窗口调用 `agy`。Claude 的额度可由 statusline 向 `collab_quota.sh --claude-statusline` 传 JSON，或用 `collab_quota.sh --claude <周已用%> <ISO重置时间> [5小时已用%] [ISO重置时间]` 手动记录。
