"""Hotkey text parsing and the press handler. The listener itself (Windows RegisterHotKey) is a platform backend.

A resident listener stays loaded, ticks the instant a key is pressed and runs one toggle at a time: a press while
a start or stop is still in progress gets a short "busy" blip and is ignored. The pause hotkey goes through the same
queue of one: it pauses or resumes the running recording, and does nothing when nothing is recording.
"""

from __future__ import annotations

import contextlib
import re
import threading
import traceback
from datetime import datetime
from pathlib import Path

from . import config as cfgmod
from . import platform as plat

MOD_ALT, MOD_CONTROL, MOD_SHIFT, MOD_WIN = 0x1, 0x2, 0x4, 0x8

_MODIFIERS = {"ctrl": MOD_CONTROL, "control": MOD_CONTROL, "alt": MOD_ALT, "shift": MOD_SHIFT,
              "win": MOD_WIN, "windows": MOD_WIN}


def parse_hotkey(text: str, bare: bool = False) -> tuple[int, int]:
    """'Ctrl+Alt+Shift+R' -> (modifier flags, virtual-key code). Keys: A-Z, 0-9, F1-F24.
    With ``bare``, a function key alone is accepted too (never a letter or digit: it could no longer be typed)."""
    parts = [p.strip().lower() for p in str(text).split("+") if p.strip()]
    if len(parts) < 2 and not (bare and parts and re.fullmatch(r"f\d+", parts[0])):
        raise ValueError(f"Hotkey {text!r} needs at least one modifier and a key, e.g. Ctrl+Alt+Shift+R")
    mods = 0
    for part in parts[:-1]:
        if part not in _MODIFIERS:
            raise ValueError(f"Unknown modifier {part!r} in hotkey {text!r}")
        mods |= _MODIFIERS[part]
    key = parts[-1]
    if len(key) == 1 and key.isalnum() and key.isascii():
        vk = ord(key.upper())
    elif key.startswith("f") and key[1:].isdigit() and 1 <= int(key[1:]) <= 24:
        vk = 0x70 + int(key[1:]) - 1
    else:
        raise ValueError(f"Unsupported key {key!r} in hotkey {text!r}; use A-Z, 0-9 or F1-F24")
    return mods, vk


def bindings(cfg: dict, main_hotkey: str | None = None) -> list[tuple[str, str | None]]:
    return cfgmod.hotkey_bindings(cfg, main_hotkey)


def pause_binding(cfg: dict, recording: list[tuple[str, str | None]]) -> tuple[str | None, str | None]:
    return cfgmod.pause_binding(cfg, recording)


def draw_binding(cfg: dict, recording: list[tuple[str, str | None]],
                 pause_key: str | None) -> tuple[str | None, str | None]:
    return cfgmod.draw_binding(cfg, recording, pause_key)


def log(cfg: dict, text: str) -> None:
    try:
        root = Path(cfg["sessions_dir"])
        root.mkdir(parents=True, exist_ok=True)
        with open(root / "point-and-talk.log", "a", encoding="utf-8") as fh:
            fh.write(f"--- {datetime.now().isoformat(timespec='seconds')} {text}\n")
    except OSError:
        pass


class Toggler:
    """Runs one toggle at a time on a worker thread, so the listener's message loop always answers at once."""

    def __init__(self, reload_config=None):
        self.lock = threading.Lock()
        self._reload = reload_config or cfgmod.load

    def press(self, project: str | None) -> None:
        cfg = self._reload()                  # reread the configuration on every press
        sounds = cfg.get("sounds", True)
        backend = plat.get_backend()
        if not self.lock.acquire(blocking=False):
            backend.notify.sound("busy", sounds)
            log(cfg, f"hotkey ({project or 'default'}): ignored, a start or stop is still running")
            return
        backend.notify.sound("press", sounds)  # instant feedback, before any disk or process work
        threading.Thread(target=self._run, args=(cfg, project), daemon=True).start()

    def pause(self) -> None:
        """Pause or resume the running recording. The host beeps once it has paused or resumed."""
        cfg = self._reload()
        if not self.lock.acquire(blocking=False):
            plat.get_backend().notify.sound("busy", cfg.get("sounds", True))
            log(cfg, "pause hotkey: ignored, a start, stop, pause or resume is still running")
            return
        threading.Thread(target=self._run, args=(cfg, None, True), daemon=True).start()

    def _run(self, cfg: dict, project: str | None, pause: bool = False) -> None:
        from . import cli                    # deferred: keeps listener start-up light
        backend = plat.get_backend()
        try:
            root = Path(cfg["sessions_dir"])
            root.mkdir(parents=True, exist_ok=True)
            with open(root / "point-and-talk.log", "a", encoding="utf-8", buffering=1) as fh, \
                    contextlib.redirect_stdout(fh), contextlib.redirect_stderr(fh):
                print(f"--- {datetime.now().isoformat(timespec='seconds')} hotkey "
                      + ("pause" if pause else "toggle") + (f" --project {project}" if project else ""))
                try:
                    if pause:
                        cli.pause_toggle(cfg)
                    else:
                        cli.toggle(cfgmod.load(project) if project else cfg, project=project, press_sound=False)
                except Exception as exc:
                    traceback.print_exc()
                    backend.notify.sound("error", cfg.get("sounds", True))
                    backend.notify.message("Point and Talk", str(exc), error=True)
        finally:
            self.lock.release()


def run(main_hotkey: str | None = None) -> int:
    """Register the hotkeys and wait for presses until `afkmode talk hotkeys --stop` (or sign-out)."""
    return plat.get_backend().hotkeys.run(main_hotkey)


def stop_listener() -> bool:
    return plat.get_backend().hotkeys.stop_listener()


def listener_running() -> bool:
    return plat.get_backend().hotkeys.listener_running()
