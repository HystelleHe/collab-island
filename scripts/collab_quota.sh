#!/usr/bin/env bash
# 保留原有命令入口。具体采样和落盘逻辑由同目录的 Python 脚本处理。
SCRIPT_DIR=.
if [[ "${BASH_SOURCE[0]}" == */* ]]; then SCRIPT_DIR="${BASH_SOURCE[0]%/*}"; fi
exec /usr/bin/python3 -B "$SCRIPT_DIR/collab_quota.py" "$@"
