"""Per-user folders. Override with AFKMODE_CONFIG_DIR / AFKMODE_STATE_DIR / AFKMODE_CACHE_DIR."""
from __future__ import annotations

import os
from pathlib import Path

from .platform import is_windows

APP = "afkmode"


def _override(var: str) -> Path | None:
    value = os.environ.get(var)
    return Path(os.path.expanduser(value)) if value else None


def _home() -> Path:
    return Path(os.path.expanduser("~"))


def config_dir() -> Path:
    o = _override("AFKMODE_CONFIG_DIR")
    if o:
        return o
    if is_windows():
        base = os.environ.get("APPDATA")
        return (Path(base) if base else _home() / "AppData" / "Roaming") / APP
    base = os.environ.get("XDG_CONFIG_HOME")
    return (Path(base) if base else _home() / ".config") / APP


def state_dir() -> Path:
    o = _override("AFKMODE_STATE_DIR")
    if o:
        return o
    if is_windows():
        base = os.environ.get("LOCALAPPDATA")
        return (Path(base) if base else _home() / "AppData" / "Local") / APP
    base = os.environ.get("XDG_STATE_HOME")
    return (Path(base) if base else _home() / ".local" / "state") / APP


def cache_dir() -> Path:
    o = _override("AFKMODE_CACHE_DIR")
    if o:
        return o
    if is_windows():
        base = os.environ.get("LOCALAPPDATA")
        return (Path(base) if base else _home() / "AppData" / "Local") / APP / "cache"
    base = os.environ.get("XDG_CACHE_HOME")
    return (Path(base) if base else _home() / ".cache") / APP
