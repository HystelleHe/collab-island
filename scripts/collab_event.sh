#!/usr/bin/env bash
# collab_event.sh — 往协同交接记录里追加一行（给可视化页面用）。失败不影响调用方。
# 用法: collab_event.sh <dispatch|return|error|claude_start|claude_done> <from> <to> <task_id> [摘要] [kind]
# 环境变量: COLLAB_ROUND（本轮编号）, COLLAB_STEP（串行第几步）, COLLAB_TS（Unix 毫秒），均可选。
# 输出默认到共享数据目录；COLLAB_EVENTS 可指定单个日志文件。
SCRIPT_DIR="$(cd -- "$(dirname "$0")" && pwd)" || exit 0
if [[ -n "${COLLAB_EVENTS:-}" ]]; then
  LOG="$COLLAB_EVENTS"
else
  DATA_DIR="$(/usr/bin/python3 -B "$SCRIPT_DIR/collab_paths.py" 2>/dev/null)" || exit 0
  LOG="$DATA_DIR/events.jsonl"
fi
mkdir -p "$(dirname "$LOG")" 2>/dev/null || exit 0
/usr/bin/python3 - "$LOG" "$@" <<'PY' 2>/dev/null || true
import fcntl
import json
import os
import sys
import tempfile
import time

log, ev, frm, to, task = sys.argv[1:6]
summary = sys.argv[6] if len(sys.argv) > 6 else ""
kind = sys.argv[7] if len(sys.argv) > 7 else ""
summary = " ".join(summary.split())
if len(summary) > 24:
    summary = summary[:24] + "…"
directory = os.path.dirname(os.path.abspath(log))
start_for_end = {"return": "dispatch", "error": "dispatch", "claude_done": "claude_start"}
start_events = set(start_for_end.values())
day_ms = 24 * 60 * 60 * 1000
active_ms = 20 * 60 * 1000

# 锁住固定文件，替换日志后并发进程仍会争用同一把锁。
with open(os.path.join(directory, ".events.lock"), "a") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    now = int(time.time() * 1000)
    records = []
    try:
        with open(log, "rb") as f:
            for line in f:
                try:
                    record = json.loads(line)
                except ValueError:
                    continue
                if (isinstance(record, dict) and isinstance(record.get("task"), str)
                        and isinstance(record.get("event"), str) and type(record.get("ts")) is int):
                    records.append(record)
    except FileNotFoundError:
        pass

    stamp = os.environ.get("COLLAB_TS", "")
    ts = int(stamp) if stamp.isascii() and stamp.isdecimal() else now
    rec = {"ts": ts, "event": ev, "from": frm, "to": to, "task": task}
    if ts != now:
        # 补录时保留真实写入顺序。超时和回执耗时仍按实际事件时间计算。
        rec["recorded_ts"] = now
    if summary:
        rec["summary"] = summary
    if kind:
        rec["kind"] = kind
    if os.environ.get("COLLAB_ROUND"):
        rec["round"] = os.environ["COLLAB_ROUND"]
    if os.environ.get("COLLAB_STEP"):
        rec["step"] = os.environ["COLLAB_STEP"]
    records.append(rec)

    # 旧日志按原顺序补齐 seq。按开始事件类型配对，保留最新一次开始的耗时口径。
    seq = 0
    starts = {}
    tasks = {}
    lines = []
    for record in records:
        saved_seq = record.get("seq")
        seq = max(seq + 1, saved_seq) if type(saved_seq) is int else seq + 1
        record["seq"] = seq
        task_id, event, ts = record["task"], record["event"], record["ts"]
        if event in start_events:
            starts[task_id, event] = ts
        elif event in start_for_end:
            start_ts = starts.get((task_id, start_for_end[event]))
            if start_ts is None:
                continue
            if record is rec:
                record["duration_ms"] = ts - start_ts

        line = (json.dumps(record, ensure_ascii=False) + "\n").encode("utf-8")
        lines.append((task_id, line))
        group = tasks.setdefault(task_id, {"last": (ts, seq), "size": 0, "started": None, "ended": False})
        group["last"] = max(group["last"], (ts, seq))
        group["size"] += len(line)
        if event in start_events:
            group["started"] = ts
        elif event in start_for_end:
            group["ended"] = True

    kept = {task_id for task_id, group in tasks.items() if group["last"][0] >= now - 7 * day_ms}
    size = sum(tasks[task_id]["size"] for task_id in kept)

    def eviction_order(task_id):
        group = tasks[task_id]
        active = group["started"] is not None and group["started"] > now - active_ms
        # 先清理已结束任务，再清理过期未完成任务，硬上限不足时才移除近期未完成任务。
        priority = 0 if group["ended"] else 2 if active else 1
        return priority, group["last"]

    for task_id in sorted(kept, key=eviction_order):
        if len(kept) <= 100 and size <= 256 * 1024:
            break
        kept.remove(task_id)
        size -= tasks[task_id]["size"]

    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".events-", suffix=".tmp")
    try:
        with os.fdopen(fd, "wb") as f:
            for task_id, line in lines:
                if task_id in kept:
                    f.write(line)
        os.replace(tmp, log)
    finally:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
PY
exit 0
