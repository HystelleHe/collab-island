#!/usr/bin/env bash
# ask_gemini.sh — 让 Gemini 当"军师"：只出主意、只读，不改任何文件。
# 用法: ask_gemini.sh [--copy] <目录> "问题"
#   --copy  文案顾问模式（改写/润色界面文案）
# 本机保持 plan 模式。Figma 白名单由 COLLAB_GEMINI_FIGMA=1 显式启用。
# 环境变量: GEMINI_MODEL (默认 gemini-4-hydrogen-medium), GEMINI_TIMEOUT (默认 300s)
set -euo pipefail
MODE=advisor
if [[ "${1:-}" == "--copy" ]]; then MODE=copy; shift; fi
if [[ $# -lt 2 ]]; then echo "用法: $0 [--copy] <目录> \"问题\"" >&2; exit 2; fi
DIR="$1"; shift; TASK="$*"
[[ -d "$DIR" ]] || { echo "目录不存在: $DIR" >&2; exit 2; }
MODEL="${GEMINI_MODEL:-gemini-4-hydrogen-medium}"
BIN="$(cd "$(dirname "$0")" && pwd)"
COLLAB_DATA_DIR="$(/usr/bin/python3 -B "$BIN/collab_paths.py")"
export COLLAB_DATA_DIR
# 脚本随后切换到项目目录，文件级覆盖也先固定为绝对路径。
if [[ -n "${COLLAB_QUOTA:-}" && "$COLLAB_QUOTA" != /* ]]; then export COLLAB_QUOTA="$PWD/$COLLAB_QUOTA"; fi

read -r -d '' ADVISOR_SETTINGS <<'EOF' || true
{
  "permissions": {
    "allow": [
      "command(ls)",
      "command(pwd)",
      "command(cat)",
      "command(head)",
      "command(tail)",
      "command(wc)",
      "command(stat)",
      "command(diff)",
      "command(grep)",
      "command(git ls-files)",
      "command(git rev-parse)",
      "command(git branch --list)",
      "command(git branch -a)",
      "mcp(figma_figma/whoami)",
      "mcp(figma_figma/get_design_context)",
      "mcp(figma_figma/get_screenshot)",
      "mcp(figma_figma/get_metadata)",
      "mcp(figma_figma/get_comments)",
      "mcp(figma_figma/get_variable_defs)",
      "mcp(figma_figma/get_figjam)",
      "mcp(figma_figma/get_code_connect_map)",
      "mcp(figma_figma/get_context_for_code_connect)",
      "mcp(figma_figma/get_code_connect_suggestions)",
      "mcp(figma_figma/get_libraries)",
      "mcp(figma_figma/search_design_system)",
      "mcp(figma_figma/use_figma)",
      "mcp(figma_figma/create_new_file)",
      "mcp(figma_figma/create_session)",
      "mcp(figma_figma/generate_figma_design)",
      "mcp(figma_figma/generate_diagram)",
      "mcp(figma_figma/generate_image)",
      "mcp(figma_figma/generate_vector_illustration)",
      "mcp(figma_figma/html_to_figma)",
      "mcp(figma_figma/upload_assets)"
    ],
    "deny": [
      "command(rm)",
      "command(mv)",
      "command(cp)",
      "command(mkdir)",
      "command(touch)",
      "command(chmod)",
      "command(chown)",
      "command(tee)",
      "command(find)",
      "command(git add)",
      "command(git commit)",
      "command(git push)",
      "command(git reset)",
      "command(git checkout)",
      "command(git clean)",
      "command(git stash)",
      "write_file(*)",
      "mcp(figma_figma/create_branch)",
      "mcp(figma_figma/send_code_to_figma)",
      "mcp(figma_figma/add_code_connect_map)",
      "mcp(figma_figma/send_code_connect_mappings)",
      "mcp(figma_figma/download_assets)",
      "mcp(figma_figma/export_video)",
      "mcp(figma_figma/create_shader)",
      "mcp(figma_figma/update_shader)",
      "mcp(figma_figma/create_generative_plugin)",
      "mcp(figma_figma/update_generative_plugin)"
    ]
  }
}
EOF

# 未启用时显式拒绝该服务器，避免继承全局 MCP 允许规则。
ADVISOR_SETTINGS="$(/usr/bin/python3 -B -c '
import json, os, re, sys
settings = json.load(sys.stdin)
server = os.environ.get("COLLAB_GEMINI_FIGMA_SERVER", "figma_figma")
if not re.fullmatch(r"[A-Za-z0-9_-]+", server):
    sys.exit("COLLAB_GEMINI_FIGMA_SERVER 只能包含字母、数字、下划线或连字符")
policy = settings["permissions"]
for action in ("allow", "deny"):
    policy[action] = [entry.replace("mcp(figma_figma/", f"mcp({server}/")
                      for entry in policy[action]]
if os.environ.get("COLLAB_GEMINI_FIGMA") != "1":
    policy["allow"] = [entry for entry in policy["allow"] if not entry.startswith("mcp(")]
    for name in sorted({"figma_figma", server}):
        policy["deny"].append(f"mcp({name}/*)")
print(json.dumps(settings))
' <<< "$ADVISOR_SETTINGS")"

if [[ $MODE == copy ]]; then
  RULES="你是文案顾问。直接在回复里给出改写结果，不要写计划文件、不要等待确认。只改写文字，不要编造产品没有的功能。读取已知路径文件优先使用内置 read_file。输出格式：
## 改写版本
## 改动理由（逐条，简短）"
else
  RULES="你是方案顾问，只提供想法和分析。规则：
- 本机：你只能阅读，不得创建、修改或删除本机任何文件，不得运行会改变系统的命令。
- 读文件（包括图片）用内置 read_file；命令只能用 ls、cat、head、tail、wc、stat、diff、grep、git ls-files、git rev-parse、git branch。不要用 file、find、sips、rg、tree 或任何其他命令——无人值守模式下用了会导致整次运行失败、什么都不输出。
- 不确定的事实请标注【待核实】，不要编造。
输出格式：
## 结论（3 句以内）
## 方案要点
## 风险与待核实"
fi
if [[ "${COLLAB_GEMINI_FIGMA:-}" == 1 ]]; then
  RULES="$RULES
- Figma：仅在任务明确要求时使用已获授权的工具，完成后给出文件链接。"
fi

# 交接记录（给协同可视化页面用；记录失败不影响调用）
TASK_ID="g$(date +%s)$$"
SUMMARY="${COLLAB_SUMMARY:-${TASK%%$'\n'*}}"
"$BIN/collab_event.sh" dispatch claude gemini "$TASK_ID" "$SUMMARY" "$MODE" || true

cd "$DIR"
exec 3<&0   # 后台运行时保留原来的 stdin
agy -p "任务：
$TASK

$RULES" --model "$MODEL" --mode plan --sandbox --settings "$ADVISOR_SETTINGS" --print-timeout "${GEMINI_TIMEOUT:-300s}" <&3 &
CHILD=$!
trap 'kill -INT $CHILD 2>/dev/null; for _ in 1 2 3 4 5 6; do kill -0 $CHILD 2>/dev/null || break; sleep 0.5; done; kill -TERM $CHILD 2>/dev/null; wait $CHILD 2>/dev/null; "$BIN/collab_event.sh" error gemini claude "$TASK_ID" "中断" || true; exit 130' INT TERM
set +e; wait $CHILD; RC=$?; set -e
trap - INT TERM
# 查询额度走共享冷却锁，不占用任务的输出和返回时间。
( "$BIN/collab_quota.sh" --gemini-only || true ) </dev/null >/dev/null 2>&1 3<&- &
if [[ $RC -eq 0 ]]; then "$BIN/collab_event.sh" return gemini claude "$TASK_ID" || true
else "$BIN/collab_event.sh" error gemini claude "$TASK_ID" "退出码 $RC" || true; fi
exit $RC
