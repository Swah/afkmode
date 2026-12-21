"""Resident hotkey listener on Windows (RegisterHotKey).

One listener per user session: a named mutex keeps a second copy from starting, and a named event lets
`afkmode talk hotkeys --stop` end it cleanly.
"""

from __future__ import annotations

import ctypes
import time
from ctypes import wintypes
from pathlib import Path

from .. import config as cfgmod
from .. import hotkeys as hk
from .. import recorder
from .base import Hotkeys

MUTEX_NAME = r"Local\AfkmodeTalk-hotkeys"
QUIT_EVENT_NAME = r"Local\AfkmodeTalk-hotkeys-quit"

MOD_NOREPEAT = 0x4000
WM_HOTKEY = 0x0312
PM_REMOVE = 0x1
QS_ALLINPUT = 0x04FF
WAIT_OBJECT_0 = 0
INFINITE = 0xFFFFFFFF
ERROR_ALREADY_EXISTS = 183
EVENT_MODIFY_STATE = 0x0002
SYNCHRONIZE = 0x00100000


def _kernel32():
    k = ctypes.WinDLL("kernel32", use_last_error=True)
    k.CreateMutexW.restype = wintypes.HANDLE
    k.CreateMutexW.argtypes = [ctypes.c_void_p, wintypes.BOOL, wintypes.LPCWSTR]
    k.OpenMutexW.restype = wintypes.HANDLE
    k.OpenMutexW.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.LPCWSTR]
    k.CreateEventW.restype = wintypes.HANDLE
    k.CreateEventW.argtypes = [ctypes.c_void_p, wintypes.BOOL, wintypes.BOOL, wintypes.LPCWSTR]
    k.OpenEventW.restype = wintypes.HANDLE
    k.OpenEventW.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.LPCWSTR]
    k.SetEvent.argtypes = [wintypes.HANDLE]
    k.ResetEvent.argtypes = [wintypes.HANDLE]
    k.CloseHandle.argtypes = [wintypes.HANDLE]
    return k


def _user32():
    u = ctypes.WinDLL("user32", use_last_error=True)
    u.RegisterHotKey.argtypes = [wintypes.HWND, ctypes.c_int, wintypes.UINT, wintypes.UINT]
    u.UnregisterHotKey.argtypes = [wintypes.HWND, ctypes.c_int]
    u.MsgWaitForMultipleObjects.restype = wintypes.DWORD
    u.MsgWaitForMultipleObjects.argtypes = [wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE), wintypes.BOOL,
                                            wintypes.DWORD, wintypes.DWORD]
    u.PeekMessageW.argtypes = [ctypes.POINTER(wintypes.MSG), wintypes.HWND, wintypes.UINT, wintypes.UINT,
                               wintypes.UINT]
    return u


class WindowsHotkeys(Hotkeys):
    def __init__(self, notifier):
        self._notify = notifier

    def listener_running(self) -> bool:
        k = _kernel32()
        handle = k.OpenMutexW(SYNCHRONIZE, False, MUTEX_NAME)
        if handle:
            k.CloseHandle(handle)
            return True
        return False

    def stop_listener(self, timeout: float = 5.0) -> bool:
        """Ask the running listener to exit; True when one was running and has exited."""
        k = _kernel32()
        event = k.OpenEventW(EVENT_MODIFY_STATE, False, QUIT_EVENT_NAME)
        if not event:
            return False
        k.SetEvent(event)
        k.CloseHandle(event)
        deadline = time.time() + timeout
        while time.time() < deadline and self.listener_running():
            time.sleep(0.05)
        return not self.listener_running()

    def run(self, main_hotkey: str | None = None) -> int:
        """Register the hotkeys and wait for presses until `afkmode talk hotkeys --stop` (or sign-out)."""
        k, u = _kernel32(), _user32()
        cfg = cfgmod.load()
        mutex = k.CreateMutexW(None, True, MUTEX_NAME)
        if not mutex or ctypes.get_last_error() == ERROR_ALREADY_EXISTS:
            hk.log(cfg, "hotkey listener: another listener is already running; this one exits")
            return 0
        quit_event = k.CreateEventW(None, True, False, QUIT_EVENT_NAME)
        k.ResetEvent(quit_event)             # a --stop aimed at a previous listener may have left it set

        try:
            pairs = hk.bindings(cfg, main_hotkey)
        except ValueError as exc:
            self._notify.message("Point and Talk hotkeys", str(exc), error=True, wait=True)
            return 1
        registered: dict[int, tuple[str, str | None]] = {}
        failed: list[str] = []
        for i, (key, project) in enumerate(pairs, start=1):
            mods, vk = hk.parse_hotkey(key)
            if u.RegisterHotKey(None, i, mods | MOD_NOREPEAT, vk):
                registered[i] = (key, project)
            else:
                failed.append(f"{key} ({project or 'default project'}): Windows error {ctypes.get_last_error()}")
        # The pause hotkey: one more id, never one of the recording keys (MOD_NOREPEAT: holding it toggles once).
        pause_key, conflict = hk.pause_binding(cfg, pairs)
        pause_id = len(pairs) + 1
        if pause_key:
            mods, vk = hk.parse_hotkey(pause_key)
            if not u.RegisterHotKey(None, pause_id, mods | MOD_NOREPEAT, vk):
                failed.append(f"{pause_key} (pause/resume): Windows error {ctypes.get_last_error()}")
                pause_key = None
        # The draw key is held, not pressed: the recorder itself registers it while a recording is live. Only try it
        # here, to report a key that another program owns before it is needed.
        draw_key, draw_conflict = hk.draw_binding(cfg, pairs, pause_key)
        if draw_key and not recorder.active(Path(cfg["sessions_dir"])):
            mods, vk = hk.parse_hotkey(draw_key, bare=True)
            if u.RegisterHotKey(None, pause_id + 1, mods | MOD_NOREPEAT, vk):
                u.UnregisterHotKey(None, pause_id + 1)
            else:
                failed.append(f"{draw_key} (hold to draw): Windows error {ctypes.get_last_error()}")
        summary = ", ".join([f"{key} -> {project or 'default'}" for key, project in registered.values()]
                            + ([f"{pause_key} -> pause/resume"] if pause_key else []))
        hk.log(cfg, f"hotkey listener started: {summary or 'no hotkeys'}")
        problems = []
        if failed:
            problems.append("These hotkeys are taken by another program:\n" + "\n".join(failed))
        problems += [text for text in (conflict, draw_conflict) if text]
        if problems:
            text = "\n\n".join(problems)
            hk.log(cfg, "hotkey listener: " + text.replace("\n", "; "))
            self._notify.sound("error", cfg.get("sounds", True))
            self._notify.message("Point and Talk hotkeys", text, error=True)
        if not registered and not pause_key:
            return 1

        toggler = hk.Toggler()
        msg = wintypes.MSG()
        handles = (wintypes.HANDLE * 1)(quit_event)
        try:
            while True:
                r = u.MsgWaitForMultipleObjects(1, handles, False, INFINITE, QS_ALLINPUT)
                if r == WAIT_OBJECT_0:
                    break
                while u.PeekMessageW(ctypes.byref(msg), None, 0, 0, PM_REMOVE):
                    if msg.message == WM_HOTKEY and msg.wParam in registered:
                        toggler.press(registered[msg.wParam][1])
                    elif msg.message == WM_HOTKEY and pause_key and msg.wParam == pause_id:
                        toggler.pause()
        finally:
            for i in registered:
                u.UnregisterHotKey(None, i)
            if pause_key:
                u.UnregisterHotKey(None, pause_id)
            hk.log(cfg, "hotkey listener stopped")
            k.CloseHandle(quit_event)
            k.CloseHandle(mutex)
        return 0
