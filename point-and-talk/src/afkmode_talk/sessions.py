"""Session folders, their status files and lookup ("latest", an id, or a path)."""

from __future__ import annotations

import json
import os
import re
from datetime import datetime, timezone
from pathlib import Path

RECORDING_NAMES = ("recording.mkv", "recording.mp4", "recording.mov", "recording.webm", "recording.avi")
ACTIVE_FILE = ".active-recording.json"
SESSION_ID_RE = re.compile(r"^\d{4}-\d{2}-\d{2}_\d{6}(_[A-Za-z0-9._-]+)?$")


def now_iso() -> str:
    return datetime.now(timezone.utc).astimezone().isoformat(timespec="milliseconds")


def _jsonable(value):
    """NumPy scalars (numpy.bool, numpy.float32...) leak out of faster-whisper and numpy maths; store them as
    plain Python values instead of failing after a long transcription."""
    if hasattr(value, "item"):
        return value.item()
    if isinstance(value, Path):
        return str(value)
    raise TypeError(f"Object of type {type(value).__name__} is not JSON serializable")


def write_json(path: Path, data: dict) -> None:
    """Atomic write so a crash never leaves half a JSON file behind."""
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2, ensure_ascii=False, default=_jsonable) + "\n", encoding="utf-8")
    os.replace(tmp, path)


def read_json(path: Path, default=None):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (FileNotFoundError, json.JSONDecodeError):
        return default


def slug(text: str | None) -> str:
    return re.sub(r"[^A-Za-z0-9._-]+", "-", text or "").strip("-")[:40]


def new_session_dir(root: Path, project: str | None, when: datetime | None = None) -> Path:
    when = when or datetime.now()
    base = when.strftime("%Y-%m-%d_%H%M%S") + (f"_{slug(project)}" if project else "")
    root.mkdir(parents=True, exist_ok=True)
    path, n = root / base, 2
    while path.exists():
        path, n = root / f"{base}-{n}", n + 1
    path.mkdir()
    return path


def recording_file(session: Path) -> Path | None:
    for name in RECORDING_NAMES:
        if (session / name).exists():
            return session / name
    return None


def status(session: Path) -> dict:
    return read_json(session / "status.json", {}) or {}


def set_status(session: Path, state: str, **extra) -> dict:
    data = status(session)
    data.update(extra)
    data["state"] = state
    data["updated_at"] = now_iso()
    data.setdefault("history", []).append({"state": state, "at": data["updated_at"]})
    write_json(session / "status.json", data)
    return data


def all_sessions(root: Path) -> list[Path]:
    if not root.exists():
        return []
    found = [p for p in root.iterdir() if p.is_dir() and (p / "session.json").exists()]
    return sorted(found, key=lambda p: p.name)


def resolve(root: Path, ref: str | None, project: str | None = None) -> Path:
    """`latest` (default), a session id, or a folder / recording path."""
    if ref and ref != "latest":
        p = Path(ref)
        if p.is_file():
            p = p.parent
        if p.is_dir() and (p / "session.json").exists():
            return p.resolve()
        if (root / ref).is_dir():
            return (root / ref).resolve()
        matches = [s for s in all_sessions(root) if s.name.startswith(ref)]
        if len(matches) == 1:
            return matches[0]
        raise FileNotFoundError(f"No unique session matches {ref!r} in {root}")
    candidates = all_sessions(root)
    if project:
        candidates = [s for s in candidates
                      if ((read_json(s / "session.json", {}) or {}).get("project") or {}).get("name", "").lower()
                      == project.lower()]
    if not candidates:
        raise FileNotFoundError(f"No sessions in {root}" + (f" for project {project}" if project else ""))
    return candidates[-1]


def pid_alive(pid: int | None) -> bool:
    if not pid:
        return False
    if os.name == "nt":
        import ctypes
        handle = ctypes.windll.kernel32.OpenProcess(0x1000, False, int(pid))  # PROCESS_QUERY_LIMITED_INFORMATION
        if not handle:
            return False
        code = ctypes.c_ulong()
        ctypes.windll.kernel32.GetExitCodeProcess(handle, ctypes.byref(code))
        ctypes.windll.kernel32.CloseHandle(handle)
        return code.value == 259  # STILL_ACTIVE
    try:
        os.kill(int(pid), 0)
        return True
    except OSError:
        return False


class SessionBusy(RuntimeError):
    """Another process is already working on this session."""


class Lock:
    """A simple per-session lock file, so the same session is never processed twice at once."""

    def __init__(self, path: Path):
        self.path = path
        self.held = False

    def __enter__(self):
        while True:
            try:
                fd = os.open(self.path, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
                os.write(fd, str(os.getpid()).encode())
                os.close(fd)
                self.held = True
                return self
            except FileExistsError:
                try:
                    owner = int(self.path.read_text().strip() or 0)
                except (ValueError, FileNotFoundError):
                    owner = 0
                if pid_alive(owner) and owner != os.getpid():
                    raise SessionBusy(f"{self.path.parent.name} is already being processed (pid {owner}).")
                self.path.unlink(missing_ok=True)  # stale lock from a crashed process

    def __exit__(self, *exc):
        if self.held:
            self.path.unlink(missing_ok=True)
