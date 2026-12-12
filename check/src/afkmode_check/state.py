"""Per-project state in the afkmode state folder: session snapshots, result cache, latest reports."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path

from afkmode_core import paths


def project_id(root: Path) -> str:
    normal = os.path.normcase(os.path.realpath(str(root)))
    return hashlib.sha256(normal.encode()).hexdigest()[:16]


def project_state(root: Path) -> Path:
    return paths.state_dir() / "check" / project_id(root)


def session_dir(root: Path, session: str) -> Path:
    return project_state(root) / "sessions" / hashlib.sha256(session.encode()).hexdigest()[:32]


def session_snapshot_path(root: Path, session: str) -> Path:
    return session_dir(root, session) / "baseline.json"


def cache_dir(root: Path) -> Path:
    return project_state(root) / "cache"


def scratch_dir(root: Path) -> Path:
    return project_state(root) / "run"
