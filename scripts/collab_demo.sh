#!/usr/bin/env bash
# collab_demo.sh — 约 20 秒的协同岛演示（不调用任何模型，只写演示用的交接记录）
# 用法: ./collab_demo.sh
# 流程: ① Claude 和 Gemini 并行出稿 → ② Claude 合并 → ③ Gemini 润色 → ④ GPT 写代码 → ⑤ GPT 审查
set -euo pipefail
B="$(cd "$(dirname "$0")" && pwd)"; E="$B/collab_event.sh"; R="demo$(date +%s)$$"
# 演示记录单独存一个文件，不会挤掉真实的交接记录；每次演示前清空
DATA_DIR="$(/usr/bin/python3 -B "$B/collab_paths.py")"
export COLLAB_EVENTS="$DATA_DIR/demo-events.jsonl"
rm -f -- "$COLLAB_EVENTS"
ev(){ COLLAB_STEP="$1" "$E" "$2" "$3" "$4" "$R-$5" "${6:-}" "${7:-}"; }
"$E" round_start claude claude "$R-round"; sleep 2      # 新一轮：从"什么都没有"开始
ev 1 claude_start claude claude c1 "写自己的方案";  sleep 0.4
ev 1 dispatch     claude gemini g1 "独立出方案" advisor; sleep 4.6
ev 1 claude_done  claude claude c1;                  sleep 0.8
ev 1 return       gemini claude g1;                  sleep 1.2
ev 2 claude_start claude claude c2 "合并定稿";        sleep 2.5
ev 2 claude_done  claude claude c2;                  sleep 0.3
ev 3 dispatch     claude gemini g2 "润色文案" copy;    sleep 3.2
ev 3 return       gemini claude g2;                  sleep 0.8
ev 4 dispatch     claude gpt    o1 "写额度脚本" build;  sleep 3.2
ev 4 return       gpt    claude o1;                  sleep 0.5
ev 5 dispatch     claude gpt    o2 "审查改动" review;   sleep 2.8
ev 5 return       gpt    claude o2
echo "演示结束（约 20 秒）。约 20 秒后全部回到空闲状态。"
