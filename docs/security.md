# 权限与安全 / Permissions and security

## 数据与身份

应用支持目录中的授权、任务、助手日志和接入备份可能包含本机路径、任务内容或其他应用的私密配置。请保管项目授权和任务回执。CLI 原始输出可能留在工作目录的 `.ai-logs/`。事件摘要应使用简短描述，避免把凭据或私密提示词放进摘要。

配置改动由用户在设置中发起。Claude Desktop 接入会备份原配置，并且只有受管理的条目匹配本地所有权记录时才会移除。断开桌面连接前若需要即时收回访问，可先撤销项目授权。

## MCP 适配器和审批

- runner 只接受内置的 GPT 和 Gemini 适配器。MCP 参数不接受任意可执行路径或 shell 命令。CLI 发现检查程序类型、所有者、写权限与真实位置，拒绝从 App 脚本目录和共享数据目录选择适配器。
- 项目先生成过滤后的副本，跳过隐藏项、链接、常见凭证及运行配置。系统沙箱限制适配器的文件访问与进程执行。Codex 使用任务内的 HOME 和有界项目摘录。Gemini 以 plan 模式读取副本，并沿用已登录的系统钥匙串，由系统权限约束。
- 协作提案只允许新增和修改 UTF-8 文本，上限 24 个文件、24 个新增目录，变更前后合计 512 KiB。App 绑定展示时的变更版本，应用和撤销前复查授权、路径与文件基线。事务中断时可从原生审批窗口恢复。

## 直接调用脚本

`ask_gpt.sh` 和 `ask_gemini.sh` 使用本机 CLI 的账号和权限，独立于桌面 MCP 的项目授权与审批。Gemini 使用 plan 模式。本机 Figma 白名单默认关闭，通过 `COLLAB_GEMINI_FIGMA=1` 为单次调用启用。默认服务器 ID 为 `figma_figma`，可通过 `COLLAB_GEMINI_FIGMA_SERVER` 设为本机配置中的服务器 ID。启用后，白名单允许部分 Figma 工具写入远端设计文件。 [Antigravity CLI 权限规则](https://antigravity.google/docs/cli-permissions)
