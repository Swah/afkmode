"""Project and build identity, captured when a recording starts. Unknown values are recorded as null with a
reason, never guessed."""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

from . import config as cfgmod
from .media import CREATE_NO_WINDOW


def _git(repo: Path, *args: str) -> str | None:
    try:
        proc = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, encoding="utf-8",
                              errors="replace", timeout=15, creationflags=CREATE_NO_WINDOW)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return proc.stdout.strip() if proc.returncode == 0 else None


def project_identity(name: str | None, path: Path | None) -> dict:
    info: dict = {"name": name, "path": str(path) if path else None}
    if cfgmod.is_general(name) and not path:
        info["unknown_reason"] = "general recording, not tied to a project"
        return info
    if not path:
        info["unknown_reason"] = "no project given and no talk.default_project configured" if not name else \
            f"{name} is not in the afkmode project registry"
        return info
    if not path.exists():
        info["unknown_reason"] = f"checkout not found: {path}"
        return info
    top = _git(path, "rev-parse", "--show-toplevel")
    if top is None:
        info["unknown_reason"] = "not a git checkout"
    else:
        porcelain = _git(path, "status", "--porcelain=v1", "--untracked-files=normal") or ""
        changed = [line for line in porcelain.splitlines() if line.strip()]
        info.update(
            branch=_git(path, "rev-parse", "--abbrev-ref", "HEAD"),
            commit=_git(path, "rev-parse", "HEAD"),
            commit_subject=_git(path, "log", "-1", "--format=%s"),
            dirty=bool(changed),
            changed_files=len(changed),
            changed_sample=changed[:20],
            remote=_git(path, "remote", "get-url", "origin"),
        )
    info["engine"], info["build"] = _engine_and_build(path)
    return info


def _engine_and_build(path: Path) -> tuple[str | None, dict]:
    godot = path / "project.godot"
    if godot.exists():
        text = godot.read_text(encoding="utf-8", errors="replace")
        m = re.search(r'^config/version\s*=\s*"([^"]*)"', text, re.M)
        return "godot", {"version": m.group(1) if m else None,
                         "source": "project.godot config/version" if m else "not set in project.godot"}
    unity = path / "ProjectSettings" / "ProjectSettings.asset"
    if unity.exists():
        text = unity.read_text(encoding="utf-8", errors="replace")
        m = re.search(r"^\s*bundleVersion:\s*(.+)$", text, re.M)
        return "unity", {"version": m.group(1).strip() if m else None,
                         "source": "ProjectSettings bundleVersion" if m else "bundleVersion not found"}
    return None, {"version": None, "source": "no Godot or Unity project file at the checkout root"}
