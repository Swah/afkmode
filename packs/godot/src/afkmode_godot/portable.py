"""A self-contained copy of the code map, for an agent whose sandbox cannot read this installation."""
from __future__ import annotations

import os
import shutil
import sys
from pathlib import Path

import afkmode_core
import yaml
from afkmode_core.config import ConfigError

LAUNCHER = "afkmode.cmd" if os.name == "nt" else "afkmode"

SCRIPT = '''"""Runs the code map from the copies beside this file (written by `afkmode godot portable`)."""
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from afkmode_godot.cli import main

arguments = sys.argv[1:]
if arguments[:1] != ["godot"]:
    sys.exit("This copy only has the code map: afkmode godot map|symbol|callers|signals|deps|index")
sys.exit(main(arguments[1:]))
'''


def _files() -> dict[str, bytes]:
    files = {}
    for package in (Path(afkmode_core.__file__).parent, Path(__file__).parent, Path(yaml.__file__).parent):
        for source in package.iterdir():
            if source.suffix in (".py", ".yml"):
                files[f"{package.name}/{source.name}"] = source.read_bytes()
    files["run.py"] = SCRIPT.encode()
    files[".gitignore"] = b"*\n"  # never in git, and never in the way of `git worktree remove`
    python = getattr(sys, "_base_executable", None) or sys.executable
    if os.name == "nt":
        files[LAUNCHER] = f'@"{python}" -I -S -B "%~dp0run.py" %*\r\n'.encode("oem")
    else:
        files[LAUNCHER] = f'#!/bin/sh\nexec "{python}" -I -S -B "$(dirname "$0")/run.py" "$@"\n'.encode()
    return files


def write(folder: Path) -> Path:
    """Create the copy in ``folder``, or replace what differs from this installation; returns the launcher.

    It runs on the base interpreter without site-packages (-I -S), so other installed afkmode tools, which the
    sandbox may not be able to read either, are never looked up.
    """
    folder = Path(os.path.abspath(folder))
    if folder.is_dir() and any(folder.iterdir()) and not (folder / "run.py").is_file():
        raise OSError(f"{folder} holds something else")
    real = folder.resolve()
    for name, content in _files().items():
        target = folder / name
        target.parent.mkdir(parents=True, exist_ok=True)
        # A sandboxed agent can write here: never follow a link it left out of the folder.
        if target.parent.resolve() != (real / name).parent:
            raise OSError(f"{target.parent} is a link")
        if not target.is_symlink() and target.is_file() and target.read_bytes() == content:
            continue
        fresh = target.with_name(f"{target.name}.{os.getpid()}.tmp")
        with open(fresh, "xb") as stream:
            stream.write(content)
        os.replace(fresh, target)
    launcher = folder / LAUNCHER
    if os.name != "nt":
        launcher.chmod(0o755)
    return launcher


def refresh(settings) -> None:
    """Keep the project's copy (``godot.portable_path``) equal to this installation."""
    if not settings.portable_path or (Path(__file__).parents[1] / "run.py").is_file():  # off, or this is a copy
        return
    root = settings.root.resolve()
    folder = root / settings.portable_path
    if root not in folder.resolve().parents:
        raise ConfigError(f"godot.portable_path must stay inside the project root: {settings.portable_path}")
    write(folder)
