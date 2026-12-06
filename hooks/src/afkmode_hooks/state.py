"""Small JSON state files under the afkmode per-user state folder."""
from __future__ import annotations

import hashlib
import json
import os
import random
import time
from pathlib import Path
from typing import Any

from afkmode_core import paths


def digest(text: str) -> str:
    return hashlib.sha256(text.encode("utf-8")).hexdigest().upper()


def folder(*parts: str) -> Path:
    path = paths.state_dir().joinpath("hooks", *parts)
    path.mkdir(parents=True, exist_ok=True)
    return path


def read(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def write(path: Path, data: dict[str, Any]) -> None:
    tmp = path.with_name(f"{path.name}.{os.getpid()}.tmp")
    tmp.write_text(json.dumps(data, separators=(",", ":")), encoding="utf-8")
    os.replace(tmp, path)


def session_path(client: str, session_id: str) -> Path:
    return folder("sessions") / (digest(f"{client}:{session_id}")[:32] + ".json")


def prune(directory: Path, max_age_seconds: int = 14 * 86400) -> None:
    """Best-effort removal of old state files; run opportunistically."""
    if random.randrange(50):
        return
    cutoff = time.time() - max_age_seconds
    for item in directory.glob("*.json"):
        try:
            if item.stat().st_mtime < cutoff:
                item.unlink()
        except OSError:
            pass
