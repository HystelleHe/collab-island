#!/usr/bin/env python3
"""协同岛额度采样。文件里只保留额度、采样时间和刷新所需的少量元数据。"""

import argparse
from datetime import datetime, timedelta, timezone
import fcntl
import json
import math
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from collab_paths import data_directory

SHORT, WEEK = 300, 10080
GEMINI_INTERVAL = 30 * 60
ROLLOUT_TAIL_BYTES = 1024 * 1024


def now_ms():
    return time.time_ns() // 1_000_000


def mapping(value):
    return value if isinstance(value, dict) else {}


def number(value):
    if isinstance(value, bool):
        return None
    try:
        n = float(value)
        return n if math.isfinite(n) else None
    except (TypeError, ValueError, OverflowError):
        return None


def epoch_seconds(value):
    if isinstance(value, str):
        try:
            date = datetime.fromisoformat(value.replace("Z", "+00:00"))
            return date.timestamp() if date.tzinfo is not None else None
        except (ValueError, OverflowError, OSError):
            return None
    seconds = number(value)
    return seconds if seconds is not None and 0 < seconds < 253402300800 else None


def remaining(value):
    n = number(value)
    return None if n is None or not 0 <= n <= 100 else round(n)


def from_used(value):
    n = number(value)
    return None if n is None or n < 0 else remaining(100 - min(n, 100))


def make_window(minutes, pct, reset, sampled, require_reset=False):
    seconds = epoch_seconds(reset)
    if pct is None or (require_reset and seconds is None):
        return None
    # 保留网页和旧版读取器使用的 ISO 格式，包括 Claude statusline 提供的 Unix 秒。
    if seconds is not None and not isinstance(reset, str):
        reset = datetime.fromtimestamp(seconds, timezone.utc).isoformat().replace("+00:00", "Z")
    return dict(minutes=minutes, remaining_pct=pct,
                resets_at=reset if seconds is not None else None, sampled_at=sampled)


def compatible_row(windows, agent):
    # Codex 的第一项对应 primary。Claude / Gemini 的旧顶层字段对应周窗口。
    weekly = next((w for w in windows if w["minutes"] == WEEK), None)
    short = next((w for w in windows if w["minutes"] == SHORT), None)
    main = windows[0] if agent == "codex" else weekly
    row = dict(sampled_at=max((w.get("sampled_at") or 0 for w in windows), default=0) or None,
               windows=windows)
    if main:
        reset = main["resets_at"]
        if agent == "codex" and isinstance(reset, str):
            reset = int(epoch_seconds(reset))
        row.update(remaining_pct=main["remaining_pct"], resets_at=reset)
        if agent != "gemini":
            row["used_pct"] = 100 - main["remaining_pct"]
    if short and agent != "codex":
        row.update(five_hour_pct=short["remaining_pct"], five_hour_resets_at=short["resets_at"])
    return row


def rollout_candidates(root):
    # Codex 按本地日期分目录。只枚举近期目录，用文件元数据判断是否需要打开内容。
    today = datetime.now().date()
    cutoff = time.time() - 10 * 86400
    candidates = []
    root = root.resolve()
    for days in range(11):
        directory = root / (today - timedelta(days=days)).strftime("%Y/%m/%d")
        if directory.resolve() != directory:
            continue
        for path in directory.glob("rollout-*.jsonl"):
            try:
                info = path.lstat()
            except OSError:
                continue
            if stat.S_ISREG(info.st_mode) and info.st_mtime >= cutoff:
                candidates.append((info.st_mtime_ns, info.st_size, info.st_ino, path))
    return sorted(candidates, reverse=True)[:5]


def codex_window(data, sampled):
    data = mapping(data)
    minutes = number(data.get("window_minutes"))
    if minutes is None or not minutes.is_integer() or not 0 < minutes <= 525600:
        return None
    return make_window(int(minutes), from_used(data.get("used_percent")), data.get("resets_at"), sampled)


def rollout_sample(path, mtime, size):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as rollout:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return None
            start = max(0, size - ROLLOUT_TAIL_BYTES)
            rollout.seek(start)
            lines = rollout.read(ROLLOUT_TAIL_BYTES).split(b"\n")
    except OSError:
        return None
    for line in reversed(lines[1:] if start else lines):
        if b'"rate_limits"' not in line:
            continue
        try:
            event = mapping(json.loads(line))
        except (ValueError, RecursionError):
            continue
        payload = mapping(event.get("payload"))
        if event.get("type") != "event_msg" or payload.get("type") != "token_count":
            continue
        limits = mapping(payload.get("rate_limits"))
        if limits.get("limit_id") not in (None, "codex"):
            continue
        seconds = epoch_seconds(event.get("timestamp"))
        sampled = round(seconds * 1000) if seconds is not None else mtime // 1_000_000
        windows = [w for key in ("primary", "secondary") if (w := codex_window(limits.get(key), sampled))]
        if windows:
            return compatible_row(windows, "codex")


def read_codex(root, seen):
    candidates = rollout_candidates(root)
    signatures = [[str(path), mtime, size, inode] for mtime, size, inode, path in candidates]
    samples = [sample for (mtime, size, _, path), signature in zip(candidates, signatures)
               if signature not in seen and (sample := rollout_sample(path, mtime, size))]
    return max(samples, key=lambda row: row["sampled_at"], default=None), signatures


def read_gemini(out, explicit_binary):
    # 这把锁覆盖整个查询。先记下尝试时间，失败也会进入冷却期。
    binary = explicit_binary or shutil.which("agy")
    if not binary:
        for directory in (Path.home() / ".local/bin", Path("/opt/homebrew/bin"), Path("/usr/local/bin")):
            binary = shutil.which("agy", path=str(directory))
            if binary:
                break
    if not binary:
        return []
    if not os.path.isabs(binary):
        binary = os.path.abspath(binary)

    with (out.parent / ".quota-gemini.lock").open("a+", encoding="utf-8") as gate:
        try:
            fcntl.flock(gate, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return []
        gate.seek(0)
        last = number(gate.read()) or 0
        now = time.time()
        if 0 <= now - last < GEMINI_INTERVAL:
            return []
        # 新版已有成功采样、锁刚初始化时也遵守冷却。旧版 Gemini 缺少采样时间，允许补采。
        sampled = number(mapping(read_json(out).get("gemini")).get("sampled_at")) or 0
        if 0 <= now - sampled / 1000 < GEMINI_INTERVAL:
            return []
        write_lock_data(gate, str(now))
        try:
            probe = subprocess.run([binary, "-p", "/usage", "--print-timeout", "60s"],
                                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                   cwd="/tmp", encoding="utf-8", errors="replace", timeout=65)
        except (OSError, subprocess.TimeoutExpired):
            return []
        if probe.returncode != 0:
            return []
        windows = {}
        sampled = now_ms()
        for line in probe.stdout.splitlines():
            parts = line.split("\t")
            if len(parts) < 4 or not parts[0].startswith("Gemini"):
                continue
            minutes = WEEK if "Weekly" in parts[1] else SHORT if "Five Hour" in parts[1] else None
            if minutes and (w := make_window(minutes, remaining(parts[2].rstrip("%")), parts[3].strip(), sampled, True)):
                windows[minutes] = w
        return list(windows.values())


def read_json(path):
    try:
        with path.open(encoding="utf-8") as stream:
            return mapping(json.load(stream))
    except (FileNotFoundError, ValueError):
        return {}


def write_lock_data(lock, value):
    lock.seek(0)
    lock.truncate()
    lock.write(value)
    lock.flush()


def write_quota(out, quota):
    fd, tmp = tempfile.mkstemp(dir=out.parent, prefix=".quota-", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(quota, f, ensure_ascii=False)
        os.replace(tmp, out)
    finally:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass


def old_windows(old):
    sampled = number(old.get("sampled_at"))
    rows = {}
    # 旧版本可能只有顶层窗口字段。
    for minutes, p, r in ((WEEK, "remaining_pct", "resets_at"), (SHORT, "five_hour_pct", "five_hour_resets_at")):
        if w := make_window(minutes, remaining(old.get(p)), old.get(r), sampled):
            rows[minutes] = w
    entries = old.get("windows")
    for entry in entries if isinstance(entries, list) else []:
        entry = mapping(entry)
        minutes = entry.get("minutes")
        if isinstance(minutes, int) and (w := make_window(
                minutes, remaining(entry.get("remaining_pct")), entry.get("resets_at"),
                number(entry.get("sampled_at", sampled)))):
            rows[minutes] = w
    return rows


def merge_windows(old, incoming, agent, statusline):
    windows = old_windows(old)
    changed = False
    for w in incoming:
        prev = windows.get(w["minutes"])
        if prev and (number(prev["sampled_at"]) or 0) > w["sampled_at"]:
            continue
        # statusline 也会因界面事件重绘。同一份数值不会被重新标为新采样。
        if statusline and prev:
            old_reset = epoch_seconds(prev["resets_at"])
            new_reset = epoch_seconds(w["resets_at"])
            if old_reset is not None and new_reset < old_reset:
                continue
            if prev["sampled_at"] and old_reset == new_reset and prev["remaining_pct"] == w["remaining_pct"]:
                continue
        windows[w["minutes"]] = w
        changed = True
    return compatible_row(list(windows.values()), agent) if changed else None


def claude_statusline():
    try:
        limits = mapping(mapping(json.load(sys.stdin)).get("rate_limits"))
    except (ValueError, RecursionError):
        return []
    sampled = now_ms()
    windows = []
    for key, minutes in (("seven_day", WEEK), ("five_hour", SHORT)):
        data = mapping(limits.get(key))
        if w := make_window(minutes, from_used(data.get("used_percentage")), data.get("resets_at"), sampled, True):
            windows.append(w)
    return windows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--no-gemini", action="store_true")
    mode.add_argument("--codex-session", type=Path, metavar="SESSIONS_DIR")
    mode.add_argument("--gemini-only", nargs="?", const="", metavar="AGY")
    mode.add_argument("--claude", nargs="+", metavar="VALUE")
    mode.add_argument("--claude-statusline", action="store_true")
    args = parser.parse_args()
    out = Path(os.environ.get("COLLAB_QUOTA") or data_directory() / "quota.json").absolute()
    out.parent.mkdir(parents=True, exist_ok=True)
    gemini = []
    claude = []
    if args.claude is not None:
        if not 2 <= len(args.claude) <= 4:
            parser.error("--claude 需要周已用%、周重置时间，可附 5 小时已用% 和重置时间")
        wk, wr, fh, fr = (args.claude + ["", ""])[:4]
        sampled = now_ms()
        claude = [make_window(WEEK, from_used(wk), wr, sampled, True)]
        if fh:
            claude.append(make_window(SHORT, from_used(fh), fr, sampled, bool(fr)))
        if not all(claude):
            parser.error("Claude 百分比或重置时间无效")
    elif args.claude_statusline:
        claude = claude_statusline()
        if not claude:
            return
    elif not args.no_gemini and args.codex_session is None:
        gemini = read_gemini(out, args.gemini_only)

    # 某个 agent 的失败不影响其旧快照。全部写入沿用原锁、读后合并、原子替换。
    with (out.parent / ".quota.lock").open("a+", encoding="utf-8") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        quota = dict.fromkeys(("updated_at", "codex", "gemini", "claude"))
        quota.update(read_json(out))
        changed = False
        new_signatures = None
        if args.gemini_only is None and not (args.claude or args.claude_statusline):
            if args.codex_session is not None:
                codex, _ = read_codex(args.codex_session, [])
            else:
                lock.seek(0)
                try:
                    seen = json.load(lock)
                except ValueError:
                    seen = []
                home = Path(os.environ.get("CODEX_HOME") or Path.home() / ".codex")
                codex, signatures = read_codex(home / "sessions", seen if isinstance(seen, list) else [])
                if signatures != seen:
                    new_signatures = signatures
            if codex and codex["sampled_at"] > (number(mapping(quota["codex"]).get("sampled_at")) or 0):
                quota["codex"] = codex
                changed = True
        for key, incoming in (("gemini", gemini), ("claude", claude)):
            if incoming and (row := merge_windows(mapping(quota[key]), incoming, key, args.claude_statusline)):
                quota[key] = row
                changed = True
        if changed:
            quota["updated_at"] = now_ms()
            write_quota(out, quota)
        # 先提交额度。写入失败时，下次仍可从相同 rollout 重试。
        if new_signatures is not None:
            write_lock_data(lock, json.dumps(new_signatures))

    if args.claude_statusline:
        print(" · ".join(f'{"5h" if w["minutes"] == SHORT else "7d"} {w["remaining_pct"]}% 剩余' for w in claude))
    else:
        print(json.dumps(quota["claude"] if args.claude else quota, ensure_ascii=False))


if __name__ == "__main__":
    main()
