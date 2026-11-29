#!/usr/bin/env bash
# 宣传片录屏分镜。所有交接都走演示日志，审批只针对临时 README。
set -euo pipefail
umask 077

usage() {
  printf '用法：%s [--pause] [--speed 0.5~2] [--with-review]\n' "${0##*/}"
}

speed=1
pause=0
with_review=0
while (($#)); do
  case "$1" in
    --pause) pause=1 ;;
    --with-review) with_review=1 ;;
    --speed)
      if [[ ! "${2:-}" =~ ^([0-9]+([.][0-9]+)?|[.][0-9]+)$ ]] ||
         ! LC_ALL=C awk -v n="$2" 'BEGIN { exit !(n >= 0.5 && n <= 2) }'; then
        usage >&2
        exit 2
      fi
      speed="$2"
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done

scripts="$(cd -- "$(dirname "$0")" && pwd)"
writer="$scripts/collab_event.sh"
python=/usr/bin/python3
review_helper="$scripts/collab_showcase_review.py"
if [[ ! -x "$writer" || ! -f "$scripts/collab_paths.py" ]] ||
   { ((with_review)) && [[ ! -f "$review_helper" ]]; }; then
  printf '演示依赖缺失，请使用同一版本的 scripts/ 文件。\n' >&2
  exit 1
fi

data="$("$python" -B "$scripts/collab_paths.py")"
export COLLAB_EVENTS="$data/demo-events.jsonl"
export COLLAB_ROUND="showcase-$(date +%s)-$$"
unset COLLAB_TS COLLAB_STEP
lock="$data/.showcase.lock"
mkdir -p -- "$data"
if ! mkdir -- "$lock"; then
  printf '无法锁定演示目录，请确认没有其他录屏演示正在运行。\n' >&2
  exit 1
fi

sleep_pid=
review_project=
review_id=
cleanup_review() {
  if [[ -n "$review_project" ]]; then
    "$python" -B "$review_helper" cleanup "$review_project" "$review_id" || return
    review_project=
  fi
}
cleanup() {
  local result=$?
  trap - EXIT
  trap '' INT TERM HUP
  if [[ -n "$sleep_pid" ]]; then
    kill "$sleep_pid" 2>/dev/null || true
    wait "$sleep_pid" 2>/dev/null || true
  fi
  rm -f -- "$COLLAB_EVENTS" || result=1
  cleanup_review || result=1
  rmdir -- "$lock" || result=1
  exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

wait_seconds() {
  sleep "$1" &
  sleep_pid=$!
  wait "$sleep_pid"
  sleep_pid=
}

hold() {
  wait_seconds "$(LC_ALL=C awk -v seconds="$1" -v speed="$speed" 'BEGIN { printf "%.3f", seconds / speed }')"
}

scene_no=0
scene() {
  if ((pause)); then
    printf '按回车开始第 %d 幕…' "$scene_no"
    IFS= read -r || { printf '\n输入结束，清理演示。\n' >&2; exit 1; }
  fi
  local elapsed=$((SECONDS - start))
  printf '[第 %d 幕 %02d:%02d] %s\n' "$scene_no" "$((elapsed / 60))" "$((elapsed % 60))" "$1"
  scene_no=$((scene_no + 1))
}

event() {
  local step="$1" type="$2" from="$3" to="$4" task="$COLLAB_ROUND-$5"
  COLLAB_STEP="$step" "$writer" "$type" "$from" "$to" "$task" "${6:-}" "${7:-}"
  # 事件写入器对常规调用者静默失败。录屏需要马上发现本幕是否成功写入。
  local last
  last="$(tail -n 1 -- "$COLLAB_EVENTS")"
  if [[ "$last" != *"\"task\": \"$task\""* || "$last" != *"\"event\": \"$type\""* ||
        ( -n "${COLLAB_TS:-}" && "$last" != *'"recorded_ts": '* ) ]]; then
    printf '第 %d 幕写入失败，请检查数据目录和 collab_event.sh 版本。\n' "$((scene_no - 1))" >&2
    exit 1
  fi
}

printf '协同岛录屏演示，3 秒后开始。\n'
for count in 3 2 1; do
  printf '%d…\n' "$count"
  wait_seconds 1
done
start=$SECONDS

scene '开场，清空演示记录'
rm -f -- "$COLLAB_EVENTS"
hold 4

scene 'Claude 接到需求，开始写方案'
event '' round_start claude claude round
event 1 claude_start claude claude brief '梳理需求'
hold 5
event 1 claude_done claude claude brief

scene 'Claude 并行派发设计方案和技术方案，等待回复'
event 2 dispatch claude gemini design '出设计方案' advisor
event 2 dispatch claude gpt tech '出技术方案' advisor
hold 8

scene 'Gemini 和 GPT 先后交回方案'
event 2 return gemini claude design
hold 2.2
event 2 return gpt claude tech
hold 0.8

# 最后一个 return 自动触发 synth。发 claude_start 会把它盖成 write。
scene 'Claude 合并定稿，观察整理摇摆'
hold 8

scene 'GPT 写代码，观察执行动效'
event 3 dispatch claude gpt build '写代码' build
hold 5.5
event 3 return gpt claude build
hold 1.5

scene 'GPT 审查改动，观察审查动效'
event 4 dispatch claude gpt review '审查改动' review
hold 4.5
event 4 return gpt claude review
hold 1.5

scene 'Gemini 润色文案出错，Claude 重派后成功交回'
event 5 dispatch claude gemini copy '润色文案' copy
hold 1.5
event 5 error gemini claude copy '润色失败'
hold 5
event 6 dispatch claude gemini retry '重试润色文案' copy
hold 2.5
event 6 return gemini claude retry
hold 1

scene 'GPT 失联，观察灰色闪烁'
# 多回拨一秒，确保跨过 App 的严格超时边界。
lost_ts="$("$python" -B -c 'import time; print(int(time.time() * 1000) - 1201000)')"
COLLAB_TS="$lost_ts" event 7 dispatch claude gpt lost '核对交付说明' build
hold 6

scene '展开步骤链和额度行'
# 用一次正常结项重新起算 20 秒 live 窗口，兼顾慢速和分段录制。
event 8 claude_start claude claude recap '整理交接记录'
event 8 claude_done claude claude recap
if [[ -t 1 ]]; then
  printf '\n\033[1;33m>>> 现在把鼠标移到刘海上 <<<\033[0m\n\n'
else
  printf '\n>>> 现在把鼠标移到刘海上 <<<\n\n'
fi
hold 10

if ((with_review)); then
  scene '待审 README 改动，打开审批并依次点击「应用改动」「撤销」'
  review_parent="$HOME/Library/Application Support"
  mkdir -p -- "$review_parent"
  review_id="$("$python" -B -c 'import uuid; print(uuid.uuid4().hex + uuid.uuid4().hex)')"
  review_project="$(mktemp -d "$review_parent/CollabIsland-showcase.XXXXXXXX")"
  "$python" -B "$review_helper" publish "$review_project" "$review_id"
  printf '审批列表中请选择演示项目 %s。\n' "showcase-${review_id:0:12}"
  hold 9
fi

scene '移开鼠标，图标回到空闲'
if ((!with_review)); then
  hold 6
fi
rm -f -- "$COLLAB_EVENTS"
cleanup_review
hold 3
printf '演示结束。\n'
