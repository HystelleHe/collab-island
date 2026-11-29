#!/usr/bin/env bash
# collab_mark.sh — Claude 标记自己开始/结束干活（让页面能区分并行和串行）。
# 用法: collab_mark.sh round           → 标记新一轮协同开始（页面上清空上一轮的步骤）
#       collab_mark.sh start "摘要"   → 打印任务编号
#       collab_mark.sh done <任务编号>
D="$(cd "$(dirname "$0")" && pwd)"
case "${1:-}" in
  round) "$D/collab_event.sh" round_start claude claude "r$(date +%s)$$" || true ;;
  start) ID="c$(date +%s)$$"; "$D/collab_event.sh" claude_start claude claude "$ID" "${2:-}"; echo "$ID" ;;
  done)  "$D/collab_event.sh" claude_done claude claude "${2:?缺任务编号}" || true ;;
  *) echo "用法: $0 start \"摘要\" | done <任务编号>" >&2; exit 2 ;;
esac
