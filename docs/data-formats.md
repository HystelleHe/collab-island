# 数据目录与格式 / Data files

App、helper 和脚本按以下顺序选择数据目录。

1. 非空的 `COLLAB_DATA_DIR`。相对路径以入口进程的工作目录为基准，跨终端和桌面 App 使用时建议传绝对路径。
2. 新目录不存在且 `~/ai-collab/viz/data` 确实是目录时，继续使用旧目录。
3. `~/Library/Application Support/CollabIsland/data`。

路径切换不会迁移已有文件。`COLLAB_EVENTS` 和 `COLLAB_QUOTA` 继续为直接调用 helper 或脚本提供单文件写入覆盖。App 固定读取共享数据目录中的标准文件名，App 发起的额度采样也写入该目录。运行演示只刷新 `demo-events.jsonl`。应用设置、授权、任务和接入备份仍在数据目录之外的应用支持目录中。

## `events.jsonl`

每行一个 UTF-8 JSON 对象。必填字段为 `ts`（Unix 毫秒整数）、`event`、`from`、`to`、`task`。`seq` 是递增的写入序号，供相同时间戳排序。可选字段为 `summary`、`kind`、`round`、`step`、`duration_ms`，最后一项可由配对的任务起止事件得出。

```jsonl
{"ts":1700000000000,"seq":1,"event":"dispatch","from":"claude","to":"gpt","task":"example","summary":"检查示例","kind":"review"}
{"ts":1700000001000,"seq":2,"event":"return","from":"gpt","to":"claude","task":"example","duration_ms":1000}
```

事件类型为 `dispatch`、`return`、`error`、`claude_start`、`claude_done`、`round_start`。读写者按 `task` 配对开始与结束。写入者使用同目录下的 `.events.lock`，按任务裁剪日志，上限为 7 天、100 个任务和 256 KiB。

## `quota.json`

对象包含 `updated_at`（Unix 毫秒）和 `codex`、`gemini`、`claude`。没有采样时对应值可为 `null`。每项的 `windows` 可含 300 分钟和 10080 分钟窗口，各窗口记录剩余额度（0 到 100）、重置点和采样时间。

```json
{
  "updated_at": 1700000000000,
  "codex": null,
  "gemini": null,
  "claude": {
    "sampled_at": 1700000000000,
    "windows": [
      {"minutes": 10080, "remaining_pct": 75, "resets_at": "2030-01-01T00:00:00Z", "sampled_at": 1700000000000}
    ]
  }
}
```

读取器兼容 ISO 8601 重置时间和旧记录中的 Unix 秒。写入器在锁内合并各 agent 的新样本，再原子替换文件。某次采样失败时保留旧样本。App 会弱化超过 2 小时的采样，重置点到达后会将窗口标记为待刷新。
