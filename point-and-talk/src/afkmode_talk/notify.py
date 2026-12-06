"""Feedback for hotkey use, where there is no console: short beeps, and a message box for errors.

Thin wrappers over the platform notifier, so callers need not know the backend."""

from __future__ import annotations

from . import platform as plat


def sound(kind: str, enabled: bool = True) -> None:
    plat.get_backend().notify.sound(kind, enabled)


def message(title: str, text: str, error: bool = False, wait: bool = False) -> None:
    plat.get_backend().notify.message(title, text, error=error, wait=wait)


def open_folder(folder, select=None) -> None:
    plat.get_backend().notify.open_folder(folder, select=select)
