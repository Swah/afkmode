"""Point and Talk configuration: the ``talk`` section of the afkmode configuration, plus environment overrides.

Layers and the project registry come from ``afkmode_core`` (tool defaults, user profile, project config, machine
overrides). ``load()`` returns a plain dict of the talk section with a few private keys:

- ``_resolved``: the ``afkmode_core.config.ResolvedConfig`` (used for plugins),
- ``_projects``: the registry, name to checkout path.

Environment overrides: ``AFKMODE_TALK_SESSIONS_DIR``, ``AFKMODE_TALK_MODEL``, ``AFKMODE_TALK_DEVICE``,
``AFKMODE_TALK_STATE_FILE``.
"""

from __future__ import annotations

import os
from pathlib import Path
from typing import Any

from afkmode_core import config as core_config
from afkmode_core import registry as core_registry
from afkmode_core.config import ConfigError

from . import livestate

# Reserved project name: a recording tied to no project. It is transcribed like any other, but no review opens.
GENERAL = "General"


def default_sessions_dir() -> Path:
    """The per-user videos folder plus ``afkmode``; computed, never a literal path."""
    return Path(os.path.expanduser("~")) / "Videos" / "afkmode"


def is_general(name: str | None) -> bool:
    return (name or "").strip().lower() == GENERAL.lower()


def load(project: str | os.PathLike | None = None, profile: str | os.PathLike | None = None) -> dict[str, Any]:
    """The talk settings. With ``project`` (a registry name or a path) the project's own config layers apply too."""
    registry = core_registry.registry(profile)
    root = None
    if project and not is_general(str(project)):
        found = _find(registry, str(project))
        root = found[1] if found else None
    resolved = core_config.load(root, profile=profile)
    cfg = resolved.section("talk")
    for key, default in (("capture", {}), ("audio", {}), ("transcription", {}), ("review", {}), ("events", {}),
                         ("hotkeys", {})):
        if not isinstance(cfg.get(key), dict):
            cfg[key] = default
    cfg["review"].setdefault("accounts", [])
    if cfg["review"].get("accounts") is None:
        cfg["review"]["accounts"] = []
    env = os.environ
    if env.get("AFKMODE_TALK_SESSIONS_DIR"):
        cfg["sessions_dir"] = env["AFKMODE_TALK_SESSIONS_DIR"]
    cfg["sessions_dir"] = str(Path(os.path.expandvars(str(cfg.get("sessions_dir") or default_sessions_dir())))
                              .expanduser().resolve())
    if env.get("AFKMODE_TALK_MODEL"):
        cfg["transcription"]["model"] = env["AFKMODE_TALK_MODEL"]
    if env.get("AFKMODE_TALK_DEVICE"):
        cfg["transcription"]["device"] = env["AFKMODE_TALK_DEVICE"]
    state_file = env.get("AFKMODE_TALK_STATE_FILE") or cfg.get("live_state_file") or livestate.default_path()
    cfg["live_state_file"] = str(Path(os.path.expandvars(str(state_file))).expanduser().resolve())
    cfg["_resolved"] = resolved
    cfg["_projects"] = registry
    return cfg


def _find(registry: dict[str, Path], name_or_path: str) -> tuple[str, Path] | None:
    if name_or_path in registry:
        return name_or_path, Path(registry[name_or_path])
    lowered = {k.lower(): k for k in registry}
    if name_or_path.lower() in lowered:
        key = lowered[name_or_path.lower()]
        return key, Path(registry[key])
    candidate = Path(os.path.expanduser(name_or_path))
    if candidate.is_absolute() or candidate.exists():
        path = candidate.resolve()
        norm = core_registry.normalize(path)
        for name, reg_path in registry.items():
            if core_registry.normalize(reg_path) == norm:
                return name, Path(reg_path)
        return path.name, path
    return None


def resolve_project(cfg: dict, name_or_path: str | None) -> tuple[str | None, Path | None]:
    """(project name, checkout path) for a registry name or a path. Unknown names give (name, None)."""
    if not name_or_path:
        return None, None
    if is_general(name_or_path):
        return GENERAL, None
    found = _find(cfg.get("_projects") or {}, str(name_or_path))
    if found:
        return found
    return str(name_or_path), None


def hotkey_bindings(cfg: dict, main_hotkey: str | None = None) -> list[tuple[str, str | None]]:
    """(hotkey, project) pairs: the main hotkey (project None = ``default_project``), the general hotkey
    (project ``General``), then one per entry of ``hotkeys``. Duplicate key combinations are dropped, first wins."""
    from .hotkeys import parse_hotkey
    out: list[tuple[str, str | None]] = []
    seen: set[tuple[int, int]] = set()

    def add(key: str | None, project: str | None) -> None:
        if not key:
            return
        combo = parse_hotkey(key)
        if combo in seen:
            return
        seen.add(combo)
        out.append((str(key), project))

    add(main_hotkey or cfg.get("hotkey") or "Ctrl+Alt+Shift+R", None)
    add(cfg.get("general_hotkey"), GENERAL)
    for project, key in (cfg.get("hotkeys") or {}).items():
        add(str(key), str(project))
    return out


def pause_binding(cfg: dict, recording: list[tuple[str, str | None]]) -> tuple[str | None, str | None]:
    """(pause hotkey, problem). The recording hotkeys keep their keys: a pause hotkey that is unreadable or equal
    to one of them is not bound, and the problem says why, instead of one silently replacing the other."""
    from .hotkeys import parse_hotkey
    key = cfg.get("pause_hotkey")
    if not key:
        return None, None
    try:
        combo = parse_hotkey(key)
    except ValueError as exc:
        return None, f"pause_hotkey is not used: {exc}"
    for other, project in recording:
        if parse_hotkey(other) == combo:
            owner = f"project {project}" if project else "the main recording hotkey"
            return None, f"pause_hotkey {key} is not used: it is the same key as {other} ({owner})"
    return str(key), None


def draw_binding(cfg: dict, recording: list[tuple[str, str | None]],
                 pause_key: str | None) -> tuple[str | None, str | None]:
    """(draw hotkey, problem), with the same rule as ``pause_binding``: every other hotkey keeps its key."""
    from .hotkeys import parse_hotkey
    key = cfg.get("draw_hotkey")
    if not key:
        return None, None
    try:
        combo = parse_hotkey(key, bare=True)
    except ValueError as exc:
        return None, f"draw_hotkey is not used: {exc}"
    taken = [(other, f"project {project}" if project else "the main recording hotkey") for other, project in recording]
    taken += [(pause_key, "pause/resume")] if pause_key else []
    for other, owner in taken:
        if parse_hotkey(other) == combo:
            return None, f"draw_hotkey {key} is not used: it is the same key as {other} ({owner})"
    return str(key), None
