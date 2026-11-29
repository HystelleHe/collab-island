#!/usr/bin/python3
"""在仓库 .build 下隔离 HOME 和项目，验证真实 MCP/runner 与假 CLI。"""

import base64
import ctypes
import hashlib
import json
import os
import plistlib
import select
import shlex
import signal
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path


REPO = Path(__file__).resolve().parents[2]
BIN = REPO / ".build/debug/collab-hook"
MODE = {"mode": "read-only"}
PROTOCOL = "2025-03-26"
CLI_STATUS_STUB = r'''#!/usr/bin/python3 -B
import json, os, sys
from pathlib import Path

assert "OPENAI_API_KEY" not in os.environ
state = Path.home() / "cli-state"
case = state.read_text() if state.exists() else "signed-in"
if Path(sys.argv[0]).name == "codex":
    assert sys.argv[1:] == ["login", "status"]
    if case == "signed-out":
        print("Not logged in", file=sys.stderr)
        sys.exit(1)
    if case == "unknown":
        sys.exit(2)
    print("Logged in using ChatGPT", file=sys.stderr)
    sys.exit(0)

assert sys.argv[1] == "acp"
init = json.loads(input())
assert init["method"] == "initialize"
print(json.dumps({"jsonrpc": "2.0", "id": init["id"], "result": {"protocolVersion": 1}}), flush=True)
request = json.loads(input())
assert request["method"] == "session/list" and request["params"] == {}
if case == "signed-in":
    response = {"result": {"sessions": []}}
else:
    response = {"error": {"code": -32000, "message": "Authentication required" if case == "signed-out" else "Unknown error"}}
print(json.dumps({"jsonrpc": "2.0", "id": request["id"], **response}), flush=True)
'''
STUB = r'''#!/usr/bin/python3 -B
from datetime import datetime, timedelta, timezone
import json, os, signal, subprocess, sys, time, traceback
from pathlib import Path

def log_exception(kind, value, frames):
    with open(STUB_ERROR, "a", encoding="utf-8") as log:
        traceback.print_exception(kind, value, frames, file=log)

sys.excepthook = log_exception
argv = sys.argv[1:]
if argv[:2] == ["-p", "/usage"]:
    assert Path(sys.argv[0]).name == "agy"
    assert Path(os.environ["HOME"]) == Path(TRACE).parent / "home"
    assert argv == ["-p", "/usage", "--print-timeout", "60s"]
    reset = (datetime.now(timezone.utc) + timedelta(hours=1)).isoformat()
    print(f"Gemini\tFive Hour\t86%\t{reset}")
    sys.exit(0)
prompt = argv[-1]
task = prompt.rsplit("\n任务：\n", 1)[-1]
cwd = Path.cwd()
mode = "gpt" if Path(sys.argv[0]).name == "codex" else "gemini"
assert not os.getenv("OPENAI_API_KEY")
assert not os.getenv("CODEX_REMOTE")
assert cwd.name == "workspace" and cwd.parent.parent.name == "jobs"
assert os.environ["TMPDIR"] == str(cwd.parent / "tmp")
assert os.environ["CFFIXED_USER_HOME"] == os.environ["HOME"]

policy = None
if mode == "gpt":
    assert os.environ["HOME"] == str(cwd.parent / "cli-home")
    assert os.environ["CODEX_HOME"] == str(cwd.parent / "cli-home/.codex")
    assert argv[:5] == ["exec", "-s", "read-only", "-C", str(cwd)]
    assert "--ignore-user-config" in argv and "--ignore-rules" in argv
    assert "approval_policy=\"never\"" in argv and "shell_tool" in argv
    assert argv[-2] == "--"
    if task == "empty-project":
        assert "--ephemeral" not in argv and cwd.parent.stat().st_mode & 0o777 == 0o700
        sessions = Path(os.environ["CODEX_HOME"]) / "sessions" / datetime.now().strftime("%Y/%m/%d")
        sessions.mkdir(parents=True)
        entry = {"timestamp": time.time(), "type": "event_msg", "payload": {"type": "token_count",
                 "rate_limits": {"limit_id": "codex", "primary": {"used_percent": 25,
                 "window_minutes": 10080, "resets_at": int(time.time()) + 86400}}}}
        (sessions / "rollout-quota.jsonl").write_text(json.dumps(entry) + "\n")
else:
    assert Path(os.environ["HOME"]) == Path(TRACE).parent / "home"
    assert not (cwd.parent / "cli-home").exists() and not os.getenv("CODEX_HOME")
    assert os.getenv("CASCADE_ENABLE_MCP_TOOLS") == "false"
    assert argv[:4] == ["--mode", "plan", "--sandbox", "--settings"]
    assert argv[-2] == "--print"
    policy = json.loads(Path(argv[4]).read_text())
    assert policy["allowNonWorkspaceAccess"] is False
    assert "enableBrowser" not in policy
    assert policy["toolPermission"] == "request-review"
    assert policy["permissions"]["allow"] == ["read_file(.)"]
    assert set(policy["permissions"]["deny"]) >= {
        "command(*)", "write_file(*)", "mcp(*)", "read_url(*)", "execute_url(*)", "download_url(*)"
    }

child = None
if task.startswith("long:"):
    child = subprocess.Popen(["/usr/bin/python3", "-B", "-c",
                              "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(60)"],
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
guardian = os.getppid()
runner = int(os.environ["COLLAB_MCP_TEST_RUNNER_PID"])
record = {"task": task, "agent": mode, "cwd": str(cwd), "pid": os.getpid(), "runner": runner,
          "guardian": guardian, "child": child.pid if child else None,
          "files": sorted(str(path.relative_to(cwd)) for path in cwd.rglob("*") if path.is_file()),
          "has_source": "project-visible-marker" in prompt, "has_secret": "outside-secret-marker" in prompt,
          "has_executable_bit": os.access(cwd / "Code.swift", os.X_OK),
          "policy_generated": policy is not None,
          "sandbox": (cwd.parent / "adapter.sb").read_text()}

with open(TRACE, "a", encoding="utf-8") as trace:
    trace.write(json.dumps(record) + "\n")
if task.startswith("long:"):
    time.sleep(60)
elif task == "restart-fetch":
    time.sleep(1.2)
elif task == "huge-output":
    sys.stdout.write("测" * 50000)
    sys.exit(0)
elif task == "invalid-utf8":
    sys.stdout.buffer.write(b"\xff" * 65536)
    sys.exit(0)
elif task == "adapter-failure":
    sys.exit(7)
elif task == "gemini-denied":
    print("Tool call auto-denied in headless mode: permission denied", file=sys.stderr)
    sys.exit(1)
elif task in ("gemini-denied-success", "gemini-denied-stdout"):
    stream = sys.stderr if task == "gemini-denied-success" else sys.stdout
    print('a tool required the "read_file" permission that headless mode cannot prompt for, so it was auto-denied',
          file=stream)
    sys.exit(0)
elif task == "collab:gpt":
    print("""--- a/Code.swift
+++ b/Code.swift
@@ -1 +1 @@
-let source = "project-visible-marker"
+let source = "updated"
--- /dev/null
+++ b/docs/notes.txt
@@ -0,0 +1 @@
+keep two spacesTRAILING
\\ No newline at end of file""".replace("TRAILING", "  "))
    sys.exit(0)
elif task == "collab:gpt-wrong-hunk":
    print("--- a/Code.swift\n+++ b/Code.swift\n@@ -1 +1 @@\n-wrong baseline\n+changed")
    sys.exit(0)
elif task == "collab:gpt-outside":
    print("--- /dev/null\n+++ b/../outside\n@@ -0,0 +1 @@\n+outside")
    sys.exit(0)
elif task.startswith("collab:"):
    case = task.split(":", 1)[1]
    edits = {
        "pair": [("Code.swift", "change first\n"), ("Second.txt", "change second\n")],
        "new": [("new.txt", "replacement\n")],
        "binary": [("binary.txt", "line\u0000"),
                   ("Code.swift", "would otherwise be allowed\n")],
        "delete": [("Code.swift", None)],
        "batch-delete": [(f"file-{i}.txt", None) for i in range(4)],
        "outside": [("../outside", "write")],
        "absolute": [("/private/tmp/outside.txt", "write")],
        "git": [(".git/config", "write")],
        "credential": [("docs/user-credentials.json", "write")],
        "nested": [("new-directory/sub/file.txt", "new nested\n")],
        "symlink-dir": [("link-dir/a.txt", "write")],
        "link": [("link.txt", "write")],
        "hardlink": [("hardlink.txt", "write")],
        "duplicate": [("New.txt", "first"), ("new.txt", "second")],
        "noop": [("Code.swift", 'let source = "project-visible-marker"\n')],
    }[case]
    print("```json")
    print(json.dumps({"files": [{"path": path, "content": content} for path, content in edits]}))
    print("```")
    sys.exit(0)

print("result " + task)
'''


class Client:
    def __init__(self, env, protocol=PROTOCOL):
        self.proc = subprocess.Popen([str(BIN), "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=env, cwd=BIN.parent, bufsize=0)
        self.sequence = 0
        self.buffer = b""
        self.waiting = {}
        try:
            result = self.request("initialize", protocolVersion=protocol)
            expected = protocol if protocol == PROTOCOL else "2025-11-25"
            assert result["protocolVersion"] == expected, result
            self.send("notifications/initialized", notification=True)
        except BaseException:
            self.stop()
            raise

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.stop()

    def stop(self, terminate=False):
        if self.proc.poll() is None:
            if terminate:
                self.proc.terminate()
            self.proc.stdin.close()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)
                raise
        self.proc.stdout.close()
        self.proc.stderr.close()

    def send(self, method, notification=False, **params):
        self.sequence += 1
        request = {"jsonrpc": "2.0", "method": method, "params": params}
        if not notification:
            request["id"] = self.sequence
        self.proc.stdin.write(json.dumps(request).encode() + b"\n")
        return self.sequence

    def receive(self, request_id, timeout=13):
        deadline = time.monotonic() + timeout
        while request_id not in self.waiting:
            if b"\n" in self.buffer:
                line, self.buffer = self.buffer.split(b"\n", 1)
                response = json.loads(line)
                self.waiting[response["id"]] = response
                continue
            remaining = deadline - time.monotonic()
            assert remaining > 0 and select.select([self.proc.stdout], [], [], remaining)[0], request_id
            data = os.read(self.proc.stdout.fileno(), 64 * 1024)
            assert data, (request_id, self.proc.poll())
            self.buffer += data
        response = self.waiting.pop(request_id)
        assert response.get("jsonrpc") == "2.0" and "result" in response, response
        return response["result"]

    def request(self, method, **params):
        return self.receive(self.send(method, **params))

    def call(self, name, *, error=None, **arguments):
        result = self.request("tools/call", name=name, arguments=arguments)
        return unpack(result, error)

    def start(self, task, *, agent="gpt", mode="read-only", **kwargs):
        return self.call("start_job", agent=agent, task=task, mode=mode, **kwargs)

    def get(self, job_id, wait=0, *, error=None):
        return self.call("get_job", job_id=job_id, wait_seconds=wait, error=error)


def unpack(result, error=None):
    value = result["content"][0]["text"]
    if error is not None:
        assert result["isError"] and error in value, result
        return value
    assert not result["isError"], result
    return json.loads(value)


def event_id(job_id):
    return "mcp-" + hashlib.sha256(job_id.encode()).hexdigest()


def lines(path):
    if not path.exists():
        return []
    records = []
    for line in path.read_text().splitlines():
        try:
            records.append(json.loads(line))
        except json.JSONDecodeError:
            pass
    return records


def until(fn, secs=5):
    deadline = time.monotonic() + secs
    while time.monotonic() < deadline:
        value = fn()
        if value:
            return value
        time.sleep(0.025)
    raise AssertionError("等待条件超时")


def gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def verify_profile(source):
    # 受限终端不能再应用 Seatbelt，但可以让系统编译生成的规则。
    lib = ctypes.CDLL("/usr/lib/libsandbox.1.dylib")
    lib.sandbox_create_params.restype = ctypes.c_void_p
    lib.sandbox_free_params.argtypes = [ctypes.c_void_p]
    lib.sandbox_compile_string.argtypes = [ctypes.c_char_p, ctypes.c_void_p, ctypes.POINTER(ctypes.c_char_p)]
    lib.sandbox_compile_string.restype = ctypes.c_void_p
    lib.sandbox_free_profile.argtypes = [ctypes.c_void_p]
    lib.sandbox_free_error.argtypes = [ctypes.c_char_p]
    params = lib.sandbox_create_params()
    error = ctypes.c_char_p()
    try:
        compiled = lib.sandbox_compile_string(source.encode(), params, ctypes.byref(error))
        assert compiled, error.value
        lib.sandbox_free_profile(compiled)
    finally:
        if error:
            lib.sandbox_free_error(error)
        lib.sandbox_free_params(params)


def verify_gemini_scope(profile, home, work, outside):
    # 按操作检查白名单，防止真实 HOME 或某个状态子目录意外变成读写例外。
    def filters(operation):
        rule = profile.split(f"(deny {operation}\n", 1)[1].split("\n\n", 1)[0]
        return {entry.strip() for entry in rule.rstrip().removesuffix(")))").splitlines()[2:]}

    def literal(path):
        return f'(literal "{path}")'

    def subpath(path):
        return f'(subpath "{path}")'

    read = filters("file-read-data")
    metadata = filters("file-read-metadata")
    write = filters("file-write*")
    state = home / ".gemini"
    assert literal("/") in read
    home_reads = {subpath(state), literal(home / ".local/bin/agy"), subpath(work / "workspace"),
                  subpath(work / "tmp"), literal(work / "agy-settings.json"),
                  subpath(home / "Library/Keychains")}
    assert {item for item in read if str(home) in item} == home_reads
    assert {item for item in metadata if str(home) in item} == home_reads | {
        literal(home / ".local"), literal(home / ".local/bin"), literal(home / "Library"),
        *(literal(parent) for parent in [work, *work.parents] if parent == home or home in parent.parents)
    }
    assert filters("file-read-xattr") == read
    assert write == {subpath(work / "tmp"), literal("/dev/null")} | {
        subpath(state / "antigravity-cli" / child) for child in ("cache", "log", "conversations", "brain")
    }
    assert filters("process-exec") == {literal(home / ".local/bin/agy"), literal("/usr/bin/security")}
    assert str(outside) not in profile and subpath("/") not in profile


def verify_desktop(home, env, support):
    app = BIN.with_name("CollabIsland")
    settings = home / "Library/Application Support/Claude/claude_desktop_config.json"
    settings.parent.mkdir(parents=True)
    backups = support / "backups"

    def run(operation, *, error=None, directory=None, data_dir=None):
        options = dict(env, COLLAB_MCP_TEST_DESKTOP=operation)
        if data_dir is not None:
            options["COLLAB_MCP_TEST_DESKTOP_DATA_DIR"] = str(data_dir)
        if directory is not None:
            options["COLLAB_MCP_TEST_DIRECTORY"] = str(directory)
        result = subprocess.run([app], env=options, capture_output=True, text=True, timeout=8)
        if error:
            assert result.returncode and error in result.stderr, result
        else:
            assert result.returncode == 0, result
        return result.stdout.strip()

    assert run("status") == "unconfigured"
    for bad in (b'{"preferences":', b'{"preferences": [1,]}', b'{"mcpServers": {},}',
                b'{"mcpServers": {}, "mcpServers": {}}', b'{"mcpServers": [], "x": 1}',
                b'{"preferences": {"n": 01}}', b'{"preferences": {"n": "\\x"}}',
                b'{"preferences": true} {}'):
        settings.write_bytes(bad)
        run("connect", error="JSON 对象")
        assert settings.read_bytes() == bad and not backups.exists()

    entry = {"command": str(support / "bin/collab-hook"), "args": ["mcp"]}
    for custom in ({"command": "/some/other/tool"}, entry):
        collision = json.dumps({"mcpServers": {"collab-island": custom, "collab-probe": True}})
        settings.write_text(collision)
        for operation in ("connect", "disconnect"):
            run(operation, error="接入记录不一致")
            assert settings.read_text() == collision and not backups.exists()

    # 先安排，模拟 Claude 又保存一次 preferences，再处理真正退出后的最新版本。
    settings.write_text('{"preferences":{"locale":"en"}}')
    assert run("defer") == "connect"
    assert not backups.exists() and "mcpServers" not in json.loads(settings.read_text())
    assert run("cancel") == "unconfigured"
    assert run("defer") == "connect"
    original = (
        b'{\n  "mcpServers": { "collab-probe" : {"command":"/probe","args":[]}, "other": null },\n'
        b'  "preferences": {"theme": "dark", "huge": ' + b'1234567890' * 4 + b'}\n}\n'
    )
    settings.write_bytes(original)
    settings.chmod(0o640)
    subprocess.run(["/usr/bin/xattr", "-w", "com.collabisland.verify", "owned-by-claude", settings], check=True)
    assert run("apply") == "written"
    connected = settings.read_bytes()
    parsed = json.loads(connected)
    assert parsed["mcpServers"].pop("collab-island") == entry
    assert parsed == json.loads(original)
    assert b'1234567890' * 4 in connected
    assert b'"collab-probe" : {"command":"/probe","args":[]}' in connected
    assert stat.S_IMODE(settings.stat().st_mode) == 0o640
    assert subprocess.check_output(["/usr/bin/xattr", "-p", "com.collabisland.verify", settings]).strip() == b"owned-by-claude"
    present = list(backups.glob("claude-desktop-*.json"))
    assert len(present) == 1 and present[0].read_bytes() == original
    assert stat.S_IMODE(present[0].stat().st_mode) == 0o600
    assert run("connect") == "written"
    assert settings.read_bytes() == connected and len(list(backups.iterdir())) == 1

    parsed["mcpServers"]["collab-island"] = dict(entry, env={"EXTRA": "user-added"})
    changed = json.dumps(parsed)
    settings.write_text(changed)
    run("disconnect", error="接入记录不一致")
    assert settings.read_text() == changed and len(list(backups.iterdir())) == 1
    settings.write_bytes(connected)
    assert run("defer-disconnect") == "disconnect"
    assert settings.read_bytes() == connected and len(list(backups.iterdir())) == 1
    assert run("apply") == "unconfigured"
    assert settings.read_bytes() == original and len(list(backups.iterdir())) == 2
    assert run("disconnect") == "unconfigured"
    assert settings.read_bytes() == original and len(list(backups.iterdir())) == 2

    # 覆盖缺少配置、缺少 mcpServers，以及 Claude 重排后条目位于首行或中间。
    settings.unlink()
    assert run("connect") == "written"
    assert json.loads(settings.read_text()) == {"mcpServers": {"collab-island": entry}}
    assert run("disconnect") == "unconfigured"
    assert json.loads(settings.read_text()) == {"mcpServers": {}}
    custom_data = home / "data with spaces"
    assert run("connect", data_dir=custom_data) == "written"
    server = json.loads(settings.read_text())["mcpServers"]["collab-island"]
    assert server == dict(entry, env={"COLLAB_DATA_DIR": str(custom_data)})
    assert run("disconnect") == "unconfigured"
    settings.write_text('{"preferences": {"flags": [false, null, "x"]}}')
    assert run("connect") == "written"
    settings.write_text(json.dumps({"mcpServers": {"first": False, "collab-island": entry, "last": True}}))
    assert run("disconnect") == "unconfigured"
    assert json.loads(settings.read_text()) == {"mcpServers": {"first": False, "last": True}}

    project = home / "desktop-project"
    project.mkdir()
    grants = support / "project-grants.json"

    def grant():
        return next((r for r in json.loads(grants.read_bytes()) if r["directory"] == str(project)), None)

    run("add-project", directory=project)
    original_grant = grant()
    assert original_grant["level"] == "read-only"
    run("add-project", directory=project)
    assert grant() == original_grant
    run("collaborate", directory=project)
    elevated = grant()
    assert elevated["level"] == "collaborate" and elevated["generation"] != original_grant["generation"]
    run("read-only", directory=project)
    assert grant()["level"] == "read-only" and grant()["generation"] != elevated["generation"]
    run("revoke-project", directory=project)
    assert grant() is None

    print("Claude Desktop config verified: strict JSON, ownership, deferred merge, backups, permissions, project grants")


def verify_cli_status(home, env, support):
    bins = home / ".local/bin"

    def status():
        return json.loads(subprocess.check_output([BIN, "mcp-cli-status"], env=env, timeout=10))

    assert status() == {"gpt": "missing", "gemini": "missing"}
    for name in ("agy", "codex"):
        program = bins / name
        program.write_text(CLI_STATUS_STUB)
        program.chmod(0o700)
    assert status() == {"gpt": "signedIn", "gemini": "signedIn"}
    contents = home / "Renamed.app/Contents"
    packaged = contents / "Resources/scripts"
    packaged.mkdir(parents=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "local.ai-collab.island.native"}))
    # 即使 CLI 在别处有可执行的软链接，数据目录和随 App 安装的脚本也不能成为适配器。
    for name, directory, agent in [
        ("codex", Path(env["COLLAB_DATA_DIR"]), "gpt"),
        ("agy", support / "bin/scripts", "gemini"),
        ("agy", packaged, "gemini"),
    ]:
        directory.mkdir(parents=True, exist_ok=True)
        launcher = bins / name
        target = directory / name
        launcher.rename(target)
        launcher.symlink_to(target)
        assert status()[agent] == "missing"
        launcher.unlink()
        target.rename(launcher)
    (home / "cli-state").write_text("signed-out")
    assert status() == {"gpt": "signedOut", "gemini": "signedOut"}
    (home / "cli-state").write_text("unknown")
    assert status() == {"gpt": "unknown", "gemini": "unknown"}
    (home / "cli-state").unlink()

    # 只有有效 initialize 才应该留下时间戳。
    handshake = support / "last-handshake"
    assert not handshake.exists()
    invalid = subprocess.run([BIN, "mcp"], env=env, capture_output=True, timeout=5,
                             input=b'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}\n')
    assert json.loads(invalid.stdout)["error"]["code"] == -32602
    assert not handshake.exists()
    start = time.time()
    with Client(env):
        assert start <= float(handshake.read_text()) <= time.time()
    print("CLI detection and MCP handshake verified")


def verify(base):
    home = base / "home"
    bin_dir = home / ".local/bin"
    bin_dir.mkdir(parents=True)
    project = base / "project"
    project.mkdir()
    source = project / "Code.swift"
    source.write_text("let source = \"project-visible-marker\"\n")
    source.chmod(0o700)
    for name in [".env", "secrets.json", "AGENTS.md", "mcp_config.json"]:
        (project / name).write_text("outside-secret-marker")
    outside = base / "outside"
    outside.write_text("outside-secret-marker")
    state = home / ".gemini/antigravity-cli"
    state.mkdir(parents=True)
    (state / "cache").symlink_to(outside)
    (project / "symlink.swift").symlink_to(outside)
    os.link(outside, project / "hardlink.swift")
    (project / ".git").mkdir()
    (project / ".git" / "config").write_text("outside-secret-marker")
    trace = base / "invocations.jsonl"
    stub_errors = base / "stub-errors.log"
    data = base / "runtime data"
    events = data / "events.jsonl"
    env = {"HOME": str(home), "COLLAB_DATA_DIR": str(data), "COLLAB_MCP_TESTING": "1",
           "PATH": "", "OPENAI_API_KEY": "stub-only", "CODEX_REMOTE": "stub-override"}
    support = home / "Library/Application Support/CollabIsland"
    jobs = support / "jobs"
    quota_file = data / "quota.json"
    verify_desktop(home, env, support)
    verify_cli_status(home, env, support)
    for name in ["agy", "codex"]:
        stub = bin_dir / name
        stub.write_text(STUB.replace("TRACE", repr(str(trace))).replace("STUB_ERROR", repr(str(stub_errors))))
        stub.chmod(0o700)

    def authorize(path):
        subprocess.run([BIN, "mcp-authorize", "demo", path], env=env, check=True)

    def invocation(task):
        return until(lambda: next((r for r in lines(trace) if r["task"] == task), None))

    def check_group(record):
        for name in ["pid", "child", "guardian"]:
            if record[name]:
                until(lambda: gone(record[name]))

    expected = {}
    authorize(project)
    # 旧授权没有 level，应仍可读取项目，且默认只读。
    grant_file = support / "project-grants.json"
    legacy = json.loads(grant_file.read_text())
    del legacy[0]["level"]
    grant_file.write_text(json.dumps(legacy))
    with Client(env) as first:
        tools = first.request("tools/list")["tools"]
        descriptions = {t["name"]: t["description"] for t in tools}
        assert set(descriptions) == {"list_agents", "start_job", "get_job", "cancel_job"}, tools
        assert "get_job" in descriptions["start_job"] and "job_id" in descriptions["start_job"]
        assert "10 seconds" in descriptions["get_job"] and "CollabIsland review window" in descriptions["get_job"]
        agents = first.call("list_agents")
        assert {s["agent"]: s["ready"] for s in agents["agents"]} == {"gpt": True, "gemini": True}, agents
        assert agents["projects"] == [{"id": "demo", "status": "authorized", "level": "read-only"}], agents
        assert stat.S_IMODE(jobs.stat().st_mode) == 0o700
        assert first.request("ping") == {}

        for kwargs, reason in [
            ({"project": str(project)}, "Invalid project"),
            ({"project": "unknown"}, "not authorized"),
            ({"project": "../demo"}, "not authorized"),
            ({"project": None}, "Invalid project"),
            ({"command": "/bin/sh"}, "Unexpected argument"),
        ]:
            first.call("start_job", agent="gpt", task="reject", **MODE, **kwargs, error=reason)
        first.call("start_job", agent="gpt", task="reject", mode="workspace-write", error="read-only")
        first.call("start_job", agent="figma", task="reject", **MODE, error="read-only")
        first.start("reject", mode="collaborate", project="demo", error="collaboration authorization")
        first.start("reject", mode="collaborate", error="collaboration authorization")
        first.get("../events.jsonl", error="Invalid job_id")
        first.get("0" * 64, error="Unknown job_id")
        first.get("0" * 64, 10.1, error="wait_seconds")
        first.get("0" * 64, True, error="wait_seconds")

        prompt = "--mode auto; $(touch SHOULD_NOT_EXIST)\n\"逐行保留\""
        gpt = first.start(prompt, project="demo")
        # 指纹与阶段 2 的磁盘格式兼容，升级时同请求仍返回旧回执。
        phase_two = {"agent": "gpt", **MODE, "task": prompt, "project": legacy[0]}
        payload = json.dumps(phase_two, ensure_ascii=False, sort_keys=True, separators=(",", ":")).replace("/", r"\/")
        assert json.loads((jobs / (gpt["job_id"] + ".json")).read_text())["fingerprint"] == hashlib.sha256(payload.encode()).hexdigest()
        gemini = first.start("设计建议", agent="gemini", project="demo")
        empty = first.start("empty-project")
        for receipt, task in [(gpt, prompt), (gemini, "设计建议"), (empty, "empty-project")]:
            job_id = receipt["job_id"]
            result = first.get(job_id, 5)
            assert result["status"] == "succeeded", (result, stub_errors.read_text() if stub_errors.exists() else "")
            assert result["output"].strip() == "result " + task, result
            assert result["truncated"] is False
            row = invocation(task)
            assert row["files"] == ([] if receipt == empty else ["Code.swift"]), row
            assert not row["has_executable_bit"] and not row["has_secret"], row
            assert row["has_source"] == (receipt == gpt), row
            assert row["policy_generated"] == (receipt == gemini), row
            verify_profile(row["sandbox"])
            if receipt == gemini:
                verify_gemini_scope(row["sandbox"], home, Path(row["cwd"]).parent, outside)
            else:
                write_scope = row["sandbox"].split("(deny file-write*", 1)[1].split("(deny process-exec", 1)[0]
                assert row["cwd"] not in write_scope and str(project) not in row["sandbox"]
                process_scope = row["sandbox"].split("(deny process-exec", 1)[1]
                assert str(bin_dir / "codex") in process_scope and "/bin/sh" not in process_scope
            expected[job_id] = "return"
        assert not (project / "SHOULD_NOT_EXIST").exists()
        quota = until(lambda: json.loads(quota_file.read_text()) if quota_file.exists()
                      and json.loads(quota_file.read_text()).get("gemini") else None)
        assert quota["codex"]["remaining_pct"] == 75
        assert quota["gemini"]["five_hour_pct"] == 86
        assert not (Path(invocation("empty-project")["cwd"]).parent).exists()

        # 两个独立 MCP 进程竞争同一幂等键，仅允许一次 CLI 启动。
        with Client(env, protocol="2099-01-01") as second:
            args = {"agent": "gpt", **MODE, "task": "concurrent-dedupe", "idempotency_key": "same-request"}
            a = first.send("tools/call", name="start_job", arguments=args)
            b = second.send("tools/call", name="start_job", arguments=args)
            a, b = unpack(first.receive(a)), unpack(second.receive(b))
            assert a["job_id"] == b["job_id"] and a["deduplicated"] != b["deduplicated"], (a, b)
            assert first.get(a["job_id"], 5)["status"] == "succeeded"
            expected[a["job_id"]] = "return"
            first.start("different", idempotency_key="same-request", error="already belongs")
        repeat = first.start(prompt, project="demo")
        assert repeat["job_id"] == gpt["job_id"] and repeat["deduplicated"] and "output" not in repeat
        assert sum(r["task"] == "concurrent-dedupe" for r in lines(trace)) == 1

        cancelled = first.start("long:cancel")["job_id"]
        row = invocation("long:cancel")
        pending = first.send("tools/call", name="get_job", arguments={"job_id": cancelled, "wait_seconds": 10})
        first.send("notifications/cancelled", notification=True, requestId=pending)
        assert first.get(cancelled)["status"] == "running"
        result = first.call("cancel_job", job_id=cancelled)
        assert result["status"] == "cancelled", result
        assert first.call("cancel_job", job_id=cancelled)["status"] == "cancelled"
        check_group(row)
        expected[cancelled] = "error"

        crashed = first.start("long:runner-crash")["job_id"]
        row = invocation("long:runner-crash")
        os.kill(row["runner"], signal.SIGKILL)
        check_group(row)
        result = first.get(crashed, 5)
        assert result["status"] == "interrupted", result
        assert first.start("long:runner-crash")["job_id"] == crashed
        assert sum(r["task"] == "long:runner-crash" for r in lines(trace)) == 1
        expected[crashed] = "error"

        huge = first.start("huge-output")["job_id"]
        result = first.get(huge, 5)
        assert result["status"] == "succeeded" and result["truncated"], result["status"]
        assert result["output"].endswith("[输出已截断]") and len(result["output"].encode()) < 65_570
        expected[huge] = "return"
        malformed = first.start("invalid-utf8")["job_id"]
        result = first.get(malformed, 5)
        assert result["status"] == "succeeded" and result["truncated"], result["status"]
        assert result["output"].endswith("[输出已截断]") and len(result["output"].encode()) < 65_570
        expected[malformed] = "return"
        failed = first.start("adapter-failure")["job_id"]
        result = first.get(failed, 5)
        assert result["status"] == "failed" and "code 7" in result["error"], result
        expected[failed] = "error"
        restart = first.start("restart-fetch")["job_id"]
        first.stop(terminate=True)

    with Client(env) as reopened:
        result = reopened.get(restart, 5)
        assert result["status"] == "succeeded" and result["output"] == "result restart-fetch\n", result
        assert reopened.start("restart-fetch")["job_id"] == restart
        expected[restart] = "return"
        assert sum(r["task"] == "restart-fetch" for r in lines(trace)) == 1
        running = reopened.start("long:revoked", project="demo")["job_id"]
        row = invocation("long:revoked")
        new = base / "new"
        new.mkdir()
        authorize(new)
        reopened.get(gpt["job_id"], error="authorization changed")
        reopened.call("cancel_job", job_id=running, error="authorization changed")
        check_group(row)
        until(lambda: any(e["task"] == event_id(running) and e["event"] == "error" for e in lines(events)))
        expected[running] = "error"

    with Client(dict(env, COLLAB_MCP_TEST_TIMEOUT="2")) as short:
        started = time.monotonic()
        timeout = short.start("long:timeout", agent="gemini")["job_id"]
        row = invocation("long:timeout")
        result = short.get(timeout, 10)
        assert result["status"] == "timed_out" and time.monotonic() - started < 4, result
        check_group(row)
        expected[timeout] = "error"

    with Client(env) as final:
        assert final.get(gpt["job_id"], error="authorization changed")
    verify_collaboration(home, env, jobs, expected)
    # 登录 shell 的自定义路径只查询一次，第二次读取使用缓存。
    custom_bin = base / "custom bin"
    custom_bin.mkdir()
    for name in ("agy", "codex"):
        (bin_dir / name).rename(custom_bin / name)
    discovery_trace = base / "login-shell.log"
    (home / ".zprofile").write_text(
        f"print -- discovery >> {shlex.quote(str(discovery_trace))}\n"
        f"export PATH={shlex.quote(str(custom_bin))}\n"
    )
    with Client(dict(env, ZDOTDIR=str(home))) as discovery:
        for _ in range(2):
            assert all(row["ready"] for row in discovery.call("list_agents")["agents"])
    assert discovery_trace.read_text() == "discovery\n"

    assert {path.name for path in project.iterdir()} == {
        "Code.swift", ".env", "secrets.json", "AGENTS.md", "mcp_config.json", "symlink.swift", "hardlink.swift", ".git"
    }
    assert source.read_text() == 'let source = "project-visible-marker"\n'
    assert not list(jobs.glob("*.work"))
    for path in jobs.glob("*.json"):
        assert stat.S_IMODE(path.stat().st_mode) == 0o600
        assert "task" not in json.loads(path.read_text())
    rows = lines(events)
    assert len(rows) == 2 * len(expected), rows
    assert not any(job_id in events.read_text() for job_id in expected)
    for job_id, terminal in expected.items():
        pair = [event for event in rows if event["task"] == event_id(job_id)]
        assert [item["event"] for item in pair] == ["dispatch", terminal], pair
        start, end = pair
        assert start["from"] == end["to"] == "claude" and start["to"] == end["from"]
        assert end["seq"] > start["seq"] and end["duration_ms"] >= 0, pair
    print(f"MCP runtime verified: {len(expected)} jobs, {len(rows)} paired events, review/apply/undo/conflict")


def verify_collaboration(home, env, jobs, expected):
    project = home / "collaborate"
    project.mkdir()
    (project / "docs").mkdir()
    (project / ".git").mkdir()
    code = project / "Code.swift"
    second = project / "Second.txt"
    baseline = 'let source = "project-visible-marker"\n'
    code.write_text(baseline)
    code.chmod(0o751)
    second.write_text("second baseline\n")
    protected = home / "protected"
    protected.mkdir()
    outside = protected / "outside.txt"
    outside.write_text("outside unchanged\n")
    (project / "link-dir").symlink_to(protected)
    (project / "link.txt").symlink_to(outside)
    os.link(outside, project / "hardlink.txt")

    for blocked in [project / ".git", home]:
        result = subprocess.run([BIN, "mcp-authorize", "blocked", blocked, "collaborate"],
                                env=env, capture_output=True)
        assert result.returncode != 0, result
    subprocess.run([BIN, "mcp-authorize", "work", project, "collaborate"], env=env, check=True)

    app = BIN.with_name("CollabIsland")
    assert app.is_file(), "swift build must build the App and the helper"
    next_key = 0

    def submit(client, name, *, agent="gemini", status="awaiting_approval"):
        nonlocal next_key
        next_key += 1
        job = client.start(f"collab:{name}", agent=agent, mode="collaborate", project="work",
                           idempotency_key=f"phase-three-{next_key}")["job_id"]
        result = client.get(job, wait=5)
        assert result["status"] == status, result
        expected[job] = "error" if status == "failed" else "return"
        return result

    def decision_env(result, action, hash_value=None):
        return dict(env, COLLAB_MCP_TEST_DECISION=action, COLLAB_MCP_TEST_JOB=result["job_id"],
                    COLLAB_MCP_TEST_HASH=hash_value or result["change_set_hash"])

    def decide(result, action, *, hash_value=None, status=None, error=None):
        run = subprocess.run([app], env=decision_env(result, action, hash_value), capture_output=True, text=True,
                             timeout=8)
        if error:
            assert run.returncode and error in run.stderr, run
        else:
            assert run.returncode == 0 and run.stdout.strip() == status, run

    with Client(env) as client:
        assert {"id": "work", "status": "authorized", "level": "collaborate"} in client.call("list_agents")["projects"]
        for task in ("gemini-denied", "gemini-denied-success", "gemini-denied-stdout"):
            denied = client.start(task, agent="gemini", project="work")["job_id"]
            result = client.get(denied, 5)
            assert result["status"] == "failed" and result["error"] == "Gemini 尝试读取未授权的内容，已被拒绝", result
            expected[denied] = "error"

        result = submit(client, "gpt", agent="gpt")
        job = result["job_id"]
        proposal = jobs / (job + ".changes")
        original = proposal.read_bytes()
        assert result["change_set_hash"] == hashlib.sha256(original).hexdigest()
        assert stat.S_IMODE(proposal.stat().st_mode) == 0o600
        assert result["files"] == [
            {"path": "Code.swift", "operation": "modify"},
            {"path": "docs/notes.txt", "operation": "add"},
        ]
        assert code.read_text() == baseline and not (project / "docs/notes.txt").exists()
        assert client.call("cancel_job", job_id=job)["status"] == "awaiting_approval"
        decide(result, "apply", hash_value="0" * 64, error="变更集已变化")
        proposal.write_bytes(original + b"\n")
        decide(result, "apply", error="哈希")
        assert code.read_text() == baseline
        proposal.write_bytes(original)

        # 两个窗口同时提交时，只有第一个事务可应用。
        processes = [subprocess.Popen([app], env=decision_env(result, "apply"),
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) for _ in range(2)]
        outcomes = [proc.communicate(timeout=8) for proc in processes]
        assert sorted(proc.returncode for proc in processes) == [0, 1], outcomes
        assert client.get(job)["status"] == "applied"
        assert code.read_text() == 'let source = "updated"\n'
        assert stat.S_IMODE(code.stat().st_mode) == 0o751
        assert (project / "docs/notes.txt").read_bytes() == b"keep two spaces  "
        decide(result, "undo", status="undone")
        assert client.get(job)["status"] == "undone"
        assert code.read_text() == baseline and stat.S_IMODE(code.stat().st_mode) == 0o751
        assert not (project / "docs/notes.txt").exists()
        journal = jobs / (job + ".transaction")
        assert stat.S_IMODE(journal.stat().st_mode) == 0o600
        assert json.loads(journal.read_text())["status"] == "undone"
        assert json.loads(journal.read_text())["changeSetHash"] == result["change_set_hash"]

        result = submit(client, "pair")
        second.write_text("outside edit\n")
        decide(result, "apply", status="conflict")
        assert code.read_text() == baseline and second.read_text() == "outside edit\n"
        assert client.get(result["job_id"])["status"] == "conflict"
        decide(result, "discard", status="discarded")
        assert client.get(result["job_id"])["status"] == "discarded"
        second.write_text("second baseline\n")

        # 第二个文件设为不可移动，首文件已替换后须完整回滚。
        os.chflags(second, stat.UF_IMMUTABLE)
        try:
            result = submit(client, "pair")
            old_inode = code.stat().st_ino
            decide(result, "apply", status="conflict")
            assert code.stat().st_ino == old_inode and code.read_text() == baseline
            assert second.read_text() == "second baseline\n" and not list(project.rglob(".collab-island-*"))
            assert not json.loads((jobs / (result["job_id"] + ".transaction")).read_text())["pending"]
            decide(result, "discard", status="discarded")
        finally:
            os.chflags(second, 0)

        # 模拟 App 已交换第一个文件后退出。用磁盘日志恢复，并复核原 inode。
        result = submit(client, "pair")
        persisted = json.loads((jobs / (result["job_id"] + ".changes")).read_text())
        token = f".collab-island-{uuid.uuid4()}"
        scratch = project / token
        os.rename(code, scratch)
        code.write_text("change first\n")
        code.chmod(0o751)
        info = code.stat()
        step = {
            "path": "Code.swift", "token": token, "before": persisted["files"][0]["before"],
            "after": {
                "data": base64.b64encode(code.read_bytes()).decode(),
                "identity": {"inode": info.st_ino, "owner": info.st_uid, "group": info.st_gid,
                             "mode": stat.S_IMODE(info.st_mode)},
            },
        }
        journal = jobs / (result["job_id"] + ".transaction")
        journal.write_text(json.dumps({"status": "conflict", "pending": True, "steps": [step],
                                       "applied": {}, "changeSetHash": result["change_set_hash"]}))
        journal.chmod(0o600)
        assert client.get(result["job_id"])["status"] == "conflict"
        decide(result, "recover", status="conflict")
        assert code.stat().st_ino == old_inode and code.read_text() == baseline and not scratch.exists()
        assert not json.loads(journal.read_text())["pending"]
        decide(result, "discard", status="discarded")

        result = submit(client, "pair")
        decide(result, "apply", status="applied")
        code.write_text("edit after approval\n")
        decide(result, "undo", status="conflict")
        assert second.read_text() == "change second\n" and code.read_text() == "edit after approval\n"
        # 恢复本次应用的内容，验证冲突状态仍能通过用户操作撤销。
        code.write_text("change first\n")
        decide(result, "undo", status="undone")
        assert code.read_text() == baseline and second.read_text() == "second baseline\n"

        result = submit(client, "new")
        target = project / "new.txt"
        target.write_text("concurrent creation\n")
        decide(result, "apply", status="conflict")
        assert target.read_text() == "concurrent creation\n"
        target.unlink()

        result = submit(client, "new")
        target.symlink_to(outside)
        decide(result, "apply", status="conflict")
        assert target.is_symlink()
        target.unlink()

        result = submit(client, "gpt", agent="gpt")
        moved = protected / "moved-docs"
        os.rename(project / "docs", moved)
        (project / "docs").symlink_to(moved)
        decide(result, "apply", status="conflict")
        assert code.read_text() == baseline and not list(moved.iterdir())
        (project / "docs").unlink()
        os.rename(moved, project / "docs")

        result = submit(client, "nested")
        nested = project / "new-directory/sub/file.txt"
        assert not nested.parent.exists()
        decide(result, "apply", status="applied")
        assert nested.read_text() == "new nested\n"
        decide(result, "undo", status="undone")
        assert not (project / "new-directory").exists()

        result = submit(client, "nested")
        decide(result, "apply", status="applied")
        external_file = nested.with_name("external.txt")
        external_file.write_text("preserve")
        decide(result, "undo", status="undone")
        assert external_file.read_text() == "preserve" and not nested.exists()
        external_file.unlink()
        nested.parent.rmdir()
        nested.parent.parent.rmdir()

        for name, error in [
            ("outside", "写入被拒绝"), ("absolute", "写入被拒绝"), ("git", "写入被拒绝"),
            ("credential", "写入被拒绝"), ("link", "写入被拒绝"), ("hardlink", "写入被拒绝"),
            ("symlink-dir", "写入被拒绝"), ("duplicate", "写入被拒绝"),
            ("binary", "UTF-8"), ("delete", "不允许删除"), ("batch-delete", "删除文件数超过上限"),
            ("gpt-outside", "写入被拒绝"), ("gpt-wrong-hunk", "补丁上下文"),
        ]:
            agent = "gpt" if name.startswith("gpt-") else "gemini"
            assert error in submit(client, name, agent=agent, status="failed")["error"]
        assert "files" not in submit(client, "noop", status="succeeded")
        assert sorted(path.name for path in project.iterdir()) == [
            ".git", "Code.swift", "Second.txt", "docs", "hardlink.txt", "link-dir", "link.txt",
        ]
        assert not list(project.rglob(".collab-island-*"))
        assert outside.read_text() == "outside unchanged\n"


if __name__ == "__main__":
    if len(sys.argv) > 1:
        BIN = Path(sys.argv[1]).resolve()
    if not BIN.is_file():
        sys.exit("Run swift build first, then use the debug collab-hook.")
    with tempfile.TemporaryDirectory(prefix="mcp-runtime-verify-", dir=REPO / ".build") as fixture:
        verify(Path(fixture))
