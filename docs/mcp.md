# Claude Desktop MCP 连接器 / Connector

在打包 App 的「设置 → 接入」查看 Codex CLI（`codex`）和 Antigravity CLI（`agy`）状态，再使用「接入 Claude」。App 管理 `~/Library/Application Support/Claude/claude_desktop_config.json` 中的 `mcpServers.collab-island`。Claude 正在运行时，变更会等到退出后生效。状态显示「已连接」表示收到当前 Claude 进程发出的协议握手。App 若有显式的 `COLLAB_DATA_DIR`，新增 MCP 条目会为 helper 注入该环境变量。改动已有连接的数据目录后，请断开并以新环境重新接入。

项目授权从同一页添加。项目默认只读，提升为协作后，两个适配器都可提交待审批提案。撤销授权或替换授权目录后，已有任务回执和待审变更也会重新核对授权。

服务入口为 `collab-hook mcp`，通过 stdin/stdout 交换逐行 JSON-RPC 消息。

| 工具 | 参数与行为 |
| --- | --- |
| `list_agents` | 返回适配器发现状态及项目授权。适配器已发现和 CLI 已登录是两种不同状态。 |
| `start_job` | 接受 `agent`（`gpt` 或 `gemini`）、`task`、`mode`（`read-only` 或 `collaborate`），可传 `project` 和 `idempotency_key`。协作模式要求项目授权。相同请求默认去重。 |
| `get_job` | 凭 `job_id` 查询状态与结果，`wait_seconds` 最多 10。回执可跨重连使用。 |
| `cancel_job` | 凭 `job_id` 请求取消排队或运行中的任务。 |

runner 与 RPC 连接的生命周期独立，任务最长 6 分钟。审批时在 App 中打开「项目变更审批」，检查文件和 diff，再手动应用或放弃。应用前会检查基线，应用成功后可在窗口撤销。审批、恢复和撤销都走本地事务。[权限与安全](security.md)
