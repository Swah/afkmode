"""The backend for platforms without an implementation: every operation raises ``NotSupported``, except that
sounds and folder opening do nothing and messages print."""

from __future__ import annotations

from pathlib import Path

from . import base
from .base import Backend, NotSupported


class _Unsupported:
    feature = "this feature"

    def __init__(self, platform: str):
        self._platform = platform

    def _fail(self):
        raise NotSupported(self.feature, self._platform)


class _Capture(_Unsupported, base.Capture):
    feature = "Screen capture"

    def build_args(self, cfg, out, t0):
        self._fail()

    def list_devices(self):
        self._fail()


class _Hotkeys(_Unsupported, base.Hotkeys):
    feature = "Global hotkeys"

    def run(self, main_hotkey=None):
        self._fail()

    def listener_running(self):
        return False

    def stop_listener(self, timeout=5.0):
        return False


class _Overlay(_Unsupported, base.Overlay):
    feature = "The status overlay"

    def run(self, session, position="top-right"):
        self._fail()


class _Notifier(_Unsupported, base.Notifier):
    feature = "Notifications"

    def sound(self, kind, enabled=True):
        return None

    def message(self, title, text, error=False, wait=False):
        print(f"{title}: {text}")

    def open_folder(self, folder, select=None):
        return None


class _Shortcuts(_Unsupported, base.Shortcuts):
    feature = "Shortcut setup"

    def folders(self):
        self._fail()

    def create(self, path, target, arguments, description):
        self._fail()

    def remove(self, path):
        self._fail()

    def launch(self, path):
        self._fail()


class UnsupportedBackend(Backend):
    is_supported = False

    def __init__(self, platform: str):
        self.name = platform
        self.capture = _Capture(platform)
        self.hotkeys = _Hotkeys(platform)
        self.overlay = _Overlay(platform)
        self.notify = _Notifier(platform)
        self.shortcuts = _Shortcuts(platform)
