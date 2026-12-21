"""Hold-to-draw red marker on Windows: while the draw hotkey is held, the mouse draws on the screen, not in the game.

Everything runs on one thread of the recorder host, in plain Win32:

- The key is a ``RegisterHotKey`` hotkey, registered only while the recording is live, so it works as usual when idle
  or paused and a key another program owns is reported instead of taken over. Key-up is read from the key state every
  few milliseconds.
- Two topmost windows cover the recorded screen. The *catcher* is all but invisible (alpha 1 of 255) and takes the
  focus and every mouse event. The *ink* window above it shows the strokes and a thin red frame; clicks pass through it
  to the catcher. Neither is excluded from capture, so the strokes are part of the video (the status badge stays out).

There is deliberately no global mouse or keyboard hook. The game stops receiving the mouse, raw input included, because
it is neither under the pointer nor in the foreground, and Windows undoes both by itself if this process dies. The
previous foreground window gets the focus back when the drawing ends.
"""

from __future__ import annotations

import ctypes
import threading
import time
from ctypes import wintypes
from pathlib import Path

from .. import annotations
from .. import hotkeys as hk

HOLD_S = 0.3             # the finished drawing stays this long after key-up, so the video has crisp frames of it
POLL_MS = 10             # key-up latency while drawing
HOTKEY_ID = 1

RED, WHITE, BLACK = 0x2020FF, 0xFFFFFF, 0x101010       # COLORREF is 0xBBGGRR
KEY_COLOUR = 0x030201    # ink pixels of this colour are transparent

VK_LBUTTON, VK_RBUTTON, VK_MBUTTON, VK_ESCAPE, VK_Z = 0x01, 0x02, 0x04, 0x1B, 0x5A
MOD_NOREPEAT = 0x4000
MOD_KEYS = ((hk.MOD_ALT, (0x12,)), (hk.MOD_CONTROL, (0x11,)), (hk.MOD_SHIFT, (0x10,)), (hk.MOD_WIN, (0x5B, 0x5C)))

WM_PAINT, WM_CLOSE, WM_ERASEBKGND = 0x000F, 0x0010, 0x0014
WM_KEYDOWN, WM_SYSKEYDOWN, WM_HOTKEY = 0x0100, 0x0104, 0x0312
KEY_MESSAGES = range(0x0100, 0x0109 + 1)
WM_MOUSEMOVE, WM_LBUTTONDOWN, WM_LBUTTONUP, WM_RBUTTONDOWN, WM_LBUTTONDBLCLK = 0x0200, 0x0201, 0x0202, 0x0204, 0x0203
WM_CAPTURECHANGED = 0x0215
MK_LBUTTON = 0x1

WS_POPUP = 0x80000000
WS_EX_TOPMOST, WS_EX_TRANSPARENT, WS_EX_TOOLWINDOW, WS_EX_LAYERED, WS_EX_NOACTIVATE = (
    0x8, 0x20, 0x80, 0x80000, 0x08000000)
LWA_COLORKEY, LWA_ALPHA = 1, 2
HWND_TOPMOST = -1
SWP_NOACTIVATE, SWP_SHOWWINDOW = 0x10, 0x40
IDC_CROSS = 32515
PS_GEOMETRIC = 0x10000   # with solid style, round caps and round joins, which are all 0
SRCCOPY = 0x00CC0020
RDW_INVALIDATE, RDW_UPDATENOW = 0x1, 0x100
MWMO_INPUTAVAILABLE, QS_ALLINPUT = 0x4, 0x04FF

LRESULT = ctypes.c_ssize_t
WNDPROC = ctypes.WINFUNCTYPE(LRESULT, wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM)


class _WNDCLASS(ctypes.Structure):
    _fields_ = [("style", wintypes.UINT), ("lpfnWndProc", WNDPROC), ("cbClsExtra", ctypes.c_int),
                ("cbWndExtra", ctypes.c_int), ("hInstance", wintypes.HINSTANCE), ("hIcon", wintypes.HICON),
                ("hCursor", wintypes.HANDLE), ("hbrBackground", wintypes.HBRUSH), ("lpszMenuName", wintypes.LPCWSTR),
                ("lpszClassName", wintypes.LPCWSTR)]


class _PAINTSTRUCT(ctypes.Structure):
    _fields_ = [("hdc", wintypes.HDC), ("fErase", wintypes.BOOL), ("rcPaint", wintypes.RECT),
                ("fRestore", wintypes.BOOL), ("fIncUpdate", wintypes.BOOL), ("rgbReserved", ctypes.c_byte * 32)]


class _LOGBRUSH(ctypes.Structure):
    _fields_ = [("lbStyle", wintypes.UINT), ("lbColor", wintypes.COLORREF), ("lbHatch", ctypes.c_size_t)]


def _api():
    """Private DLL handles, so these prototypes never clash with other modules' ``ctypes.windll`` ones."""
    H, I, U, D, B = wintypes.HANDLE, ctypes.c_int, wintypes.UINT, wintypes.DWORD, wintypes.BOOL
    P, rect = ctypes.c_void_p, ctypes.POINTER(wintypes.RECT)
    u, g, k = (ctypes.WinDLL(n, use_last_error=True) for n in ("user32", "gdi32", "kernel32"))
    for dll, name, result, args in (
        (k, "GetModuleHandleW", H, [wintypes.LPCWSTR]),
        (k, "CreateEventW", H, [P, B, B, wintypes.LPCWSTR]),
        (k, "SetEvent", B, [H]),
        (k, "CloseHandle", B, [H]),
        (u, "RegisterClassW", wintypes.ATOM, [ctypes.POINTER(_WNDCLASS)]),
        (u, "UnregisterClassW", B, [wintypes.LPCWSTR, H]),
        (u, "CreateWindowExW", H, [D, wintypes.LPCWSTR, wintypes.LPCWSTR, D, I, I, I, I, H, H, H, P]),
        (u, "DestroyWindow", B, [H]),
        (u, "DefWindowProcW", LRESULT, [H, U, wintypes.WPARAM, wintypes.LPARAM]),
        (u, "SetLayeredWindowAttributes", B, [H, wintypes.COLORREF, wintypes.BYTE, D]),
        (u, "SetWindowPos", B, [H, H, I, I, I, I, U]),
        (u, "ShowWindow", B, [H, I]),
        (u, "IsWindow", B, [H]),
        (u, "GetForegroundWindow", H, []),
        (u, "SetForegroundWindow", B, [H]),
        (u, "SetCapture", H, [H]),
        (u, "ReleaseCapture", B, []),
        (u, "LoadCursorW", H, [H, P]),
        (u, "RegisterHotKey", B, [H, I, U, U]),
        (u, "UnregisterHotKey", B, [H, I]),
        (u, "GetAsyncKeyState", ctypes.c_short, [I]),
        (u, "InvalidateRect", B, [H, rect, B]),
        (u, "RedrawWindow", B, [H, rect, H, U]),
        (u, "BeginPaint", H, [H, ctypes.POINTER(_PAINTSTRUCT)]),
        (u, "EndPaint", B, [H, ctypes.POINTER(_PAINTSTRUCT)]),
        (u, "FillRect", I, [H, rect, H]),
        (u, "PeekMessageW", B, [ctypes.POINTER(wintypes.MSG), H, U, U, U]),
        (u, "DispatchMessageW", LRESULT, [ctypes.POINTER(wintypes.MSG)]),
        (u, "MsgWaitForMultipleObjectsEx", D, [D, ctypes.POINTER(H), D, D, D]),
        (g, "CreateCompatibleDC", H, [H]),
        (g, "CreateCompatibleBitmap", H, [H, I, I]),
        (g, "SelectObject", H, [H, H]),
        (g, "DeleteObject", B, [H]),
        (g, "DeleteDC", B, [H]),
        (g, "SetViewportOrgEx", B, [H, I, I, P]),
        (g, "BitBlt", B, [H, I, I, I, I, H, I, I, D]),
        (g, "CreateSolidBrush", H, [wintypes.COLORREF]),
        (g, "ExtCreatePen", H, [D, D, ctypes.POINTER(_LOGBRUSH), D, P]),
        (g, "Polyline", B, [H, ctypes.POINTER(wintypes.POINT), I]),
    ):
        fn = getattr(dll, name)
        fn.restype, fn.argtypes = result, args
    return u, g, k


def canvas_rect(geometry: dict) -> tuple[list[int], int]:
    """The desktop rect [x, y, w, h] of every monitor the capture touches, and the height of the smallest of them
    (the marker's width follows it). The whole monitor is covered even when only a part of it is recorded, so no
    click reaches the game next to that part."""
    ox, oy = geometry["origin"]
    rects = [m["rect"] for m in geometry["monitors"]] or [geometry["virtual_screen"]]
    w, h = geometry.get("capture_size") or (1, 1)
    touched = [r for r in rects if ox < r[0] + r[2] and r[0] < ox + w and oy < r[1] + r[3] and r[1] < oy + h] or rects
    x0, y0 = min(r[0] for r in touched), min(r[1] for r in touched)
    x1, y1 = max(r[0] + r[2] for r in touched), max(r[1] + r[3] for r in touched)
    return [x0, y0, x1 - x0, y1 - y0], min(r[3] for r in touched)


class Marker:
    """Runs draw mode for one recording. ``pause``, ``resume`` and ``stop`` are called by the recorder."""

    def __init__(self, path: Path, t0: float, hotkey: str, geometry: dict, live):
        self.path, self.t0, self.hotkey, self.live = path, t0, hotkey, live
        self.mods, self.vk = hk.parse_hotkey(hotkey, bare=True)
        self.origin, self.capture_size = geometry["origin"], geometry.get("capture_size")
        self.canvas, screen_h = canvas_rect(geometry)
        self.unit = max(1, round(screen_h / 540))        # 2 on a 1080p screen: a 6 px red line in a 10 px outline
        self.error: str | None = None
        self.count = 0
        self._state = "idle"                             # idle -> drawing -> holding -> idle
        self._strokes: list[list[tuple[int, int]]] = []
        self._pen_down = False
        self._start = self._hide_at = 0.0
        self._previous = None                            # the window to give the focus back to
        self._focused = False
        self._fault: BaseException | None = None         # raised inside the window procedure
        self._wanted, self._registered, self._refused, self._quit = True, False, False, False
        self._ready, self._quiet = threading.Event(), threading.Event()
        self._u, self._g, self._k = _api()
        self._wake = self._k.CreateEventW(None, False, False, None)
        self._thread = threading.Thread(target=self._run, name="afkmode-talk-draw", daemon=True)
        self._thread.start()
        self._ready.wait(5)

    # --- called by the recorder ---------------------------------------------------------------------------

    def pause(self) -> None:
        """End any drawing now and give the key back; returns once that is done."""
        self._quiet.clear()
        self._wanted = False
        self._k.SetEvent(self._wake)
        if self._thread.is_alive():
            self._quiet.wait(2)

    def resume(self) -> None:
        self._wanted = True
        self._k.SetEvent(self._wake)

    def stop(self) -> dict:
        self._quit = True
        self._k.SetEvent(self._wake)
        self._thread.join(timeout=3)
        if not self._thread.is_alive():
            self._k.CloseHandle(self._wake)
        return {"count": self.count, **({"error": self.error} if self.error else {})}

    # --- the thread -----------------------------------------------------------------------------------------

    def _run(self) -> None:
        try:
            try:
                self._open()
                self._sync()
                self._ready.set()
                self._loop()
            finally:
                self._close()
        except Exception as exc:                         # never take the recording down with the marker
            self.error = f"{type(exc).__name__}: {exc}"
        finally:
            self.live.set(pause_requested=False, drawing=False)
            self._ready.set()
            self._quiet.set()

    def _open(self) -> None:
        u, g = self._u, self._g
        try:                                             # physical pixels whatever the host's own awareness is
            u.SetThreadDpiAwarenessContext.restype = ctypes.c_void_p
            u.SetThreadDpiAwarenessContext.argtypes = [ctypes.c_void_p]
            u.SetThreadDpiAwarenessContext(ctypes.c_void_p(-4))
        except AttributeError:
            pass
        self._proc = WNDPROC(self._window_proc)          # kept alive as long as the windows are
        self._catcher = self._ink = None
        self._instance = self._k.GetModuleHandleW(None)
        self._class = f"AfkmodeTalkDraw{id(self):x}"
        self._brushes = {c: g.CreateSolidBrush(c) for c in (KEY_COLOUR, RED, BLACK)}
        # Widest first: a dark edge, a light edge inside it, then the red line, readable on any background.
        self._pens = [g.ExtCreatePen(PS_GEOMETRIC, w * self.unit, ctypes.byref(_LOGBRUSH(0, c, 0)), 0, None)
                      for w, c in ((5, BLACK), (4, WHITE), (3, RED))]
        cls = _WNDCLASS(lpfnWndProc=self._proc, hInstance=self._instance, lpszClassName=self._class,
                        hCursor=u.LoadCursorW(None, IDC_CROSS), hbrBackground=self._brushes[BLACK])
        if not u.RegisterClassW(ctypes.byref(cls)):
            raise ctypes.WinError(ctypes.get_last_error())

        def window(style, owner):
            hwnd = u.CreateWindowExW(style | WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_TOOLWINDOW, self._class,
                                     "Point and Talk marker", WS_POPUP, *self.canvas, owner, None, self._instance, None)
            if not hwnd:
                raise ctypes.WinError(ctypes.get_last_error())
            return hwnd
        self._catcher = window(0, None)
        self._ink = window(WS_EX_TRANSPARENT | WS_EX_NOACTIVATE, self._catcher)      # owned: always above it
        u.SetLayeredWindowAttributes(self._catcher, 0, 1, LWA_ALPHA)
        u.SetLayeredWindowAttributes(self._ink, KEY_COLOUR, 0, LWA_COLORKEY)

    def _close(self) -> None:
        self._end(hold=False)
        self._register(False)
        for hwnd in (self._ink, self._catcher):
            if hwnd:
                self._u.DestroyWindow(hwnd)
        self._u.UnregisterClassW(self._class, self._instance)
        for handle in (*self._pens, *self._brushes.values()):
            self._g.DeleteObject(handle)

    def _loop(self) -> None:
        msg, handles = wintypes.MSG(), (wintypes.HANDLE * 1)(self._wake)
        while not self._quit:
            timeout = POLL_MS if self._state != "idle" else 50 if self.live.dirty else 1000
            self._u.MsgWaitForMultipleObjectsEx(1, handles, timeout, QS_ALLINPUT, MWMO_INPUTAVAILABLE)
            for _ in range(20):                          # bounded, so a fast mouse cannot delay noticing key-up
                if not self._u.PeekMessageW(ctypes.byref(msg), None, 0, 0, 1):
                    break
                self._u.DispatchMessageW(ctypes.byref(msg))
            if self._fault:
                raise self._fault
            self._sync()
            self._tick()

    def _sync(self) -> None:
        if self._wanted and not self._registered and not self._refused:
            self._register(True)
        elif not self._wanted:
            self._end(hold=False)
            self._register(False)
            self._quiet.set()

    def _register(self, on: bool) -> None:
        if on and not self._u.RegisterHotKey(self._catcher, HOTKEY_ID, self.mods | MOD_NOREPEAT, self.vk):
            self.error = (f"draw_hotkey {self.hotkey} is taken by another program "
                          f"(Windows error {ctypes.get_last_error()})")
            self._refused = True
            return
        if not on and self._registered:
            self._u.UnregisterHotKey(self._catcher, HOTKEY_ID)
        self._registered = on

    def _down(self, vk: int) -> bool:
        return self._u.GetAsyncKeyState(vk) < 0

    def _held(self) -> bool:
        return self._down(self.vk) and all(any(self._down(vk) for vk in keys)
                                           for flag, keys in MOD_KEYS if self.mods & flag)

    def _tick(self) -> None:
        self.live.beat()
        if self._state == "idle":
            return
        front = self._u.GetForegroundWindow()
        if front == self._catcher:
            self._focused = True
        elif front and self._focused:                    # Alt+Tab, a dialog...: get out of the way at once
            self._end(hold=False)
            return
        if self._down(VK_ESCAPE):
            self._end(hold=False, cancelled=True)
        elif self._state == "drawing" and not self._held():
            self._end(hold=True)
        elif self._state == "holding":
            late = time.time() - self._hide_at
            # A button still down would send its release to the game, so wait for it, but not forever.
            if late > 1 or (late >= 0 and not any(map(self._down, (VK_LBUTTON, VK_RBUTTON, VK_MBUTTON)))):
                self._hide()

    # --- one drawing ----------------------------------------------------------------------------------------

    def _begin(self) -> None:
        if self._state == "drawing" or not self._registered or not self._held():
            return                                       # a tap shorter than the message's way here draws nothing
        self._start = time.time()
        self.live.set(pause_requested=True, drawing=True)
        if self._state == "idle":
            self._previous, self._focused = self._u.GetForegroundWindow(), False
        self._state, self._strokes, self._pen_down = "drawing", [], False
        for hwnd in (self._catcher, self._ink):
            self._u.SetWindowPos(hwnd, HWND_TOPMOST, *self.canvas, SWP_NOACTIVATE | SWP_SHOWWINDOW)
        self._u.RedrawWindow(self._ink, None, None, RDW_INVALIDATE | RDW_UPDATENOW)
        # Windows lets the owner of the hotkey that was just pressed take the foreground. If it still refuses, the
        # catcher is on top and gets the mouse all the same, and the first click gives it the focus.
        self._u.SetForegroundWindow(self._catcher)

    def _end(self, hold: bool, cancelled: bool = False) -> None:
        """Key released, or anything that must stop the drawing. The game's pause is lifted before anything else."""
        if self._state == "idle":
            return
        self.live.set(pause_requested=False, drawing=False)
        if self._state == "drawing":
            self._pen_up()
            if self._strokes:
                self._log(time.time(), cancelled)
            if hold and self._strokes:
                self._state, self._hide_at = "holding", time.time() + HOLD_S
                return
        self._hide()

    def _hide(self) -> None:
        u = self._u
        self._state, self._strokes, self._pen_down = "idle", [], False
        u.RedrawWindow(self._ink, None, None, RDW_INVALIDATE | RDW_UPDATENOW)     # no old strokes next time
        if u.GetForegroundWindow() == self._catcher and self._previous and u.IsWindow(self._previous):
            u.SetForegroundWindow(self._previous)
        for hwnd in (self._ink, self._catcher):
            u.ShowWindow(hwnd, 0)
        self._previous = None

    def _log(self, end: float, cancelled: bool) -> None:
        item = {"start": round(self._start - self.t0, 3), "end": round(end - self.t0, 3), "bbox": self._bbox(),
                "strokes": len(self._strokes)}
        if cancelled:
            item["cancelled"] = True
        try:
            annotations.append(self.path, item)
            self.count += 1
        except OSError as exc:
            self.error = f"{type(exc).__name__}: {exc}"

    def _bbox(self) -> list[int] | None:
        """The strokes with their line width, in video pixels, cut to the captured area."""
        pad = -(-5 * self.unit // 2)
        dx, dy = self.canvas[0] - self.origin[0], self.canvas[1] - self.origin[1]
        xs = [x + dx for stroke in self._strokes for x, _ in stroke]
        ys = [y + dy for stroke in self._strokes for _, y in stroke]
        x0, y0, x1, y1 = min(xs) - pad, min(ys) - pad, max(xs) + pad, max(ys) + pad
        x0, y0 = max(0, x0), max(0, y0)
        if self.capture_size:
            x1, y1 = min(self.capture_size[0], x1), min(self.capture_size[1], y1)
        return [x0, y0, x1 - x0, y1 - y0] if x1 > x0 and y1 > y0 else None

    def _pen_to(self, x: int, y: int) -> None:
        stroke = self._strokes[-1]
        if stroke[-1] == (x, y):
            return
        px, py = stroke[-1]
        stroke.append((x, y))
        pad = 3 * self.unit + 1
        self._u.InvalidateRect(self._ink, ctypes.byref(wintypes.RECT(min(x, px) - pad, min(y, py) - pad,
                                                                    max(x, px) + pad, max(y, py) + pad)), False)

    def _pen_up(self) -> None:
        if self._pen_down:
            self._pen_down = False                       # first: ReleaseCapture sends WM_CAPTURECHANGED back here
            self._u.ReleaseCapture()

    def _undo(self) -> None:
        self._pen_up()
        if self._strokes:
            self._strokes.pop()
            self._u.InvalidateRect(self._ink, None, False)

    # --- window procedure and painting ----------------------------------------------------------------------

    def _window_proc(self, hwnd, message, wparam, lparam):
        try:
            handled = self._handle(hwnd, message, wparam, lparam)
        except Exception as exc:                         # ctypes would only print it; the loop raises it instead
            self._fault, handled = exc, 0
        return self._u.DefWindowProcW(hwnd, message, wparam, lparam) if handled is None else handled

    def _handle(self, hwnd, message, wparam, lparam) -> int | None:
        if message == WM_PAINT and hwnd == self._ink:
            self._paint(hwnd)
        elif message == WM_ERASEBKGND and hwnd == self._ink:
            return 1
        elif message == WM_HOTKEY:
            self._begin()
        elif message in (WM_LBUTTONDOWN, WM_LBUTTONDBLCLK):
            if self._state == "drawing":
                x, y = ctypes.c_short(lparam & 0xFFFF).value, ctypes.c_short(lparam >> 16 & 0xFFFF).value
                self._u.SetCapture(hwnd)
                self._pen_down = True
                self._strokes.append([(x, y)])
                self._pen_to(x + 1, y)                   # a plain click leaves a dot
        elif message == WM_MOUSEMOVE:
            if self._pen_down and wparam & MK_LBUTTON:
                self._pen_to(ctypes.c_short(lparam & 0xFFFF).value, ctypes.c_short(lparam >> 16 & 0xFFFF).value)
            else:
                self._pen_up()
        elif message in (WM_LBUTTONUP, WM_CAPTURECHANGED):
            self._pen_up()
        elif message == WM_RBUTTONDOWN:
            if self._state == "drawing":
                self._undo()
        elif message in KEY_MESSAGES:                    # swallowed: Alt or F10 would otherwise open a menu loop
            fresh = message in (WM_KEYDOWN, WM_SYSKEYDOWN) and not lparam & 1 << 30
            if fresh and wparam == VK_Z != self.vk and self._state == "drawing":
                self._undo()
        elif message != WM_CLOSE:
            return None
        return 0

    def _paint(self, hwnd) -> None:
        u, g, ps = self._u, self._g, _PAINTSTRUCT()
        dc = u.BeginPaint(hwnd, ctypes.byref(ps))
        r = ps.rcPaint
        w, h = r.right - r.left, r.bottom - r.top
        if w > 0 and h > 0:                              # through a bitmap: the video must not catch half a repaint
            mem, bitmap = g.CreateCompatibleDC(dc), g.CreateCompatibleBitmap(dc, w, h)
            old = g.SelectObject(mem, bitmap)
            g.SetViewportOrgEx(mem, -r.left, -r.top, None)
            self._draw(mem, r)
            g.BitBlt(dc, r.left, r.top, w, h, mem, r.left, r.top, SRCCOPY)
            g.SelectObject(mem, old)
            g.DeleteObject(bitmap)
            g.DeleteDC(mem)
        u.EndPaint(hwnd, ctypes.byref(ps))

    def _draw(self, dc, area) -> None:
        u, g = self._u, self._g
        u.FillRect(dc, ctypes.byref(area), self._brushes[KEY_COLOUR])
        if self._state == "idle":
            return
        w, h, edge = self.canvas[2], self.canvas[3], 2 * self.unit
        for side in ((0, 0, w, edge), (0, h - edge, w, h), (0, 0, edge, h), (w - edge, 0, w, h)):
            u.FillRect(dc, ctypes.byref(wintypes.RECT(*side)), self._brushes[RED])
        old = g.SelectObject(dc, self._pens[0])
        for stroke in self._strokes:
            points = (wintypes.POINT * len(stroke))(*stroke)
            for pen in self._pens:
                g.SelectObject(dc, pen)
                g.Polyline(dc, points, len(stroke))
        g.SelectObject(dc, old)
