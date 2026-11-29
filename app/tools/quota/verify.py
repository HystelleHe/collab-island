#!/usr/bin/python3
"""使用隔离 HOME 验证额度采样和原生 App 的过期判断。"""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

NATIVE = Path(__file__).resolve().parents[2]
SCRIPTS = NATIVE.parent / "scripts"
SCRIPT = SCRIPTS / "collab_quota.sh"

SWIFT_CHECK = r'''
import Foundation

let now = Date(timeIntervalSince1970: 1795949820)
let data = Data("""
{
  "updated_at": 1795949820000,
  "codex": {"sampled_at": 1795946220000, "remaining_pct": 8, "resets_at": 1795949820},
  "gemini": {"sampled_at": 1795949820000, "windows": [
    {"minutes": 300, "remaining_pct": 4, "resets_at": "2026-11-29T18:57:00.000+08:00", "sampled_at": null},
    {"minutes": 10080, "remaining_pct": 87, "resets_at": 1795953420}
  ]},
  "claude": {"sampled_at": 1795942620000, "windows": [
    {"minutes": 300, "remaining_pct": 4, "resets_at": 1795953420}
  ]},
  "invalid": {"windows": [null, {"minutes": true, "remaining_pct": 10}]}
}
""".utf8)

let rows = QuotaRow.parse(data)
let codex = rows["codex"]!.displayWindow!
let gemini = rows["gemini"]!.displayWindow!
let claude = rows["claude"]!.displayWindow!
precondition(codex.reset == now && gemini.reset == now)
precondition(codex.isLow(at: now.addingTimeInterval(-0.01)))
precondition(codex.hasReset(at: now) && codex.displayedRemaining(at: now) == 100 && !codex.isLow(at: now))
precondition(gemini.isStale(at: now) && gemini.displayedRemaining(at: now) == 100)
precondition(gemini.deadlines == [now])
precondition(claude.isStale(at: now) && claude.displayedRemaining(at: now) == 4 && !claude.isLow(at: now))
precondition(!claude.isStale(at: now.addingTimeInterval(-0.01)))
precondition(claude.deadlines.contains(now))
precondition(rows["invalid"] == nil && QuotaRow.parse(Data()).isEmpty)
'''


def verify_writer(root):
    home = root / "home"
    codex_home = home / ".codex"
    out = root / "data/quota.json"
    env = dict(os.environ, HOME=str(home), CODEX_HOME=str(codex_home), COLLAB_DATA_DIR=str(out.parent))
    env.pop("COLLAB_QUOTA", None)

    def command(*args):
        return ["/bin/bash", str(SCRIPT), *map(str, args)]

    def run(*args, payload=None):
        kwargs = {"input": json.dumps(payload)} if payload is not None else {"stdin": subprocess.DEVNULL}
        return subprocess.check_output(command(*args), env=env, text=True, timeout=10, **kwargs)

    def quota():
        return json.loads(out.read_text())

    def rollout(directory, name, timestamp, used):
        day = directory / datetime.now().strftime("%Y/%m/%d")
        day.mkdir(parents=True, exist_ok=True)
        data = {"type": "event_msg", "timestamp": timestamp, "payload": {"type": "token_count",
                "rate_limits": {"limit_id": "codex", "primary": {"window_minutes": 10080,
                "used_percent": used, "resets_at": reset}}}}
        with (day / f"rollout-{name}.jsonl").open("a") as stream:
            stream.write(json.dumps(data) + "\n")

    now = time.time()
    reset = int(now) + 3600
    iso = datetime.fromtimestamp(reset, timezone.utc).isoformat()
    rollout(codex_home / "sessions", "local", now - 10, 22)
    run("--no-gemini")
    local = quota()
    assert local["codex"]["remaining_pct"] == 78
    assert local["codex"]["resets_at"] == reset
    assert isinstance(local["codex"]["windows"][0]["resets_at"], str)
    mtime = out.stat().st_mtime_ns
    run("--no-gemini")
    assert out.stat().st_mtime_ns == mtime
    rollout(codex_home / "sessions", "local", now - 5, 26)
    run("--no-gemini")
    assert quota()["codex"]["remaining_pct"] == 74

    private = root / "isolated/sessions"
    rollout(private, "mcp", now, 30)
    run("--codex-session", private)
    assert quota()["codex"]["remaining_pct"] == 70
    rollout(codex_home / "sessions", "local", now - 1, 90)
    run("--no-gemini")
    assert quota()["codex"]["remaining_pct"] == 70
    run("--codex-session", root / "missing")
    assert quota()["codex"]["remaining_pct"] == 70

    run("--claude", 46, iso, 55, iso)
    old_short = quota()["claude"]["windows"][1]
    payload = {"rate_limits": {"seven_day": {"used_percentage": 50, "resets_at": reset}}}
    assert "50%" in run("--claude-statusline", payload=payload)
    assert quota()["claude"]["remaining_pct"] == 50
    assert quota()["claude"]["resets_at"].endswith("Z")
    assert quota()["claude"]["windows"][1] == old_short
    unchanged = out.read_bytes()
    run("--claude-statusline", payload=payload)
    run("--claude-statusline", payload={})
    assert out.read_bytes() == unchanged

    agy = root / "stub-agy"
    trace = root / "agy-calls"
    failure = root / "agy-failure"
    agy.write_text(f"""#!/usr/bin/python3 -B
from pathlib import Path
import sys, time
assert sys.argv[1:] == ["-p", "/usage", "--print-timeout", "60s"]
with Path({str(trace)!r}).open("a") as f:
    f.write("called\\n")
time.sleep(0.4)
if Path({str(failure)!r}).exists():
    sys.exit(1)
print("Gemini\\tFive Hour\\t84%\\t{iso}")
""")
    agy.chmod(0o700)
    processes = [subprocess.Popen(command("--gemini-only", agy), env=env, stdout=subprocess.DEVNULL)
                 for _ in range(5)]
    # Gemini 查询进行中，另一个写入者仍能更新 Claude。
    run("--claude", 30, iso)
    assert all(proc.wait(timeout=10) == 0 for proc in processes)
    sampled = quota()
    assert sampled["gemini"]["five_hour_pct"] == 84 and sampled["gemini"]["sampled_at"]
    assert sampled["claude"]["remaining_pct"] == 70
    run("--gemini-only", agy)
    assert trace.read_text().splitlines() == ["called"]

    # 模拟冷却期已过。失败保留上次数据，下一次立即请求受同一冷却限制。
    sampled["gemini"]["sampled_at"] -= 31 * 60 * 1000
    out.write_text(json.dumps(sampled))
    (out.parent / ".quota-gemini.lock").write_text(str(now - 31 * 60))
    failure.touch()
    run("--gemini-only", agy)
    run("--gemini-only", agy)
    assert trace.read_text().splitlines() == ["called", "called"]
    assert quota() == sampled and not list(out.parent.glob(".quota-*.tmp"))


def verify_data_paths(root):
    hook = NATIVE / ".build/debug/collab-hook"
    assert hook.is_file(), "先在 app/ 运行 swift build"
    home = root / "path-home"
    standard = home / "Library/Application Support/CollabIsland/data"
    legacy = home / "ai-collab/viz/data"
    custom = root / "custom data"
    env = dict(os.environ, HOME=str(home))
    for key in ("COLLAB_DATA_DIR", "COLLAB_EVENTS", "COLLAB_QUOTA"):
        env.pop(key, None)

    def write(expected, label):
        subprocess.run([SCRIPTS / "collab_event.sh", "dispatch", "claude", "gpt", label], env=env, check=True)
        subprocess.run([hook, "emit", "return", "gpt", "claude", label], env=env, check=True)
        subprocess.run([SCRIPT, "--claude", "25", "2030-01-01T00:00:00Z"], env=env,
                       stdout=subprocess.DEVNULL, check=True)
        rows = [json.loads(line) for line in (expected / "events.jsonl").read_text().splitlines()]
        assert [(r["event"], r["task"]) for r in rows[-2:]] == [("dispatch", label), ("return", label)]
        assert rows[-1]["seq"] == rows[-2]["seq"] + 1
        assert json.loads((expected / "quota.json").read_text())["claude"]["remaining_pct"] == 75

    legacy.mkdir(parents=True)
    write(legacy, "legacy")
    assert not standard.exists()
    standard.mkdir(parents=True)
    write(standard, "standard")
    env["COLLAB_DATA_DIR"] = str(custom)
    write(custom, "override")
    print("Shared data directory verified: legacy fallback, standard path, override and shell/Swift pairing.")


if __name__ == "__main__":
    build = NATIVE / ".build"
    build.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="quota-verify-", dir=build) as directory:
        root = Path(directory)
        verify_writer(root)
        verify_data_paths(root)
        main = root / "main.swift"
        main.write_text(SWIFT_CHECK)
        test = root / "verify-quota"
        subprocess.run(["swiftc", "-module-cache-path", str(root / "modules"),
                        NATIVE / "Sources/CollabIsland/Quota.swift", main, "-o", test], check=True)
        subprocess.run([test], check=True)
    print("Quota refresh, concurrency, timestamp compatibility, reset and staleness verified.")
