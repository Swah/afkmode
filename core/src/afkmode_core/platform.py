"""Small platform interface. No platform-specific imports at module import time."""
from __future__ import annotations

import os
import signal
import subprocess
import sys
from typing import Any


def is_windows() -> bool:
    return sys.platform == "win32"


def hidden_subprocess_kwargs() -> dict[str, Any]:
    """Keyword arguments for subprocess calls that must not flash a console window."""
    if is_windows():
        return {"creationflags": getattr(subprocess, "CREATE_NO_WINDOW", 0x08000000)}
    return {}


def kill_process_tree(pid: int) -> bool:
    """Best-effort termination of a process and its children. Returns True if a kill was issued."""
    if is_windows():
        try:
            result = subprocess.run(
                ["taskkill", "/T", "/F", "/PID", str(pid)],
                capture_output=True,
                check=False,
                **hidden_subprocess_kwargs(),
            )
        except OSError:
            return False
        return result.returncode == 0
    try:
        os.killpg(os.getpgid(pid), signal.SIGTERM)
        return True
    except (ProcessLookupError, PermissionError, OSError):
        pass
    try:
        os.kill(pid, signal.SIGTERM)
        return True
    except OSError:
        return False
