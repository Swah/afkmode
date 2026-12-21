"""A self-contained copy of the code map, for an agent whose sandbox cannot read this installation."""
from __future__ import annotations

import os
import shutil
import sys
from pathlib import Path

import afkmode_core
import yaml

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


def write(folder: Path) -> Path:
    """Write the copy into ``folder``, which must not exist yet; returns the launcher.

    It runs on the base interpreter without site-packages (-I -S), so other installed afkmode tools, which the
    sandbox may not be able to read either, are never looked up.
    """
    folder.mkdir(parents=True)
    for package in (Path(afkmode_core.__file__).parent, Path(__file__).parent, Path(yaml.__file__).parent):
        target = folder / package.name
        target.mkdir()
        for source in package.iterdir():
            if source.suffix in (".py", ".yml"):
                shutil.copyfile(source, target / source.name)
    (folder / "run.py").write_text(SCRIPT, encoding="utf-8")
    python = getattr(sys, "_base_executable", None) or sys.executable
    launcher = folder / LAUNCHER
    if os.name == "nt":
        launcher.write_text(f'@"{python}" -I -S -B "%~dp0run.py" %*\n', encoding="oem")
    else:
        launcher.write_text(f'#!/bin/sh\nexec "{python}" -I -S -B "$(dirname "$0")/run.py" "$@"\n', encoding="utf-8")
        launcher.chmod(0o755)
    return launcher
