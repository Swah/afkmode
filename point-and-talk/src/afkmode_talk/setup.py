"""`afkmode talk setup`: Start-menu toggle shortcuts and the start-at-sign-in entry for the hotkey listener.

Planning is pure (``plan_shortcuts`` touches no files); ``apply_plan`` writes through the platform backend.
Everything this module creates has a name starting with ``Point and Talk``, and ``--remove`` deletes only files
with that prefix in the two folders it manages. Other shortcuts are never touched. The shortcuts run the installed
entry-point executables (found on PATH, or next to the running interpreter), never a hard-coded path.
"""

from __future__ import annotations

import shutil
import sys
from pathlib import Path

from . import config as cfgmod
from . import platform as plat

PREFIX = "Point and Talk"
GUI_EXE = "afkmode-talk-hotkeys"
LISTENER_NAME = f"{PREFIX} hotkeys.lnk"
DEFAULT_TOGGLE_NAME = f"{PREFIX} - toggle recording.lnk"


def find_executable(name: str) -> str:
    """Path of an installed entry point: PATH first, then the folder of the running interpreter."""
    found = shutil.which(name)
    if found:
        return found
    here = Path(sys.executable).parent
    for folder in (here, here / "Scripts", here / "bin"):
        for candidate in (folder / f"{name}.exe", folder / name):
            if candidate.is_file():
                return str(candidate)
    raise FileNotFoundError(f"{name} was not found on PATH or next to {sys.executable}. "
                            "Install the tool with `afkmode install talk`.")


def _safe(name: str) -> str:
    return "".join("-" if ch in r'<>:"/\|?*' else ch for ch in name).strip()


def desired_entries(cfg: dict) -> list[dict]:
    """The shortcuts the configuration asks for: the default toggle, one per project with a hotkey, general, listener."""
    entries = [{"folder": "programs", "name": DEFAULT_TOGGLE_NAME, "arguments": "toggle",
                "description": "Start or stop a Point and Talk recording (default project)"}]
    projects = [str(p) for p in (cfg.get("hotkeys") or {})]
    if cfg.get("general_hotkey"):
        projects.append(cfgmod.GENERAL)
    for project in dict.fromkeys(projects):
        entries.append({"folder": "programs", "name": f"{PREFIX} - {_safe(project)}.lnk",
                        "arguments": f'toggle --project "{project}"',
                        "description": f"Start or stop a Point and Talk recording for {project}"})
    entries.append({"folder": "startup", "name": LISTENER_NAME, "arguments": "hotkeys",
                    "description": "Point and Talk hotkey listener"})
    return entries


def ours(folder: Path) -> list[Path]:
    """Shortcuts in ``folder`` that this tool owns (name prefix), read-only."""
    if not folder.is_dir():
        return []
    return sorted(p for p in folder.iterdir() if p.is_file() and p.suffix.lower() == ".lnk" and p.name.startswith(PREFIX))


def plan_shortcuts(cfg: dict, folders: dict[str, Path], executable: str, remove: bool = False) -> list[dict]:
    """Actions, each ``{"op": "create"|"remove", "path", "target", "arguments", "description"}``.

    Creating also removes shortcuts with our prefix that the configuration no longer asks for. Removing deletes
    every shortcut with our prefix. Nothing is written here."""
    entries = desired_entries(cfg)
    wanted = {(e["folder"], e["name"].lower()) for e in entries}
    actions: list[dict] = []
    if not remove:
        for e in entries:
            actions.append({"op": "create", "path": str(Path(folders[e["folder"]]) / e["name"]), "target": executable,
                            "arguments": e["arguments"], "description": e["description"]})
    for folder_key in ("programs", "startup"):
        for existing in ours(Path(folders[folder_key])):
            if remove or (folder_key, existing.name.lower()) not in wanted:
                actions.append({"op": "remove", "path": str(existing), "target": "", "arguments": "", "description": ""})
    return actions


def apply_plan(actions: list[dict], backend=None) -> list[str]:
    backend = backend or plat.require_supported("Shortcut setup")
    done = []
    for a in actions:
        path = Path(a["path"])
        if a["op"] == "remove":
            if path.name.startswith(PREFIX):         # last line of defence: never remove what we did not name
                backend.shortcuts.remove(path)
                done.append(f"removed {path}")
        else:
            backend.shortcuts.create(path, a["target"], a["arguments"], a["description"])
            done.append(f"created {path}")
    return done


def describe(actions: list[dict]) -> list[str]:
    lines = []
    for a in actions:
        if a["op"] == "remove":
            lines.append(f"remove  {a['path']}")
        else:
            lines.append(f"create  {a['path']}\n        -> {a['target']} {a['arguments']}")
    return lines
