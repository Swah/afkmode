"""Windows backends: ffmpeg screen capture (ddagrab with NVENC, or gdigrab), sounds and message boxes, shortcuts.

The hotkey listener and the overlay live in ``windows_hotkeys`` and ``windows_overlay``. Nothing here is imported
on other platforms except through ``get_backend()``, and every Win32 call happens inside a function.
"""

from __future__ import annotations

import os
import subprocess
import threading
from pathlib import Path

from .. import media
from .base import Backend, Capture, Notifier, Overlay, Shortcuts

# --- notifications and sounds ----------------------------------------------------------------------------

TONES = {
    "press": [(523, 60)],                # hotkey heard: starting up
    "busy": [(392, 40), (392, 40)],      # press ignored: a start or stop is still in progress
    "start": [(880, 120), (1175, 160)],  # recording is live: speak now
    "stop": [(660, 100), (440, 140)],
    "done": [(523, 90), (659, 90), (784, 140)],
    "error": [(220, 400)],
}


class WindowsNotifier(Notifier):
    def sound(self, kind: str, enabled: bool = True) -> None:
        if not enabled:
            return
        try:
            import winsound
            for freq, ms in TONES.get(kind, []):
                winsound.Beep(freq, ms)
        except Exception:
            pass

    def open_folder(self, folder, select=None) -> None:
        """Open File Explorer on a folder, with one file highlighted when given."""
        target = Path(select) if select and Path(select).exists() else None
        args = ["explorer.exe", f"/select,{target}"] if target else ["explorer.exe", str(folder)]
        try:
            subprocess.Popen(args)  # explorer.exe returns 1 even on success; nothing to check
        except OSError:
            pass

    def message(self, title: str, text: str, error: bool = False, wait: bool = False) -> None:
        """Show a top-most message box. By default it does not block the caller."""
        def show():
            import ctypes
            flags = 0x00040000 | (0x10 if error else 0x40)  # MB_TOPMOST | MB_ICONERROR / MB_ICONINFORMATION
            ctypes.windll.user32.MessageBoxW(None, text, title, flags)

        if wait:
            show()
        else:
            threading.Thread(target=show, daemon=False).start()


# --- capture ---------------------------------------------------------------------------------------------

def _wallclock_input(fmt: str, spec: str, extra: list[str] | None = None) -> list[str]:
    # FFmpeg 9.1 refuses -thread_queue_size in front of an input; pass it only where it is still a demuxer option.
    queue = ["-thread_queue_size", "1024"] if media.has_input_thread_queue_size() else []
    return ["-use_wallclock_as_timestamps", "1", *queue, *(extra or []), "-f", fmt, "-i", spec]


class WindowsCapture(Capture):
    def build_args(self, cfg: dict, out: Path, t0: float) -> tuple[list[str], dict]:
        cap, aud = cfg["capture"], cfg["audio"]
        fps = int(cap.get("fps") or 30)
        region = cap.get("region")
        backend = cap.get("backend") or "ddagrab"
        if cap.get("window_title"):
            backend = "gdigrab"
        if backend == "ddagrab" and not media.has_filter("ddagrab"):
            backend = "gdigrab"
        args = [media.tool("ffmpeg"), "-hide_banner", "-nostats", "-loglevel", "info", "-y"]

        if backend == "ddagrab":
            spec = (f"ddagrab=output_idx={int(cap.get('monitor') or 0)}:framerate={fps}:"
                    f"draw_mouse={int(bool(cap.get('draw_mouse', True)))}")
            if region:
                x, y, w, h = region
                spec += f":offset_x={x}:offset_y={y}:video_size={w}x{h}"
            args += _wallclock_input("lavfi", spec)
        else:
            extra = ["-framerate", str(fps), "-draw_mouse", "1" if cap.get("draw_mouse", True) else "0"]
            if region and not cap.get("window_title"):
                x, y, w, h = region
                extra += ["-offset_x", str(x), "-offset_y", str(y), "-video_size", f"{w}x{h}"]
            target = f"title={cap['window_title']}" if cap.get("window_title") else "desktop"
            args += _wallclock_input("gdigrab", target, extra)

        devices = media.list_dshow_devices()["audio"]
        mic = aud.get("mic_device") or (devices[0] if devices else None)
        if not mic:
            raise RuntimeError("No microphone found. Plug one in, or set talk.audio.mic_device.")
        if devices and mic not in devices:
            raise RuntimeError(f"Microphone {mic!r} is not connected. Available: {', '.join(devices)}")
        args += _wallclock_input("dshow", f"audio={mic}", ["-audio_buffer_size", "50"])
        system = aud.get("system_device")
        if system:
            args += _wallclock_input("dshow", f"audio={system}", ["-audio_buffer_size", "50"])

        args += ["-map", "0:v", "-map", "1:a"] + (["-map", "2:a"] if system else [])
        args += ["-copyts", "-output_ts_offset", f"-{t0:.3f}"]

        encoder = cap.get("encoder") or "auto"
        if encoder == "auto":
            encoder = "h264_nvenc" if media.has_encoder("h264_nvenc") else "libx264"
        q = str(cap.get("quality") or 23)
        if encoder == "h264_nvenc":
            args += ["-c:v", "h264_nvenc", "-preset", "p4", "-rc", "vbr", "-cq", q, "-bf", "0", "-g", str(fps * 2)]
        else:
            if backend == "ddagrab":
                args += ["-vf", "hwdownload,format=bgra"]
            args += ["-c:v", "libx264", "-preset", "veryfast", "-crf", q, "-pix_fmt", "yuv420p", "-g", str(fps * 2)]
        args += ["-c:a", "flac", "-metadata:s:a:0", "title=mic"]
        if system:
            args += ["-metadata:s:a:1", "title=system"]
        args += [str(out)]
        settings = {"backend": backend, "monitor": cap.get("monitor"), "window_title": cap.get("window_title"),
                    "region": region, "fps": fps, "draw_mouse": bool(cap.get("draw_mouse", True)),
                    "encoder": encoder, "quality": int(q), "mic_device": mic, "mic_track": 0,
                    "system_device": system, "system_track": 1 if system else None, "container": "mkv",
                    "clock": "wallclock, -copyts", "ffmpeg_t0_unix": round(t0, 3)}
        return args, settings

    def list_devices(self) -> dict[str, list[str]]:
        return media.list_dshow_devices()

    def doctor_checks(self, cfg: dict) -> dict:
        def fail(msg):
            raise RuntimeError(msg)

        mic = cfg["audio"].get("mic_device")

        def microphone():
            devices = media.list_dshow_devices()["audio"]
            if mic:
                return mic if mic in devices else fail(f"{mic!r} not connected; available: {devices}")
            return f"not configured; would use the first device: {devices[0]}" if devices else fail("none found")

        return {
            "ddagrab screen capture": lambda: media.has_filter("ddagrab") or fail("ffmpeg lacks ddagrab; gdigrab is used"),
            "h264_nvenc encoder": lambda: media.has_encoder("h264_nvenc") or fail("not available; libx264 (CPU) is used"),
            "microphone": microphone,
        }

    def make_process_dpi_aware(self) -> str:
        from .. import mouse
        return mouse.make_process_dpi_aware()

    def start_cursor_log(self, cfg: dict, session: Path, settings: dict, t0: float, dpi: str | None):
        """Start the cursor logger next to ffmpeg. Never fails the recording: problems are noted in session.json."""
        from .. import mouse
        if not cfg["capture"].get("log_mouse", True):
            return {"enabled": False, "reason": "capture.log_mouse is off"}, None
        try:
            geo = mouse.capture_geometry(settings)
            logger = mouse.Logger(session / mouse.FILE, t0, geo["origin"], rate_hz=mouse.RATE_HZ)
            logger.start()
        except Exception as exc:
            return {"enabled": False, "error": f"{type(exc).__name__}: {exc}"}, None
        meta = {"file": mouse.FILE, "columns": mouse.HEADER, "coords": "video pixels",
                "t": "seconds since ffmpeg_t0_unix; subtract timeline.file_start for the file timeline "
                     "(afkmode talk mouse does)",
                "buttons": "bitmask: 1 left, 2 right, 4 middle (physical buttons)",
                "origin": geo["origin"], "origin_source": geo["origin_source"], "capture_size": geo["capture_size"],
                "rate_hz": mouse.RATE_HZ, "dpi_awareness": dpi, "monitors": geo["monitors"],
                "virtual_screen": geo["virtual_screen"]}
        if geo.get("monitor_device"):
            meta["monitor_device"] = geo["monitor_device"]
        if dpi != "per-monitor":
            meta["warning"] = f"The recorder was {dpi} DPI aware, not per-monitor: cursor coordinates may be scaled."
        return meta, logger


# --- overlay ---------------------------------------------------------------------------------------------

class WindowsOverlay(Overlay):
    def run(self, session: Path, position: str = "top-right") -> int:
        from . import windows_overlay
        return windows_overlay.run(session, position)


# --- shortcuts -------------------------------------------------------------------------------------------

class WindowsShortcuts(Shortcuts):
    def folders(self) -> dict[str, Path]:
        appdata = os.environ.get("APPDATA") or str(Path(os.path.expanduser("~")) / "AppData" / "Roaming")
        programs = Path(appdata) / "Microsoft" / "Windows" / "Start Menu" / "Programs"
        return {"programs": programs, "startup": programs / "Startup"}

    def create(self, path: Path, target: str, arguments: str, description: str) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        script = ("$s=(New-Object -ComObject WScript.Shell).CreateShortcut($env:AFKMODE_LNK);"
                  "$s.TargetPath=$env:AFKMODE_TARGET;$s.Arguments=$env:AFKMODE_ARGS;"
                  "$s.WorkingDirectory=(Split-Path -Parent $env:AFKMODE_TARGET);"
                  "$s.Description=$env:AFKMODE_DESC;$s.Hotkey='';$s.WindowStyle=7;$s.Save()")
        env = {**os.environ, "AFKMODE_LNK": str(path), "AFKMODE_TARGET": target, "AFKMODE_ARGS": arguments,
               "AFKMODE_DESC": description}
        proc = subprocess.run(["powershell", "-NoProfile", "-NonInteractive", "-Command", script], env=env,
                              capture_output=True, text=True, creationflags=media.CREATE_NO_WINDOW)
        if proc.returncode != 0 or not path.exists():
            raise RuntimeError(f"Could not create {path}: {(proc.stderr or proc.stdout).strip()[:300]}")

    def remove(self, path: Path) -> None:
        path.unlink(missing_ok=True)

    def launch(self, path: Path) -> None:
        # Through Explorer, as at sign-in: a direct child of this shell would die with it.
        subprocess.Popen(["explorer.exe", str(path)])


class WindowsBackend(Backend):
    name = "windows"
    is_supported = True

    def __init__(self):
        from .windows_hotkeys import WindowsHotkeys
        self.notify = WindowsNotifier()
        self.capture = WindowsCapture()
        self.hotkeys = WindowsHotkeys(self.notify)
        self.overlay = WindowsOverlay()
        self.shortcuts = WindowsShortcuts()
