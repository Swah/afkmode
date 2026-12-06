"""Platform backends. ``get_backend()`` picks one; importing this package never fails on any platform."""

from __future__ import annotations

import sys

from .base import Backend, Capture, Hotkeys, NotSupported, Notifier, Overlay, Shortcuts

__all__ = ["Backend", "Capture", "Hotkeys", "NotSupported", "Notifier", "Overlay", "Shortcuts", "get_backend", "require_supported", "set_backend"]

_cached: Backend | None = None


def get_backend() -> Backend:
    global _cached
    if _cached is None:
        if sys.platform == "win32":
            from .windows import WindowsBackend
            _cached = WindowsBackend()
        else:
            from .unsupported import UnsupportedBackend
            _cached = UnsupportedBackend(sys.platform)
    return _cached


def set_backend(backend: Backend | None) -> None:
    """For tests: replace (or with None reset) the backend."""
    global _cached
    _cached = backend


def require_supported(feature: str = "Recording") -> Backend:
    """The backend, or ``NotSupported`` with a clear message where there is no implementation yet."""
    backend = get_backend()
    if not backend.is_supported:
        raise NotSupported(feature, backend.name)
    return backend
