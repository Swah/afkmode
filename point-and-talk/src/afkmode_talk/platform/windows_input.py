"""Windows keyboard and XInput polling for the active recording."""

from __future__ import annotations

import ctypes
import threading
import time
from ctypes import wintypes
from pathlib import Path

from .. import input_track as track

RATE_HZ = 120
KEYS = {
    0x08: "Backspace", 0x09: "Tab", 0x0D: "Enter", 0x10: "Shift", 0x11: "Ctrl", 0x12: "Alt",
    0x13: "Pause", 0x14: "CapsLock", 0x1B: "Escape", 0x20: "Space", 0x21: "PageUp", 0x22: "PageDown",
    0x23: "End", 0x24: "Home", 0x25: "Left", 0x26: "Up", 0x27: "Right", 0x28: "Down",
    0x2C: "PrintScreen", 0x2D: "Insert", 0x2E: "Delete", 0x5B: "Meta", 0x5C: "Meta", 0x5D: "Menu",
    0x6A: "NumpadMultiply", 0x6B: "NumpadAdd", 0x6D: "NumpadSubtract", 0x6E: "NumpadDecimal",
    0x6F: "NumpadDivide", 0x90: "NumLock", 0x91: "ScrollLock",
    0xBA: "Semicolon", 0xBB: "Equal", 0xBC: "Comma", 0xBD: "Minus", 0xBE: "Period",
    0xBF: "Slash", 0xC0: "Backquote", 0xDB: "BracketLeft", 0xDC: "Backslash",
    0xDD: "BracketRight", 0xDE: "Quote", 0xE2: "IntlBackslash",
    **{ord(c): c for c in "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"},
    **{0x60 + n: f"Numpad{n}" for n in range(10)},
    **{0x70 + n: f"F{n + 1}" for n in range(24)},
}
PAD_BITS = {
    0x0001: "DPadUp", 0x0002: "DPadDown", 0x0004: "DPadLeft", 0x0008: "DPadRight",
    0x0010: "Start", 0x0020: "Back", 0x0040: "LeftThumb", 0x0080: "RightThumb",
    0x0100: "LeftShoulder", 0x0200: "RightShoulder",
    0x1000: "A", 0x2000: "B", 0x4000: "X", 0x8000: "Y",
}


class _State(ctypes.Structure):
    # XINPUT_STATE contains a packet number followed by XINPUT_GAMEPAD.
    _fields_ = [("packet", wintypes.DWORD), ("buttons", wintypes.WORD),
                ("lt", ctypes.c_ubyte), ("rt", ctypes.c_ubyte),
                ("lx", ctypes.c_short), ("ly", ctypes.c_short),
                ("rx", ctypes.c_short), ("ry", ctypes.c_short)]


def _xinput_get_state():
    for dll in ("xinput1_4.dll", "xinput1_3.dll", "xinput9_1_0.dll"):
        try:
            # LOAD_LIBRARY_SEARCH_SYSTEM32 avoids loading a DLL from the game's working directory.
            fn = ctypes.WinDLL(dll, winmode=0x800).XInputGetState
        except (OSError, AttributeError):
            continue
        fn.argtypes = [wintypes.DWORD, ctypes.POINTER(_State)]
        fn.restype = wintypes.DWORD
        return fn
    return None


class Logger:
    def __init__(self, path: Path, t0: float, policy: str, title: str | None):
        self.t0, self.title = t0, title
        self._keys = {vk: name for vk, label in KEYS.items() if (name := track.key_name(label, policy))}
        user32 = ctypes.WinDLL("user32", winmode=0x800)
        self._key_state = user32.GetAsyncKeyState
        self._key_state.argtypes = [ctypes.c_int]
        self._key_state.restype = ctypes.c_short
        self._find = user32.FindWindowW
        self._find.argtypes = [wintypes.LPCWSTR, wintypes.LPCWSTR]
        self._find.restype = wintypes.HWND
        self._foreground = user32.GetForegroundWindow
        self._foreground.restype = wintypes.HWND
        self._pad_state = _xinput_get_state()
        self.xinput_available = self._pad_state is not None
        self._devices: set[str] = set()
        self._keyboard: set[int] = set()
        self._suppressed: set[int] = set()
        self._target = None
        self._pads: dict[int, dict[str, str]] = {}
        self._probe_after = [0.0] * 4
        self._rows = 0
        self._error = None
        self._lock = threading.Lock()
        self._finish = threading.Event()
        self._paused = False
        self._fh = path.open("w", encoding="ascii", newline="\n", buffering=1)
        try:
            self._fh.write(track.HEADER + "\n")
            self._thread = threading.Thread(target=self._run, name="afkmode-talk-input", daemon=True)
            self._thread.start()
        except BaseException:
            self._fh.close()
            raise

    def _write(self, t, device, control, state):
        self._fh.write(track.csv_line((t, device, control, state)))
        self._rows += 1

    def _release_keys(self, t):
        for vk in sorted(self._keyboard):
            self._write(t, "keyboard", self._keys[vk], "up")
        self._keyboard.clear()
        self._suppressed.clear()
        self._target = None

    def _sample_keys(self, t):
        if not self._keys:
            return
        target = self._find(None, self.title) if self.title else None
        if self.title and (not target or self._foreground() != target):
            self._release_keys(t)
            return
        held = {vk for vk in self._keys if self._key_state(vk) < 0}
        if 0x5C in held:   # either Windows key represents the same Meta control
            held.remove(0x5C)
            held.add(0x5B)
        if self.title and self._foreground() != target:
            self._release_keys(t)
            return
        self._devices.add("keyboard")
        if self.title and self._target != target:
            self._release_keys(t)
            self._target = target
            self._suppressed = held.copy()   # discard keys already held on entry to the focused window
        self._suppressed.intersection_update(held)
        held.difference_update(self._suppressed)
        for vk in sorted(self._keyboard - held):
            self._write(t, "keyboard", self._keys[vk], "up")
        for vk in sorted(held - self._keyboard):
            self._write(t, "keyboard", self._keys[vk], "down")
        self._keyboard = held

    def _pad_changes(self, t, slot, current):
        previous = self._pads.get(slot, {})
        device = f"gamepad{slot}"
        for control in sorted(previous.keys() | current.keys()):
            if previous.get(control) != current.get(control):
                released = "dir=center" if control in track.STICKS else "up"
                self._write(t, device, control, current.get(control, released))

    def _sample_pads(self, t):
        if self._pad_state is None:
            return
        now = time.monotonic()
        for slot, probe_after in enumerate(self._probe_after):
            if now < probe_after:
                continue
            pad = _State()
            if self._pad_state(slot, ctypes.byref(pad)) != 0:
                self._pad_changes(t, slot, {})
                self._pads.pop(slot, None)
                self._probe_after[slot] = now + 1   # avoid hammering disconnected XInput slots
                continue
            self._devices.add(f"gamepad{slot}")
            current = {name: "down" for bit, name in PAD_BITS.items() if pad.buttons & bit}
            for control, value in (("LeftTrigger", pad.lt), ("RightTrigger", pad.rt)):
                if value > 30:
                    current[control] = "down"
            for control, x, y, deadzone in (("LeftStick", pad.lx, pad.ly, 7849),
                                            ("RightStick", pad.rx, pad.ry, 8689)):
                value = track.direction(x, y, deadzone)
                if value != "center":
                    current[control] = f"dir={value}"
            self._pad_changes(t, slot, current)
            self._pads[slot] = current

    def _run(self):
        try:
            while not self._finish.is_set():
                started = time.perf_counter()
                with self._lock:
                    if not self._paused and not self._finish.is_set():
                        t = time.time() - self.t0
                        self._sample_keys(t)
                        self._sample_pads(t)
                self._finish.wait(max(0, 1 / RATE_HZ - (time.perf_counter() - started)))
        except Exception as exc:
            self._error = f"{type(exc).__name__}: {exc}"

    def pause(self):
        with self._lock:
            self._paused = True
            if self._error:
                return
            try:
                t = time.time() - self.t0
                self._release_keys(t)
                for slot in self._pads:
                    self._pad_changes(t, slot, {})
                self._pads.clear()
            except OSError as exc:
                self._error = f"{type(exc).__name__}: {exc}"
                self._finish.set()

    def resume(self):
        with self._lock:
            self._probe_after = [0.0] * 4
            self._paused = False

    def stop(self) -> dict:
        self._finish.set()
        self._thread.join()
        try:
            self._fh.close()
        except OSError as exc:
            self._error = f"{type(exc).__name__}: {exc}"
        return {"rows": self._rows, "devices": sorted(self._devices),
                **({"error": self._error} if self._error else {})}
