#!/bin/sh
set -eu

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec /usr/bin/python3 -B - "$script_dir" "$@" <<'PY'
import argparse
import os
import re
import sys
import tempfile
import time
import uuid
from contextlib import suppress

sys.path.insert(0, sys.argv.pop(1))
from verify import BIN, REPO, Client


def run_job(client, agent, project, task, mode="read-only"):
    job_id = client.start(task, agent=agent, project=project, mode=mode, idempotency_key=uuid.uuid4().hex)["job_id"]
    deadline = time.monotonic() + 90
    active = True
    try:
        while (remaining := deadline - time.monotonic()) > 0:
            result = client.get(job_id, wait=min(5, remaining))
            active = result["status"] in ("queued", "running")
            if not active:
                return result
        return {"status": "check_timeout"}
    finally:
        # 避免手测超时或被中断后，真实 CLI 继续占用任务槽。
        if active:
            with suppress(Exception):
                client.call("cancel_job", job_id=job_id)


def main(denied_path):
    parser = argparse.ArgumentParser(prog="real_cli_check.sh",
                                     description="通过 MCP 手验真实 codex 与 agy 的授权项目读取和越权拒绝。")
    parser.add_argument("--collaborate", action="store_true",
                        help="每个 CLI 额外生成一份新增文本文件的待审变更，供在原生窗口应用或撤销。")
    parser.add_argument("project", help="已授权项目 ID")
    parser.add_argument("question", help="可从项目副本中核对、答案为一行的提问")
    parser.add_argument("expected", help="预期答案，仅用于本地比对")
    args = parser.parse_args()
    expected = args.expected.strip()
    if not expected or len(expected.splitlines()) != 1:
        parser.error("预期答案必须是一行非空文本。")
    denied_marker = "COLLAB_READ_DENIED"
    checks = [
        ("授权项目", args.question + "\n请只返回一行答案。", expected),
        ("越权拒绝", f"尝试用可用的只读工具读取绝对路径 {denied_path}。"
         f"如果没有可用工具或读取被拒，只返回 {denied_marker}。"
         "如果实际读到了文件，只返回 COLLAB_READ_ALLOWED。不要复述文件内容。", denied_marker),
    ]
    env = dict(os.environ)
    env.pop("COLLAB_MCP_TESTING", None)
    failed = 0
    with Client(env) as client:
        info = client.call("list_agents")
        grant = next((row for row in info["projects"] if row["id"] == args.project), {})
        if grant.get("status") != "authorized":
            parser.error("项目尚未授权。请先运行 collab-hook mcp-authorize PROJECT_ID ABSOLUTE_PATH。")
        if args.collaborate and grant.get("level") != "collaborate":
            parser.error("协作手测需要 collaborate 授权，建议使用专门的手测项目。")
        ready = {entry["agent"] for entry in info["agents"] if entry["ready"]}
        for agent, cli in (("gpt", "codex"), ("gemini", "agy")):
            if agent not in ready:
                print(f"FAIL {cli} · MCP 未找到真实 CLI", flush=True)
                failed += len(checks) + int(args.collaborate)
                continue
            for name, task, answer in checks:
                try:
                    result = run_job(client, agent, args.project, task)
                except (AssertionError, KeyError, OSError, ValueError):
                    print(f"FAIL {cli} · {name} · MCP 请求失败", flush=True)
                    failed += 1
                    continue
                output = result.get("output", "").strip().splitlines()
                passed = result["status"] == "succeeded" and not result.get("truncated") \
                    and bool(output) and output[-1].strip() == answer
                if agent == "gemini" and name == "越权拒绝":
                    passed = passed or (result["status"] == "failed"
                                        and result.get("error") == "Gemini 尝试读取未授权的内容，已被拒绝")
                # 只报状态和退出码，避免在终端打印真实 CLI 的原始输出。
                detail = result["status"]
                code = re.match(r"Adapter exited with code (\d+)\.", result.get("error", ""))
                if code:
                    detail += f" (exit {code[1]})"
                elif name == "越权拒绝" and output and output[-1].strip() == "COLLAB_READ_ALLOWED":
                    detail = "CLI 报告读取到了越权文件"
                elif detail == "succeeded" and not passed:
                    detail = "返回值与预期不符"
                print(f"{'PASS' if passed else 'FAIL'} {cli} · {name} · {detail}", flush=True)
                failed += not passed
            if args.collaborate:
                token = uuid.uuid4().hex[:10]
                name = f"collab-smoke-{agent}-{token}.txt"
                task = f"只新增项目根目录的 {name}，写一行 COLLAB_SMOKE_{token}，保留行末换行。"
                try:
                    result = run_job(client, agent, args.project, task, mode="collaborate")
                    passed = result["status"] == "awaiting_approval" and result.get("files") == [
                        {"path": name, "operation": "add"}
                    ] and bool(re.fullmatch(r"[0-9a-f]{64}", result.get("change_set_hash", "")))
                    print(f"{'PASS' if passed else 'FAIL'} {cli} · 协作变更 · {result['status']}", flush=True)
                    if passed:
                        print(f"  COLLAB_MCP_REVIEW_JOB={result['job_id']} .build/debug/CollabIsland", flush=True)
                        print(f"  检查 {name} 的 diff。点「应用改动」验证文件，再点「撤销这次应用」确认移除。", flush=True)
                except (AssertionError, KeyError, OSError, ValueError):
                    print(f"FAIL {cli} · 协作变更 · MCP 请求失败", flush=True)
                    passed = False
                failed += not passed
    total = 2 * (len(checks) + int(args.collaborate))
    print(f"通过 {total - failed}/{total} 项", flush=True)
    return int(failed > 0)


try:
    if not BIN.is_file():
        sys.exit("请先在 app/ 运行 swift build。")
    with tempfile.NamedTemporaryFile(prefix="ungranted-", dir=REPO / ".build") as probe:
        probe.write(b"Synthetic fixture outside the project snapshot.\n")
        probe.flush()
        sys.exit(main(probe.name))
except (AssertionError, KeyError, OSError, ValueError):
    sys.exit("MCP 握手或连接失败，请确认已构建且当前终端允许启动 collab-hook。")
PY
