"""Small backend interfaces. Only Windows backends exist yet; other platforms get ``Unsupported``."""

from __future__ import annotations

from pathlib import Path
from typing import Any


class NotSupported(RuntimeError):
    """The feature has no backend on this platform yet."""

    def __init__(self, feature: str, platform: str):
        super().__init__(f"{feature} is not supported yet on {platform}; Point and Talk currently runs on Windows only.")


class Capture:
    """Screen and microphone capture."""

    def build_args(self, cfg: dict, out: Path, t0: float) -> tuple[list[str], dict]:
        """ffmpeg arguments that record to ``out`` with every input on the wall clock, plus the settings used."""
        raise NotImplementedError

    def list_devices(self) -> dict[str, list[str]]:
        """Audio and video capture devices by kind (``audio``, ``video``)."""
        raise NotImplementedError

    def doctor_checks(self, cfg: dict) -> dict[str, Any]:
        """Backend-specific checks: ``name -> callable returning a detail string or raising``."""
        return {}

    def make_process_dpi_aware(self) -> str:
        return "unsupported"

    def start_cursor_log(self, cfg: dict, session: Path, settings: dict, t0: float, dpi: str | None):
        """Start logging the cursor next to the recording. Returns (metadata dict or None, logger or None)."""
        return None, None

    def followed_mic(self, settings: dict) -> str | None:
        """While recording: the microphone to switch to when ``mic_device`` follows the system's default recording
        device and that default changed to another connected microphone; None otherwise (cheap, polled each second)."""
        return None

    def start_input_log(self, cfg: dict, session: Path, t0: float):
        """Start logging keys and gamepads. Returns (metadata dict or None, logger or None)."""
        return None, None

    def start_marker(self, cfg: dict, session: Path, settings: dict, t0: float, live):
        """Start hold-to-draw, reporting to ``live`` (livestate.LiveState). Returns (metadata or None, marker or
        None); the marker has pause(), resume() and stop(), like the loggers."""
        return None, None


class Hotkeys:
    """Global hotkeys: a resident listener."""

    def run(self, main_hotkey: str | None = None) -> int:
        raise NotImplementedError

    def listener_running(self) -> bool:
        raise NotImplementedError

    def stop_listener(self, timeout: float = 5.0) -> bool:
        raise NotImplementedError


class Overlay:
    """A small on-screen status badge that follows a session's status file."""

    def run(self, session: Path, position: str = "top-right") -> int:
        raise NotImplementedError


class Notifier:
    """Sounds, message boxes and opening folders."""

    def sound(self, kind: str, enabled: bool = True) -> None:
        raise NotImplementedError

    def message(self, title: str, text: str, error: bool = False, wait: bool = False) -> None:
        raise NotImplementedError

    def open_folder(self, folder, select=None) -> None:
        raise NotImplementedError


class Shortcuts:
    """Shortcut files (Start-menu entries and the start-at-sign-in entry). Planning is in ``afkmode_talk.setup``."""

    def folders(self) -> dict[str, Path]:
        """``{"programs": <Start menu programs folder>, "startup": <Startup folder>}``."""
        raise NotImplementedError

    def create(self, path: Path, target: str, arguments: str, description: str) -> None:
        raise NotImplementedError

    def remove(self, path: Path) -> None:
        raise NotImplementedError

    def launch(self, path: Path) -> None:
        """Start what a shortcut starts, the way a sign-in would."""
        raise NotImplementedError


class Backend:
    name = "unknown"
    capture: Capture
    hotkeys: Hotkeys
    overlay: Overlay
    notify: Notifier
    shortcuts: Shortcuts
    is_supported = False
