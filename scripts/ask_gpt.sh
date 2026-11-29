#!/usr/bin/env bash
# ask_gpt.sh — 让 GPT (Codex) 当"执行者"或"审查员"。这是权限闸门：Claude 不直接调 codex exec。
# 用法:
#   ask_gpt.sh <工作目录> "任务"              # 写代码：只能改该目录（workspace-write 沙箱）
#   ask_gpt.sh --review <工作目录> "审查要求"  # 审查：只读
#   ask_gpt.sh --resume <会话ID> "追加指令"    # 续接上一次会话
# 环境变量: GPT_MODEL (默认跟随 ~/.codex/config.toml), GPT_EFFORT (默认 high)
# 输出: stdout 只打印 GPT 的最终回复；完整日志在 <工作目录>/.ai-logs/
set -euo pipefail
exec 3<&0   # 后台运行子进程时保留原来的 stdin（管道传入的 diff 等）
MODEL_ARGS=(); [[ -n "${GPT_MODEL:-}" ]] && MODEL_ARGS=(-m "$GPT_MODEL"); EFFORT="${GPT_EFFORT:-high}"
SANDBOX=workspace-write; PREFIX="你是严谨的工程师。只修改当前工作目录内的文件。完成后简要列出改了哪些文件、怎么验证。"
refresh_quota() {
  ( "$BIN/collab_quota.sh" --no-gemini || true ) </dev/null >/dev/null 2>&1 3<&- &
}
if [[ "${1:-}" == "--resume" ]]; then
  shift; SID="$1"; shift
  BIN="$(cd "$(dirname "$0")" && pwd)"; TASK_ID="o$(date +%s)$$"
  "$BIN/collab_event.sh" dispatch claude gpt "$TASK_ID" "${COLLAB_SUMMARY:-续接：$*}" resume || true
  codex exec ${MODEL_ARGS[@]+"${MODEL_ARGS[@]}"} -c model_reasoning_effort="\"$EFFORT\"" --skip-git-repo-check resume "$SID" "$*" <&3 &
  CHILD=$!
  trap 'kill -INT $CHILD 2>/dev/null; for _ in 1 2 3 4 5 6; do kill -0 $CHILD 2>/dev/null || break; sleep 0.5; done; kill -TERM $CHILD 2>/dev/null; wait $CHILD 2>/dev/null; "$BIN/collab_event.sh" error gpt claude "$TASK_ID" "中断" || true; exit 130' INT TERM
  set +e; wait $CHILD; RC=$?; set -e
  trap - INT TERM
  if [[ $RC -eq 0 ]]; then
    "$BIN/collab_event.sh" return gpt claude "$TASK_ID" || true
    refresh_quota
  else
    "$BIN/collab_event.sh" error gpt claude "$TASK_ID" "退出码 $RC" || true
  fi
  exit $RC
fi
if [[ "${1:-}" == "--review" ]]; then
  shift; SANDBOX=read-only
  PREFIX="你是代码审查员，只读不改。只拦严重问题（算错钱、丢数据、越权、安全漏洞、明显 bug）。输出：## 结论(通过/不通过) ## 严重问题 ## 建议(可选)"
fi
if [[ $# -lt 2 ]]; then echo "用法见脚本头部注释" >&2; exit 2; fi
DIR="$(cd "$1" && pwd)"; shift; TASK="$*"
LOGDIR="$DIR/.ai-logs"; mkdir -p "$LOGDIR"
BIN="$(cd "$(dirname "$0")" && pwd)"; TASK_ID="o$(date +%s)$$"
TS=$(date +%Y%m%d-%H%M%S); LOGBASE="$LOGDIR/gpt-$TS-$TASK_ID"
OUT="$LOGBASE.md"; RUN_LOG="$LOGBASE.log"
KIND=build; [[ $SANDBOX == read-only ]] && KIND=review
"$BIN/collab_event.sh" dispatch claude gpt "$TASK_ID" "${COLLAB_SUMMARY:-${TASK%%$'\n'*}}" "$KIND" || true
codex exec -C "$DIR" -s "$SANDBOX" ${MODEL_ARGS[@]+"${MODEL_ARGS[@]}"} -c model_reasoning_effort="\"$EFFORT\"" \
  --skip-git-repo-check -o "$OUT" "$PREFIX

任务：
$TASK" > "$RUN_LOG" 2>&1 <&3 &
CHILD=$!
trap 'kill -INT $CHILD 2>/dev/null; for _ in 1 2 3 4 5 6; do kill -0 $CHILD 2>/dev/null || break; sleep 0.5; done; kill -TERM $CHILD 2>/dev/null; wait $CHILD 2>/dev/null; "$BIN/collab_event.sh" error gpt claude "$TASK_ID" "中断" || true; exit 130' INT TERM
set +e; wait $CHILD; RC=$?; set -e
trap - INT TERM
if [[ $RC -ne 0 ]]; then "$BIN/collab_event.sh" error gpt claude "$TASK_ID" "Codex 失败" || true; echo "Codex 失败，日志: $RUN_LOG" >&2; tail -5 "$RUN_LOG" >&2; exit 1; fi
"$BIN/collab_event.sh" return gpt claude "$TASK_ID" || true
SID=$(grep -m1 -oE 'session id: [0-9a-f-]+' "$RUN_LOG" | awk '{print $3}' || true)
cat "$OUT"
RC=0
if [[ -n "$SID" ]]; then
  echo -e "\n[会话ID: $SID ，可用 --resume 续接]"
else
  # 保留原脚本缺少会话 ID 时的退出码。
  RC=1
fi

/usr/bin/python3 - "$LOGDIR" <<'PY' 2>/dev/null || true
import os
import stat
import sys
import time

directory = sys.argv[1]
now = time.time()
age_cutoff = now - 14 * 24 * 60 * 60
recent_cutoff = now - 5 * 60
suffixes = (".md", ".log")
groups = {}
with os.scandir(directory) as entries:
    for entry in entries:
        stem, suffix = os.path.splitext(entry.name)
        if not stem.startswith("gpt-") or suffix not in suffixes:
            continue
        try:
            info = entry.stat(follow_symlinks=False)
        except FileNotFoundError:
            continue
        if stat.S_ISREG(info.st_mode):
            groups[stem] = max(groups.get(stem, info.st_mtime), info.st_mtime)

# 用两份日志中较新的修改时间排序，旧命名和单份失败日志也参与清理。
for index, (stem, mtime) in enumerate(sorted(groups.items(), key=lambda group: (group[1], group[0]), reverse=True)):
    if index < 50 and mtime >= age_cutoff:
        continue
    if mtime > recent_cutoff:
        continue

    # 删除前复查一组中的两个文件，避免碰到刚更新的日志。
    paths = []
    for suffix in suffixes:
        path = os.path.join(directory, stem + suffix)
        try:
            info = os.stat(path, follow_symlinks=False)
        except FileNotFoundError:
            continue
        if stat.S_ISREG(info.st_mode):
            if info.st_mtime > recent_cutoff:
                break
            paths.append(path)
    else:
        for path in paths:
            try:
                os.unlink(path)
            except FileNotFoundError:
                pass
PY
if [[ $RC -eq 0 ]]; then
  refresh_quota
fi
exit "$RC"
