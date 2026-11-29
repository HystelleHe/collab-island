"""为录屏发布和清理单条 README 审批记录。格式与 CollabMCP 一致。"""

import base64
from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import time
import uuid


@contextmanager
def locked(path):
    # 与 App 共用锁。清理同时取任务锁和授权锁，顺序与 apply/undo 一致。
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        deadline = time.monotonic() + 3
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.01)
        yield
    finally:
        os.close(fd)


def check_directory(path, private=False):
    info = path.lstat()
    if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid()
            or (private and stat.S_IMODE(info.st_mode) != 0o700)):
        raise ValueError(f"目录类型、归属或权限不符合审批存储要求：{path}")
    return info


def write_json(path, value):
    content = json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".showcase-")
    try:
        with os.fdopen(fd, "wb") as output:
            output.write(content)
        os.replace(tmp, path)
    finally:
        Path(tmp).unlink(missing_ok=True)
    return hashlib.sha256(content).hexdigest()


def load_grants(path):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    except FileNotFoundError:
        return []
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(source.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1:
            raise ValueError("现有授权记录的类型或归属不符合要求。")
        grants = json.load(source)
    if not isinstance(grants, list) or not all(
        isinstance(grant, dict) and isinstance(grant.get("id"), str) for grant in grants
    ):
        raise ValueError("现有授权记录格式无效。")
    return grants


def publish(project, job, grant_id, support, jobs):
    project_info = check_directory(project, private=True)
    readme = project / "README.md"
    before = b"# Collab Island Showcase\n\nStatus: Draft\n"
    after = b"# Collab Island Showcase\n\nStatus: Ready to share\n"
    with readme.open("xb") as target:
        target.write(before)
        info = os.fstat(target.fileno())
    grant = dict(id=grant_id, directory=str(project), device=project_info.st_dev,
                 inode=project_info.st_ino, generation=str(uuid.uuid4()), level="collaborate")
    identity = dict(inode=info.st_ino, mode=stat.S_IMODE(info.st_mode), owner=info.st_uid, group=info.st_gid)
    change = dict(path=readme.name, before=dict(data=base64.b64encode(before).decode(), identity=identity),
                  after=base64.b64encode(after).decode())
    task = "更新演示 README 的发布状态"
    change_set = dict(jobID=job, project=grant, agent="gpt", taskSummary=task, files=[change], directories={})
    grants_path = support / "project-grants.json"
    with locked(support / ".project-grants.lock"):
        grants = load_grants(grants_path)
        if any(item["id"] == grant_id for item in grants):
            raise ValueError("演示项目 ID 已存在。")
        write_json(grants_path, [*grants, grant])
    # 先写变更集，最后发布带哈希的待审回执。两个文件由 App 正常解码和校验。
    change_hash = write_json(jobs / f"{job}.changes", change_set)
    now = time.time() - 978307200  # Swift JSONEncoder 的 Date 默认以 2001-01-01 为基准。
    receipt = dict(id=job, agent="gpt", mode="collaborate", project=grant, fingerprint=job,
                   createdAt=now, deadline=0, startedAt=now, finishedAt=now,
                   status="awaiting_approval", cancelRequested=False, truncated=False,
                   changeSetHash=change_hash, dispatched=True, eventComplete=True)
    write_json(jobs / f"{job}.json", receipt)


def cleanup(project, job, grant_id, support, jobs):
    if jobs.exists():
        check_directory(jobs, private=True)
        job_lock = jobs / f"{job}.lock"
        with locked(job_lock):
            grants_path = support / "project-grants.json"
            with locked(support / ".project-grants.lock"):
                grants = load_grants(grants_path)
                kept = [item for item in grants
                        if (item["id"], item.get("directory")) != (grant_id, str(project))]
                if kept != grants:
                    write_json(grants_path, kept)
                for suffix in ("json", "changes", "transaction"):
                    (jobs / f"{job}.{suffix}").unlink(missing_ok=True)
            job_lock.unlink()
    check_directory(project, private=True)
    # 项目由本次脚本独占创建。只删除已知文件，目录出现其他文件时报告并保留。
    (project / "README.md").unlink(missing_ok=True)
    project.rmdir()


def main():
    action, directory, job = sys.argv[1:]
    parent = (Path.home() / "Library/Application Support").resolve()
    # 项目必须是运行数据目录的同级目录，CollabMCP 禁止授权运行数据目录及其子目录。
    project = parent / Path(directory).name
    if (Path(directory).parent.resolve() != parent
            or not re.fullmatch(r"CollabIsland-showcase\.[a-zA-Z0-9]{8}", project.name)
            or not re.fullmatch(r"[a-f0-9]{64}", job)):
        raise ValueError("无效的录屏项目路径或任务 ID。")
    support = parent / "CollabIsland"
    jobs = support / "jobs"
    grant_id = "showcase-" + job[:12]
    if action == "publish":
        support.mkdir(mode=0o700, exist_ok=True)
        check_directory(support)
        jobs.mkdir(mode=0o700, exist_ok=True)
        check_directory(jobs, private=True)
        publish(project, job, grant_id, support, jobs)
    elif action == "cleanup":
        if support.exists():
            check_directory(support)
        cleanup(project, job, grant_id, support, jobs)
    else:
        raise ValueError("未知的录屏审批操作。")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(f"演示审批操作失败：{error}")
