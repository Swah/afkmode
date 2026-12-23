"""Windows backends: ffmpeg screen capture (ddagrab with NVENC, or gdigrab), sounds and message boxes, shortcuts.

The hotkey listener and the overlay live in ``windows_hotkeys`` and ``windows_overlay``. Nothing here is imported
on other platforms except through ``get_backend()``, and every Win32 call happens inside a function.
"""

from __future__ import annotations

import os
import subprocess
import threading
import time
from pathlib import Path

from .. import media
from . import windows_audio
from .base import Backend, Capture, Notifier, Overlay, Shortcuts

MIC_LOOKS, MIC_RECHECK_S = 5, 30.0          # see WindowsCapture.followed_mic

# --- notifications and sounds ----------------------------------------------------------------------------

TONES = {
    "press": [(523, 60)],                # hotkey heard: starting up
    "busy": [(392, 40), (392, 40)],      # press ignored: a start or stop is still in progress
    "start": [(880, 120), (1175, 160)],  # recording is live: speak now
    "stop": [(660, 100), (440, 140)],
    "pause": [(587, 90), (392, 140)],    # paused: nothing is recorded until resumed
    "resume": [(392, 90), (587, 140)],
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

def dxgi_outputs(adapter_index: int = 0) -> list[dict]:
    """The outputs of one DXGI adapter, in the order ddagrab's output_idx counts them.

    ddagrab without a hardware device opens the default adapter (0) and takes output number output_idx from it.
    Each entry: index, device name and desktop rect [x, y, w, h] in physical pixels. Empty if DXGI is unavailable.
    """
    import ctypes
    import uuid
    from ctypes import wintypes

    class GUID(ctypes.Structure):
        _fields_ = [("Data1", ctypes.c_uint32), ("Data2", ctypes.c_uint16), ("Data3", ctypes.c_uint16),
                    ("Data4", ctypes.c_ubyte * 8)]

    class DXGI_OUTPUT_DESC(ctypes.Structure):
        _fields_ = [("DeviceName", wintypes.WCHAR * 32), ("DesktopCoordinates", wintypes.RECT),
                    ("AttachedToDesktop", wintypes.BOOL), ("Rotation", ctypes.c_uint), ("Monitor", wintypes.HMONITOR)]

    def method(obj, index, *argtypes):
        vtbl = ctypes.cast(obj, ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p))).contents
        return ctypes.WINFUNCTYPE(ctypes.c_long, ctypes.c_void_p, *argtypes)(vtbl[index])

    def release(obj):
        method(obj, 2)(obj)

    iid = GUID()
    ctypes.memmove(ctypes.byref(iid), uuid.UUID("7b7166ec-21c7-44ae-b21a-c9ae321ae369").bytes_le, 16)  # IDXGIFactory
    factory, adapter = ctypes.c_void_p(), ctypes.c_void_p()
    found: list[dict] = []
    try:
        if ctypes.windll.dxgi.CreateDXGIFactory(ctypes.byref(iid), ctypes.byref(factory)) != 0:
            return found
    except (OSError, AttributeError):
        return found
    try:
        # IDXGIFactory::EnumAdapters and IDXGIAdapter::EnumOutputs are vtable slot 7; IDXGIOutput::GetDesc too.
        if method(factory, 7, ctypes.c_uint, ctypes.POINTER(ctypes.c_void_p))(factory, adapter_index,
                                                                              ctypes.byref(adapter)) != 0:
            return found
        try:
            i = 0
            while True:
                output = ctypes.c_void_p()
                if method(adapter, 7, ctypes.c_uint, ctypes.POINTER(ctypes.c_void_p))(adapter, i,
                                                                                    ctypes.byref(output)) != 0:
                    break
                try:
                    desc = DXGI_OUTPUT_DESC()
                    hr = method(output, 7, ctypes.POINTER(DXGI_OUTPUT_DESC))(output, ctypes.byref(desc))
                    if hr == 0 and desc.AttachedToDesktop:
                        r = desc.DesktopCoordinates
                        found.append({"index": i, "device": desc.DeviceName,
                                      "rect": [r.left, r.top, r.right - r.left, r.bottom - r.top]})
                finally:
                    release(output)
                i += 1
        finally:
            release(adapter)
    finally:
        release(factory)
    return found


def cursor_position() -> tuple[int, int] | None:
    import ctypes
    from ctypes import wintypes
    pt = wintypes.POINT()
    return (pt.x, pt.y) if ctypes.windll.user32.GetCursorPos(ctypes.byref(pt)) else None


def output_at(outputs: list[dict], point: tuple[int, int] | None) -> dict | None:
    """The output whose desktop rect contains the point, if any."""
    if point is None:
        return None
    x, y = point
    for o in outputs:
        ox, oy, w, h = o["rect"]
        if ox <= x < ox + w and oy <= y < oy + h:
            return o
    return None


def resolve_monitor(setting) -> tuple[int, dict | None, str]:
    """ddagrab output index for capture.monitor: a number, or "cursor" for the screen the pointer is on.

    Returns the index, the DXGI output it names (None when DXGI cannot tell), and how it was chosen."""
    outputs: list[dict] = []
    try:
        outputs = dxgi_outputs()
    except Exception:
        outputs = []
    if str(setting).strip().lower() == "cursor":
        from .. import mouse
        mouse.make_process_dpi_aware()  # physical pixels, like the DXGI rects
        point = cursor_position()
        found = output_at(outputs, point)
        if found:
            return found["index"], found, f"cursor at {list(point)} on DXGI output {found['index']}"
        return 0, next((o for o in outputs if o["index"] == 0), None), (
            f"cursor at {list(point) if point else 'unknown'} on no DXGI output; output 0 used")
    idx = int(setting or 0)
    return idx, next((o for o in outputs if o["index"] == idx), None), f"capture.monitor {idx}"


def _wallclock_input(fmt: str, spec: str, extra: list[str] | None = None) -> list[str]:
    # FFmpeg 9.1 refuses -thread_queue_size in front of an input; pass it only where it is still a demuxer option.
    queue = ["-thread_queue_size", "1024"] if media.has_input_thread_queue_size() else []
    return ["-use_wallclock_as_timestamps", "1", *queue, *(extra or []), "-f", fmt, "-i", spec]


class WindowsCapture(Capture):
    _unlisted = (None, 0, 0.0)                # a default microphone DirectShow lacks: (name, misses, last look)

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

        monitor, output, monitor_source = cap.get("monitor"), None, None
        if backend == "ddagrab":
            monitor, output, monitor_source = resolve_monitor(cap.get("monitor"))
        elif str(cap.get("monitor")).strip().lower() == "cursor":
            monitor = 0  # gdigrab records the whole desktop (or a window or region); the pointer's screen is in it
        if backend == "ddagrab":
            spec = (f"ddagrab=output_idx={monitor}:framerate={fps}:"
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
        mic, mic_source, mic_warning = windows_audio.choose(aud.get("mic_device"), devices)
        if not mic:
            raise RuntimeError("No microphone found. Plug one in, or set talk.audio.mic_device.")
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
        settings = {"backend": backend, "monitor": monitor, "window_title": cap.get("window_title"),
                    "region": region, "fps": fps, "draw_mouse": bool(cap.get("draw_mouse", True)),
                    "encoder": encoder, "quality": int(q), "mic_device": mic, "mic_track": 0,
                    "mic_setting": aud.get("mic_device"), "mic_source": mic_source,
                    "system_device": system, "system_track": 1 if system else None, "container": "mkv",
                    "clock": "wallclock, -copyts", "ffmpeg_t0_unix": round(t0, 3)}
        if monitor_source:
            settings["monitor_source"] = monitor_source
        if str(cap.get("monitor")).strip().lower() == "cursor":
            settings["monitor_setting"] = "cursor"
        if mic_warning:
            settings["mic_warning"] = mic_warning
        if output:
            settings["monitor_rect"] = output["rect"]
            settings["monitor_device"] = output["device"]
        return args, settings

    def list_devices(self) -> dict[str, list[str]]:
        return media.list_dshow_devices()

    def doctor_checks(self, cfg: dict) -> dict:
        def fail(msg):
            raise RuntimeError(msg)

        mic = cfg["audio"].get("mic_device")

        def microphone():
            devices = media.list_dshow_devices()["audio"]
            chosen, source, warning = windows_audio.choose(mic, devices)
            if not chosen:
                return fail("none found")
            if warning:
                return fail(f"{warning} Available: {devices}")
            return {"windows-default": f"Windows default device: {chosen} (followed while recording)",
                    "named": chosen,
                    "first-listed": f"would use the first device: {chosen}"}[source]

        return {
            "ddagrab screen capture": lambda: media.has_filter("ddagrab") or fail("ffmpeg lacks ddagrab; gdigrab is used"),
            "h264_nvenc encoder": lambda: media.has_encoder("h264_nvenc") or fail("not available; libx264 (CPU) is used"),
            "microphone": microphone,
        }

    def followed_mic(self, settings: dict) -> str | None:
        if str(settings.get("mic_setting") or "").strip().lower() != windows_audio.DEFAULT:
            return None
        name = windows_audio.default_capture_name()
        current = settings.get("mic_device")
        if not name or (current and windows_audio.match(name, [current])):
            return None
        # Listing the devices starts ffmpeg: a default that DirectShow still lacks after a few looks (a new device can
        # take a moment to appear) is looked up only now and then, not on every poll.
        missed, misses, looked = self._unlisted
        if name == missed and misses >= MIC_LOOKS and time.monotonic() - looked < MIC_RECHECK_S:
            return None
        found = windows_audio.match(name, media.list_dshow_devices()["audio"])
        self._unlisted = (None, 0, 0.0) if found else (name, misses + 1 if name == missed else 1, time.monotonic())
        return found if found and found != settings.get("mic_device") else None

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

    def start_input_log(self, cfg: dict, session: Path, t0: float):
        from .. import input_track
        from . import windows_input

        capture = cfg["capture"]
        policy = capture.get("log_keys", "game")
        # Accept the YAML 1.1 boolean representation of unquoted "off". Unknown values fail closed.
        policy = policy if policy in input_track.POLICIES else "off"
        meta = {"key_policy": policy, "devices": []}
        if not capture.get("log_input", True):
            return {**meta, "enabled": False, "reason": "capture.log_input is off"}, None
        try:
            logger = windows_input.Logger(session / input_track.FILE, t0, policy, capture.get("window_title"))
        except Exception as exc:
            return {**meta, "enabled": False, "error": f"{type(exc).__name__}: {exc}"}, None
        return {**meta, "file": input_track.FILE, "columns": input_track.HEADER,
                "t": input_track.AFTER_FFMPEG_START, "rate_hz": windows_input.RATE_HZ,
                "xinput_available": logger.xinput_available}, logger

    def start_marker(self, cfg: dict, session: Path, settings: dict, t0: float, live):
        """Start the hold-to-draw marker. Never fails the recording: problems are noted in session.json."""
        from .. import annotations, config, hotkeys, mouse
        from . import windows_draw
        if not cfg.get("draw_hotkey"):
            return {"enabled": False, "reason": "draw_hotkey is null"}, None
        try:
            recording = config.hotkey_bindings(cfg)
            key, problem = config.draw_binding(cfg, recording, config.pause_binding(cfg, recording)[0])
            if key:
                geo = mouse.capture_geometry(settings)
                marker = windows_draw.Marker(session / annotations.FILE, t0, key, geo, live)
                problem = marker.error
                if problem:
                    marker.stop()
        except Exception as exc:
            problem = f"{type(exc).__name__}: {exc}"
        if problem:
            hotkeys.log(cfg, f"hold-to-draw is off for {session.name}: {problem}")
            return {"enabled": False, "error": problem}, None
        meta = {"file": annotations.FILE, "hotkey": key, "coords": "video pixels, as mouse.csv", "t": annotations.CLOCK,
                "origin": geo["origin"], "count": 0}
        if settings.get("window_title"):
            meta["warning"] = ("capture.window_title records that window alone, so the marks are not in the video; "
                               "use capture.region to record them.")
        return meta, marker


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
