"""Backup manager for the dashboard.

The real work is done by /usr/local/sbin/server-backup (deploy/server-backup.sh),
which runs as root through one sudoers rule that allows only
`server-backup --type manual`. This module starts it, follows its progress,
lists finished archives and hands out downloads.

Progress lines the script prints:
    STEP <n>/<total> <label>
    ESTIMATE <bytes>
    PROGRESS <bytes>
    RESULT <name> <size> <sha256>
    WARN <text>
    ERROR <text>
Everything else is kept as plain log text.
"""
from __future__ import annotations

import asyncio
import json
import os
import re
import time
from collections import deque
from pathlib import Path
from typing import Awaitable, Callable

NAME_RE = re.compile(r"^backup-[A-Za-z0-9._-]+\.tar\.gz$")
TYPE_RE = re.compile(r"-(manual|daily|weekly)\.tar\.gz$")


BACKUP_CONF = Path("/etc/server-monitor/backup.conf")


def _conf_value(key: str) -> str:
    """A value from backup.conf (KEY=value, maybe quoted). "" when not set."""
    try:
        lines = BACKUP_CONF.read_text().splitlines()
    except OSError:
        return ""
    value = ""
    for line in lines:
        k, sep, v = line.strip().partition("=")
        if sep and k == key:
            value = v.strip()  # the last one wins, as when bash sources the file
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        value = value[1:-1]
    return value


def backup_dir() -> Path:
    # backup.conf is what the root backup script uses, so it wins: the dashboard
    # then always looks where the backups really are. .env is only a fallback.
    return Path(
        _conf_value("BACKUP_DIR") or os.getenv("BACKUP_DIR") or "/var/backups/server-monitor"
    )


def script_path() -> str:
    return os.getenv("BACKUP_SCRIPT", "/usr/local/sbin/server-backup")


def configured() -> bool:
    return Path(script_path()).is_file() and backup_dir().is_dir()


class Job:
    """State of the backup that is running now, or of the last one."""

    def __init__(self) -> None:
        self.reset()

    def reset(self, source: str = "dashboard", email: str | None = None) -> None:
        self.running = False
        self.source = source
        self.email = email
        self.started: float | None = None
        self.finished: float | None = None
        self.ok: bool | None = None
        self.error: str | None = None
        self.step = 0
        self.total = 0
        self.label = ""
        self.estimate = 0
        self.progress = 0
        self.result: dict | None = None
        self.warnings: list[str] = []
        self.log: deque[str] = deque(maxlen=200)

    def feed(self, line: str) -> None:
        line = line.rstrip()
        if not line:
            return
        if line.startswith("tar: PROGRESS "):
            line = line[5:]  # tar prefixes its checkpoint lines with "tar: "
        head, _, rest = line.partition(" ")
        if head == "STEP":
            m = re.match(r"(\d+)/(\d+)\s*(.*)", rest)
            if m:
                self.step, self.total, self.label = int(m[1]), int(m[2]), m[3]
                self.progress = 0
        elif head == "ESTIMATE" and rest.isdigit():
            self.estimate = int(rest)
        elif head == "PROGRESS":
            first = rest.split(" ", 1)[0]
            if first.isdigit():
                self.progress = int(first)
            return  # too chatty for the log
        elif head == "RESULT":
            parts = rest.split()
            if len(parts) >= 3:
                self.result = {"name": parts[0], "size": int(parts[1]), "sha256": parts[2]}
        elif head == "WARN":
            self.warnings.append(rest)
        elif head == "ERROR":
            self.error = rest
        self.log.append(line)

    def percent(self) -> float | None:
        if not self.total:
            return None
        done = (self.step - 1) / self.total
        if self.estimate and self.progress:
            done += min(self.progress / self.estimate, 1) / self.total
        return round(min(done, 1) * 100, 1)

    def to_dict(self) -> dict:
        return {
            "running": self.running,
            "source": self.source,
            "email": self.email,
            "started": self.started,
            "finished": self.finished,
            "ok": self.ok,
            "error": self.error,
            "step": self.step,
            "total": self.total,
            "label": self.label,
            "percent": self.percent(),
            "result": self.result,
            "warnings": self.warnings[-20:],
            "log": list(self.log)[-50:],
        }


job = Job()


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True  # the process exists but belongs to root
    return True


def scheduled_job() -> dict | None:
    """Status of a backup started by the daily timer (not by this process)."""
    marker = backup_dir() / ".running"
    try:
        info = json.loads(marker.read_text())
    except (OSError, ValueError):
        return None
    if not _pid_alive(int(info.get("pid", 0))):
        return None
    other = Job()
    other.running = True
    other.source = info.get("type", "scheduled")
    other.started = info.get("started")
    try:
        lines = (backup_dir() / ".last.log").read_text(errors="replace").splitlines()
    except OSError:
        lines = []
    for line in lines:
        other.feed(line)
    return other.to_dict()


def status() -> dict:
    if job.running:
        return job.to_dict()
    return scheduled_job() or job.to_dict()


def list_archives() -> list[dict]:
    out = []
    try:
        entries = list(backup_dir().iterdir())
    except OSError:
        return out
    for p in entries:
        if not NAME_RE.match(p.name):
            continue
        try:
            st = p.stat()
        except OSError:
            continue
        sha = None
        try:
            sha = p.with_name(p.name + ".sha256").read_text().split()[0]
        except (OSError, IndexError):
            pass
        m = TYPE_RE.search(p.name)
        out.append(
            {
                "name": p.name,
                "size": st.st_size,
                "created": int(st.st_mtime),
                "type": m[1] if m else "manual",
                "sha256": sha,
            }
        )
    return sorted(out, key=lambda a: a["created"], reverse=True)


def resolve(name: str) -> Path | None:
    """Path of a finished archive, or None. Blocks any path tricks."""
    if not NAME_RE.match(name):
        return None
    base = backup_dir().resolve()
    path = (base / name).resolve()
    if path.parent != base or not path.is_file():
        return None
    return path


async def start(email: str | None, on_done: Callable[[Job], Awaitable[None]]) -> None:
    """Start a manual backup in the background. Raises RuntimeError if busy."""
    if job.running or scheduled_job():
        raise RuntimeError("A backup is already running")
    if not configured():
        raise RuntimeError("Backup is not set up yet: see README, Step 8 (Backups)")

    job.reset("dashboard", email)
    job.running = True
    job.started = time.time()
    proc = await asyncio.create_subprocess_exec(
        "sudo", "-n", script_path(), "--type", "manual",
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.STDOUT,
    )

    async def follow() -> None:
        try:
            assert proc.stdout
            async for raw in proc.stdout:
                job.feed(raw.decode(errors="replace"))
            code = await proc.wait()
            job.ok = code == 0
            if not job.ok and not job.error:
                job.error = f"Backup script exited with code {code}"
        except Exception as exc:  # noqa: BLE001 (report, never crash the server)
            job.ok = False
            job.error = repr(exc)
        finally:
            job.running = False
            job.finished = time.time()
            try:
                await on_done(job)
            except Exception as exc:  # noqa: BLE001
                print(f"[backup] notify failed: {exc!r}")

    # Keep a reference, or the event loop may drop the task half way.
    global _follow_task
    _follow_task = asyncio.create_task(follow())


_follow_task: asyncio.Task | None = None
