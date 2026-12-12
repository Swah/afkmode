"""Project registry: ``projects:`` maps names to checkout paths.

Read from the user profile, then the per-user ``machine.yml`` (checkout paths are usually
machine-specific, so they belong there); machine entries win.
"""
from __future__ import annotations

import os
import subprocess
from dataclasses import dataclass
from pathlib import Path

from . import config
from .platform import hidden_subprocess_kwargs


@dataclass(frozen=True)
class Project:
    name: str
    root: Path
    registered: bool


def normalize(path: str | os.PathLike) -> str:
    return os.path.normcase(os.path.realpath(os.path.expanduser(str(path))))


def registry(profile: str | os.PathLike | None = None) -> dict[str, Path]:
    merged: dict[str, Path] = {}
    for layer, data in (("profile", config.load_profile(profile)), ("machine", config.load_machine())):
        projects = data.get("projects") or {}
        if not isinstance(projects, dict):
            raise config.ConfigError(f"{layer} 'projects' must map names to paths")
        merged.update({str(name): Path(str(path)) for name, path in projects.items()})
    return merged


def git_toplevel(cwd: str | os.PathLike) -> Path | None:
    try:
        result = subprocess.run(
            ["git", "rev-parse", "--show-toplevel"],
            cwd=str(cwd), capture_output=True, text=True, check=False,
            **hidden_subprocess_kwargs(),
        )
    except OSError:
        return None
    out = result.stdout.strip()
    if result.returncode != 0 or not out:
        return None
    return Path(out)


def _match_registered(root: str | os.PathLike, reg: dict[str, Path]) -> Project | None:
    target = normalize(root)
    for name, path in reg.items():
        if normalize(path) == target:
            return Project(name, Path(path), True)
    return None


def find_project(name_or_path: str | None = None, cwd: str | os.PathLike | None = None,
                 profile: str | os.PathLike | None = None) -> Project | None:
    """Resolve a project: explicit argument, AFKMODE_PROJECT, then the git work tree of cwd.

    An explicit argument (or env value) that cannot be resolved raises ConfigError.
    Returns None when nothing applies.
    """
    reg = registry(profile)
    explicit = name_or_path or os.environ.get("AFKMODE_PROJECT")
    if explicit:
        if explicit in reg:
            return Project(explicit, reg[explicit], True)
        if os.path.isdir(os.path.expanduser(explicit)):
            root = Path(os.path.expanduser(explicit)).resolve()
            return _match_registered(root, reg) or Project(root.name, root, False)
        raise config.ConfigError(f"unknown project '{explicit}' (not a registered name or an existing folder)")
    top = git_toplevel(cwd or os.getcwd())
    if top is None:
        return None
    registered = _match_registered(top, reg)
    if registered:
        return registered
    if (top / ".afkmode" / "config.yml").is_file():
        return Project(top.name, top, False)
    return None
