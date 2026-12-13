"""Cursor log: where the mouse was and which buttons were held, on the recording's own timeline.

Recording (Windows only; skipped quietly elsewhere): the recorder host makes itself per-monitor DPI aware, works
out the captured area's top-left on the virtual desktop (`capture_geometry`) and runs a `Logger` thread that polls
GetCursorPos / GetAsyncKeyState at about 60 Hz. It writes a `mouse.csv` row only when the position or the buttons
change, so an idle mouse costs nothing, and flushes every second, so a crash keeps what was logged. While the
recording is paused the logger stops polling altogether, so no position or click from a pause is ever read.

mouse.csv: `t,x,y,buttons`. `t` is seconds since the host's ffmpeg t0 (wall clock). ffmpeg writes wallclock - t0
as its timestamps (-copyts -output_ts_offset -t0), but the file timeline that transcript.md and `afkmode talk frames` use
counts from the file's first packet, `recording.timeline.file_start` seconds after t0. Lookups therefore subtract
file_start, so a time read from the transcript means the same moment here. `x,y` are video pixels: the cursor
minus the capture origin. `buttons` is a bitmask: 1 left, 2 right, 4 middle (physical buttons).
"""

from __future__ import annotations

import bisect
import os
import threading
import time
from pathlib import Path

from . import sessions

FILE = "mouse.csv"
HEADER = "t,x,y,buttons"
RATE_HZ = 60
BUTTONS = ((1, "left"), (2, "right"), (4, "middle"))
_VK = ((0x01, 1), (0x02, 2), (0x04, 4))          # VK_LBUTTON, VK_RBUTTON, VK_MBUTTON -> bit


class NoMouseLog(FileNotFoundError):
    """The session has no mouse.csv (imported video, older session, or logging turned off)."""


# --- recording side (Windows) ---------------------------------------------------------------------------

def make_process_dpi_aware() -> str:
    """Per-monitor DPI awareness, so GetCursorPos and monitor rects are physical pixels like the captured video.
    Returns the awareness actually in effect: per-monitor, system, unaware or unsupported."""
    if os.name != "nt":
        return "unsupported"
    try:
        return _set_dpi_awareness()
    except Exception as exc:                     # never block a recording over this
        return f"unknown ({type(exc).__name__})"


def _set_dpi_awareness() -> str:
    import ctypes
    user32 = ctypes.windll.user32
    try:
        user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4))   # PER_MONITOR_AWARE_V2
    except AttributeError:
        pass
    try:
        ctypes.windll.shcore.SetProcessDpiAwareness(2)              # fallback; harmless if already set
    except (AttributeError, OSError):
        pass
    try:
        user32.GetThreadDpiAwarenessContext.restype = ctypes.c_void_p
        user32.GetAwarenessFromDpiAwarenessContext.argtypes = [ctypes.c_void_p]
        level = user32.GetAwarenessFromDpiAwarenessContext(user32.GetThreadDpiAwarenessContext())
        return {0: "unaware", 1: "system", 2: "per-monitor"}.get(level, f"unknown ({level})")
    except AttributeError:
        return "per-monitor" if user32.IsProcessDPIAware() else "unaware"


def monitors() -> list[dict]:
    """Monitors in EnumDisplayMonitors order: device name, [x, y, w, h] on the virtual desktop, primary flag."""
    if os.name != "nt":
        return []
    import ctypes
    from ctypes import wintypes

    class MONITORINFOEXW(ctypes.Structure):
        _fields_ = [("cbSize", wintypes.DWORD), ("rcMonitor", wintypes.RECT), ("rcWork", wintypes.RECT),
                    ("dwFlags", wintypes.DWORD), ("szDevice", wintypes.WCHAR * 32)]

    user32 = ctypes.windll.user32
    user32.GetMonitorInfoW.argtypes = [wintypes.HMONITOR, ctypes.POINTER(MONITORINFOEXW)]
    proc_type = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HMONITOR, wintypes.HDC, ctypes.POINTER(wintypes.RECT),
                                   wintypes.LPARAM)
    found: list[dict] = []

    def callback(hmon, _hdc, _rect, _data):
        info = MONITORINFOEXW()
        info.cbSize = ctypes.sizeof(info)
        if user32.GetMonitorInfoW(hmon, ctypes.byref(info)):
            r = info.rcMonitor
            found.append({"device": info.szDevice, "rect": [r.left, r.top, r.right - r.left, r.bottom - r.top],
                          "primary": bool(info.dwFlags & 1)})
        return True

    cb = proc_type(callback)
    user32.EnumDisplayMonitors(None, None, cb, 0)
    return found


def _virtual_screen() -> list[int]:
    import ctypes
    m = ctypes.windll.user32.GetSystemMetrics
    return [m(76), m(77), m(78), m(79)]          # SM_X/YVIRTUALSCREEN, SM_CX/CYVIRTUALSCREEN


def _window_client(title: str) -> list[int] | None:
    import ctypes
    from ctypes import wintypes
    user32 = ctypes.windll.user32
    user32.FindWindowW.restype = wintypes.HWND
    hwnd = user32.FindWindowW(None, title)
    if not hwnd:
        return None
    rect, pt = wintypes.RECT(), wintypes.POINT(0, 0)
    user32.GetClientRect(wintypes.HWND(hwnd), ctypes.byref(rect))
    user32.ClientToScreen(wintypes.HWND(hwnd), ctypes.byref(pt))
    return [pt.x, pt.y, rect.right - rect.left, rect.bottom - rect.top]


def capture_geometry(settings: dict) -> dict:
    """Top-left of the captured area on the virtual desktop (physical pixels), and how it was worked out.
    Raw monitor rects are kept so a wrong guess can be re-mapped later."""
    mons = monitors()
    region = settings.get("region")
    vs = _virtual_screen()
    size = None
    if settings.get("backend") == "ddagrab":
        idx = int(settings.get("monitor") or 0)
        ordered = [m for m in mons if m["primary"]] + [m for m in mons if not m["primary"]]
        if settings.get("monitor_rect"):
            rect = list(settings["monitor_rect"])
            mon = {"device": settings.get("monitor_device"), "rect": rect}
            source = f"ddagrab output_idx={idx}: DXGI output desktop coordinates"
            if settings.get("monitor_source"):
                source += f" ({settings['monitor_source']})"
        elif idx == 0 and ordered and ordered[0]["primary"]:
            mon, source = ordered[0], ("ddagrab output_idx=0 taken as the primary monitor (assumes DXGI output 0 "
                                       "is the primary display)")
        elif 0 <= idx < len(ordered):
            mon, source = ordered[idx], (f"ddagrab output_idx={idx} taken as monitor {idx} in EnumDisplayMonitors "
                                         "order with the primary first (assumes this matches DXGI output order, "
                                         "which Windows does not guarantee)")
        else:
            mon, source = None, f"ddagrab output_idx={idx}: no such monitor found; origin unknown, (0, 0) used"
        ox, oy = (mon["rect"][0], mon["rect"][1]) if mon else (0, 0)
        size = mon["rect"][2:] if mon else None
        if region:
            ox, oy = ox + int(region[0]), oy + int(region[1])
            size = [int(region[2]), int(region[3])]
            source += ", plus the ddagrab region offset"
        result = {"monitor_device": mon["device"] if mon else None}
    elif settings.get("window_title"):
        client = _window_client(settings["window_title"])
        if client:
            ox, oy, size = client[0], client[1], client[2:]
            source = ("gdigrab window: its client area at recording start; moving the window later shifts the "
                      "mapping")
        else:
            ox, oy, source = 0, 0, "gdigrab window not found at recording start; origin unknown, (0, 0) used"
        result = {}
    elif region:
        ox, oy, size = int(region[0]), int(region[1]), [int(region[2]), int(region[3])]
        source = "gdigrab region offset (virtual-desktop coordinates)"
        result = {}
    else:
        ox, oy, size = vs[0], vs[1], vs[2:]
        source = "gdigrab desktop: the virtual screen's top-left"
        result = {}
    result.update({"origin": [ox, oy], "origin_source": source, "capture_size": size, "monitors": mons,
                   "virtual_screen": vs})
    return result


class Logger:
    """Polls the cursor in a daemon thread and appends changed samples to mouse.csv."""

    def __init__(self, path: Path, t0: float, origin: tuple[int, int] | list[int], rate_hz: int = RATE_HZ):
        self.path, self.t0, self.origin, self.period = Path(path), t0, tuple(origin), 1.0 / rate_hz
        self.rows = 0
        self.polls = 0
        self.error: str | None = None
        self._stop = threading.Event()
        self._active = threading.Event()
        self._active.set()
        self._sampling = threading.Lock()
        self._thread: threading.Thread | None = None

    def start(self) -> bool:
        if os.name != "nt":
            return False
        self._fh = open(self.path, "w", encoding="ascii", newline="\n")
        self._fh.write(HEADER + "\n")
        self._fh.flush()
        self._thread = threading.Thread(target=self._run, name="afkmode-talk-mouse", daemon=True)
        self._thread.start()
        return True

    def _run(self) -> None:
        import ctypes
        from ctypes import wintypes
        user32 = ctypes.windll.user32
        user32.GetAsyncKeyState.restype = ctypes.c_short
        pt = wintypes.POINT()
        ox, oy = self.origin
        last = None
        next_poll = last_flush = time.perf_counter()
        try:
            while not self._stop.is_set():
                if not self._active.is_set():                # paused: read nothing until resumed
                    self._active.wait(0.25)
                    last, next_poll = None, time.perf_counter()  # log the position again on resume
                    continue
                with self._sampling:
                    if self._active.is_set() and user32.GetCursorPos(ctypes.byref(pt)):  # fails on the secure desktop
                        self.polls += 1
                        buttons = 0
                        for vk, bit in _VK:
                            if user32.GetAsyncKeyState(vk) < 0:  # high bit: held now
                                buttons |= bit
                        sample = (pt.x - ox, pt.y - oy, buttons)
                        if sample != last:
                            self._fh.write(f"{time.time() - self.t0:.3f},{sample[0]},{sample[1]},{buttons}\n")
                            self.rows += 1
                            last = sample
                now = time.perf_counter()
                if now - last_flush >= 1.0:
                    self._fh.flush()
                    last_flush = now
                next_poll += self.period
                delay = next_poll - time.perf_counter()
                if delay > 0:
                    time.sleep(delay)
                else:
                    next_poll = time.perf_counter()     # fell behind (sleep, heavy load): resynchronise
        except Exception as exc:                        # never take the recording down with the logger
            self.error = f"{type(exc).__name__}: {exc}"
        finally:
            try:
                self._fh.flush()
            except Exception:
                pass

    def pause(self) -> None:
        """Stop sampling; returns once no sample is being taken, so nothing after this call is logged."""
        self._active.clear()
        with self._sampling:
            pass
        try:
            self._fh.flush()
        except Exception:
            pass

    def resume(self) -> None:
        self._active.set()

    def stop(self) -> dict:
        if self._thread:
            self._stop.set()
            self._thread.join(timeout=2)
            self._fh.close()
        stats = {"rows": self.rows, "polls": self.polls}
        if self.error:
            stats["error"] = self.error
        return stats


# --- lookup side ------------------------------------------------------------------------------------------

def read_csv(path: Path) -> list[tuple[float, int, int, int]]:
    """Rows as (t, x, y, buttons). Malformed lines (a crash can cut the last one) are skipped."""
    rows = []
    with open(path, encoding="ascii", errors="replace") as fh:
        for line in fh:
            parts = line.strip().split(",")
            if len(parts) != 4:
                continue
            try:
                rows.append((float(parts[0]), int(parts[1]), int(parts[2]), int(parts[3])))
            except ValueError:
                continue                                # the header, or a cut line
    rows.sort(key=lambda r: r[0])
    return rows


def parse_crop(crop: str | None) -> tuple[int, int, int, int] | None:
    """ffmpeg's W:H:X:Y, integers only."""
    if not crop:
        return None
    try:
        w, h, x, y = (int(float(v)) for v in crop.split(":"))
    except ValueError:
        raise ValueError(f"--crop must be W:H:X:Y in whole pixels to map the cursor, not {crop!r}") from None
    return w, h, x, y


def button_names(mask: int) -> list[str]:
    return [name for bit, name in BUTTONS if mask & bit]


class Track:
    """Mouse samples on the file timeline (log t minus offset), with optional crop conversion."""

    def __init__(self, rows: list[tuple[float, int, int, int]], offset: float = 0.0,
                 frame_size: tuple[int, int] | None = None, crop: str | None = None):
        self.rows = [(round(t - offset, 3), x, y, b) for t, x, y, b in rows]
        self.times = [r[0] for r in self.rows]
        self.offset = offset
        self.crop = parse_crop(crop)
        self.frame = (self.crop[0], self.crop[1]) if self.crop else (tuple(frame_size) if frame_size else None)
        self._clicks = self._find_clicks()

    def point(self, x: int, y: int) -> dict:
        if self.crop:
            x, y = x - self.crop[2], y - self.crop[3]
        out = {"x": x, "y": y}
        if self.frame:
            out["in_frame"] = 0 <= x < self.frame[0] and 0 <= y < self.frame[1]
        return out

    def _find_clicks(self) -> list[dict]:
        clicks, open_, prev = [], {}, 0
        for t, x, y, b in self.rows:
            for bit, name in BUTTONS:
                if b & bit and not prev & bit:
                    open_[bit] = {"t": t, "button": name, "_xy": (x, y), "_up": None}
                    clicks.append(open_[bit])
                elif prev & bit and not b & bit and bit in open_:
                    open_.pop(bit)["_up"] = (t, x, y)
            prev = b
        return clicks

    def _click_out(self, c: dict, ref: float | None = None) -> dict:
        out = {"t": c["t"], "button": c["button"], **self.point(*c["_xy"])}
        if ref is not None:
            out["dt"] = round(c["t"] - ref, 3)
        if c["_up"]:
            ut, ux, uy = c["_up"]
            out["held_s"] = round(ut - c["t"], 3)
            if abs(ux - c["_xy"][0]) > 3 or abs(uy - c["_xy"][1]) > 3:
                up = self.point(ux, uy)
                out["drag_to"] = [up["x"], up["y"]]
        else:
            out["held_s"] = None                         # still held when the log ended
        return out

    def at(self, t: float) -> dict:
        """The last sample at or before t: the cursor had not moved since then."""
        i = bisect.bisect_right(self.times, t + 1e-9) - 1
        if i < 0:
            return {"t": round(t, 3), "x": None, "y": None, "buttons": [],
                    "note": "before the first mouse sample" if self.rows else "the mouse log is empty"}
        st, x, y, b = self.rows[i]
        return {"t": round(t, 3), "sample_t": st, **self.point(x, y), "buttons": button_names(b)}

    def clicks(self, start: float, end: float, ref: float | None = None) -> list[dict]:
        return [self._click_out(c, ref) for c in self._clicks if start - 1e-9 <= c["t"] <= end + 1e-9]

    def samples(self, start: float, end: float, every: float = 0.25) -> list[dict]:
        """The position at `start`, then logged samples at least `every` s apart (button changes always kept)."""
        out, kept_t, kept_b = [], None, None
        first = self.at(start)
        if first.get("x") is not None:
            out.append({k: first[k] for k in ("t", "x", "y", "in_frame", "buttons") if k in first})
            kept_t, kept_b = start, first["buttons"]
        lo = bisect.bisect_right(self.times, start + 1e-9)
        hi = bisect.bisect_right(self.times, end + 1e-9)
        for t, x, y, b in self.rows[lo:hi]:
            names = button_names(b)
            if kept_t is None or t - kept_t >= every - 1e-9 or names != kept_b:
                out.append({"t": t, **self.point(x, y), "buttons": names})
                kept_t, kept_b = t, names
        if hi > lo and out and out[-1]["t"] != self.rows[hi - 1][0]:
            t, x, y, b = self.rows[hi - 1]
            out.append({"t": t, **self.point(x, y), "buttons": button_names(b)})
        return out


def _file_start(session: Path, rec_meta: dict) -> tuple[float, str]:
    tl = rec_meta.get("timeline") or {}
    if tl.get("file_start") is not None:
        return float(tl["file_start"]), "session.json recording.timeline.file_start"
    rec = sessions.recording_file(session)
    if rec:
        from . import media
        try:
            return float(media.timeline(rec)["file_start"]), "probed from the recording"
        except Exception:
            pass
    return 0.0, "unknown (no timeline): log times used unchanged"


def load(session: Path, crop: str | None = None) -> tuple[Track, dict]:
    meta = sessions.read_json(session / "session.json", {}) or {}
    rec_meta = meta.get("recording") or {}
    mouse_meta = rec_meta.get("mouse") or {}
    path = session / (mouse_meta.get("file") or FILE)
    if not path.exists():
        why = mouse_meta.get("error") or mouse_meta.get("reason")
        raise NoMouseLog(f"No mouse log in {session.name}: {FILE} is written only by Point and Talk's own recorder "
                         "on Windows with capture.log_mouse on (or imported from a web recorder bundle), so imported videos and sessions recorded before "
                         "the cursor log existed have none." + (f" ({why})" if why else ""))
    offset, offset_source = _file_start(session, rec_meta)
    video = ((rec_meta.get("timeline") or {}).get("video") or [{}])[0]
    size = (video["width"], video["height"]) if video.get("width") and video.get("height") else None
    track = Track(read_csv(path), offset=offset, frame_size=size, crop=crop)
    info = {"session": session.name, "file": str(path),
            "time_base": "seconds on the recording file's timeline, as in transcript.md and afkmode talk frames",
            "log_offset_s": round(offset, 3), "log_offset_source": offset_source,
            "coords": f"crop {crop} pixels" if crop else "video pixels", "video_size": list(size) if size else None,
            "origin": mouse_meta.get("origin"), "origin_source": mouse_meta.get("origin_source")}
    if mouse_meta.get("warning"):
        info["warning"] = mouse_meta["warning"]
    return track, info


def query(session: Path, times: list[float] | None = None, window: float = 3.0, start: float | None = None,
          end: float | None = None, every: float = 0.25, crop: str | None = None) -> dict:
    track, info = load(session, crop)
    out = dict(info)
    if times:
        out["at"] = [dict(track.at(t), clicks=track.clicks(t - window, t + window, ref=t)) for t in times]
        out["click_window_s"] = window
    if start is not None and end is not None:
        lo, hi = min(start, end), max(start, end)
        out["range"] = {"from": round(lo, 3), "to": round(hi, 3), "every_s": every,
                        "samples": track.samples(lo, hi, every), "clicks": track.clicks(lo, hi)}
    return out


def draw_ring(image_path: Path, x: float, y: float, held: bool, radius: int = 18) -> None:
    """A two-tone ring (dark outside, yellow, or red while a button is held) centred on the cursor hotspot."""
    from PIL import Image, ImageDraw
    with Image.open(image_path) as im:
        im = im.convert("RGB")
    draw = ImageDraw.Draw(im)
    colour = (255, 40, 40) if held else (255, 220, 0)
    width = max(2, radius // 6)
    for r, c, w in ((radius + width, (0, 0, 0), width + 2), (radius, colour, width)):
        draw.ellipse([x - r, y - r, x + r, y + r], outline=c, width=w)
    im.save(image_path)
