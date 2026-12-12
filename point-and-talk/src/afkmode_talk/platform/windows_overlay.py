"""Small on-screen status indicator for a session: Starting -> REC m:ss -> Transcribing NN% -> Ready.

While a recording is paused it shows PAUSED in its own colour, with the time recorded so far frozen and, on the
second line, that nothing is being recorded and which hotkey resumes.

While recording it also shows the microphone being recorded, on the badge's own line (`overlay_mic`, on by default),
read from session.json, so a wrong or silent input is visible before the take is lost.

It runs as its own background process (so it never slows the recorder), follows the session's status.json,
never takes focus, lets clicks pass through to the game, and asks Windows to exclude it from screen capture
(SetWindowDisplayAffinity WDA_EXCLUDEFROMCAPTURE, Windows 10 2004+), so it does not appear in the recording.
It closes itself a few seconds after the transcript is ready or something fails.
"""

from __future__ import annotations

import ctypes
import re
import time
from datetime import datetime
from pathlib import Path

from .. import sessions

STYLES = {   # state: (background, text)
    "starting": ("#B7791F", "●  Starting…"),
    "recording": ("#C53030", "●  REC {clock}"),
    "pausing": ("#2C5282", "❚❚  Pausing…"),
    "paused": ("#2C5282", "❚❚  PAUSED {clock}"),
    "resuming": ("#B7791F", "●  Resuming…"),
    "stopping": ("#4A5568", "■  Stopping…"),
    "recorded": ("#4A5568", "■  Stopped"),
    "transcribing": ("#2B6CB0", "✎  Transcribing… {pct}"),
    "done": ("#2F855A", "✓  Transcript ready"),
    "warning": ("#B7791F", "⚠  Ready – check the microphone"),
    "failed": ("#9B2C2C", "✕  Failed – see message"),
    "interrupted": ("#9B2C2C", "✕  Recording interrupted"),
}
LINGER = {"done": 4.0, "warning": 10.0, "failed": 10.0, "interrupted": 10.0, "recorded": 3.0}
MIC_STATES = ("recording", "stopping")
LIVE_STATES = ("starting", "recording", "pausing", "paused", "resuming", "stopping")
MIC_CHARS = 18   # keeps the badge short; the start of the name is the readable part
# Badge width in characters: the longest recording text before the name, plus the name.
BADGE_CHARS = 26
BADGE_MIC_CHARS = len("●  REC 59:59 · ") + MIC_CHARS


def mic_text(mic: str | None, limit: int = MIC_CHARS) -> str:
    """The input being recorded as the badge shows it: the device's own name, shortened with an ellipsis."""
    name = (mic or "").strip() or "first microphone"
    name = " ".join(re.sub(r"\((?:R|TM)\)|[®™]", "", name, flags=re.IGNORECASE).split())
    # DirectShow often names a generic kind of input with the device in brackets: "Headset (AirPods Pro)".
    generic = re.fullmatch(r"(?:Microphone|Headset)(?: Array| Microphone)?\s*\((.*)\)", name, flags=re.IGNORECASE)
    if generic and generic.group(1).strip():
        name = generic.group(1).strip()
    if len(name) > limit:
        name = name[: limit - 1].rstrip() + "…"
    return name


def paused_text(resume_hotkey: str | None) -> str:
    """Second badge line while paused: the recording is not capturing anything, and how to resume it."""
    how = resume_hotkey or "afkmode talk pause"
    return f"Not recording · resume: {how}"


def clock(status: dict, now: float) -> str:
    """Time recorded so far: the active time before the last pause plus the current stretch while recording."""
    secs = float(status.get("active_s") or 0.0)
    if status.get("state") == "recording":
        secs += now - (_since(status.get("history"), "recording") or now)
    secs = int(secs)
    return f"{secs // 60}:{secs % 60:02d}"


def recorded_mic(session: Path) -> str | None:
    """The DirectShow input the recorder opened, as written to session.json before recording starts."""
    meta = sessions.read_json(session / "session.json", {})
    return ((meta.get("recording") or {}).get("settings") or {}).get("mic_device")


def _apply_window_styles(root) -> int:
    user32 = ctypes.windll.user32
    hwnd = user32.GetAncestor(root.winfo_id(), 2)  # GA_ROOT
    GWL_EXSTYLE = -20
    WS_EX_LAYERED, WS_EX_TRANSPARENT, WS_EX_TOOLWINDOW, WS_EX_NOACTIVATE, WS_EX_TOPMOST = (
        0x80000, 0x20, 0x80, 0x08000000, 0x8)
    style = user32.GetWindowLongW(hwnd, GWL_EXSTYLE)
    user32.SetWindowLongW(hwnd, GWL_EXSTYLE,
                          style | WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST)
    user32.SetWindowDisplayAffinity(hwnd, 0x11)  # WDA_EXCLUDEFROMCAPTURE
    return hwnd


def _since(history: list, state: str) -> float | None:
    for h in reversed(history or []):
        if h.get("state") == state:
            try:
                return datetime.fromisoformat(h["at"]).timestamp()
            except (KeyError, ValueError):
                return None
    return None


def run(session: Path, position: str = "top-right") -> int:
    import tkinter as tk

    from .. import config as cfgmod
    from .. import recorder

    cfg = cfgmod.load()
    root_dir = Path(cfg["sessions_dir"])
    try:
        ctypes.windll.shcore.SetProcessDpiAwareness(2)  # real pixels on scaled displays
    except (AttributeError, OSError):
        pass
    root = tk.Tk()
    root.overrideredirect(True)
    root.attributes("-topmost", True)
    root.attributes("-alpha", 0.88)
    show_mic = bool(cfg.get("overlay_mic", True))
    # Fixed width: a badge that resizes makes Tk re-apply its own stored position and jump to (0, 0).
    label = tk.Label(root, text=STYLES["starting"][1], fg="white", bg=STYLES["starting"][0],
                     font=("Segoe UI Semibold", 13), padx=14, pady=6,
                     width=BADGE_MIC_CHARS if show_mic else BADGE_CHARS, anchor="w")
    label.pack(fill="x")
    note_label = tk.Label(root, text="", fg="white", bg=STYLES["starting"][0], font=("Segoe UI", 10),
                         padx=14, pady=3, anchor="w")
    root.update_idletasks()
    hwnd = _apply_window_styles(root)

    state_seen = {"final_at": None, "last_check": 0.0, "mic": None, "note_shown": False}

    def place():
        # Tk's own `wm geometry` does not move this click-through, no-activate window after the first
        # placement, so position it (and keep it topmost, without activating it) through Win32 directly.
        root.update_idletasks()
        w, h = label.winfo_reqwidth(), label.winfo_reqheight()   # the root's size lags a text change
        if state_seen["note_shown"]:
            h += note_label.winfo_reqheight()   # width stays the main line's: the second line is clipped, never wider
        sw, sh = root.winfo_screenwidth(), root.winfo_screenheight()
        x = 16 if "left" in position else sw - w - 16
        y = 16 if "top" in position else sh - h - 64
        if state_seen.get("pos") != (x, y, w, h):
            state_seen["pos"] = (x, y, w, h)
            root.geometry(f"{w}x{h}+{x}+{y}")       # keeps Tk's stored position in step
        HWND_TOPMOST, SWP_NOACTIVATE, SWP_SHOWWINDOW = -1, 0x10, 0x40
        ctypes.windll.user32.SetWindowPos(hwnd, HWND_TOPMOST, x, y, w, h, SWP_NOACTIVATE | SWP_SHOWWINDOW)

    def tick():
        st = sessions.status(session)
        state = st.get("state") or "starting"
        now = time.time()
        if state in LIVE_STATES and now - state_seen["last_check"] > 2:
            state_seen["last_check"] = now
            if not recorder.active(root_dir) and state != "starting":
                state = sessions.status(session).get("state") or state  # active() marks dead hosts interrupted
        key = state
        if state == "done" and st.get("warnings"):
            key = "warning"
        if state == "recorded" and cfg.get("auto_process", True):
            key = "recorded"
        bg, text = STYLES.get(key, ("#4A5568", state))
        if key in ("recording", "paused"):
            text = text.format(clock=clock(st, now))
        elif key == "transcribing":
            p = st.get("progress")
            text = text.format(pct=f"{int(p * 100)}%" if p else "")
        if show_mic and key in MIC_STATES:
            if state_seen["mic"] is None:
                state_seen["mic"] = mic_text(recorded_mic(session))
            text = f"{text} · {state_seen['mic']}"
        label.configure(text=text, bg=bg)
        paused = key == "paused"
        if paused:
            note_label.configure(text=paused_text(cfg.get("pause_hotkey")), bg=bg)
        if paused != state_seen["note_shown"]:
            state_seen["note_shown"] = paused
            if paused:
                note_label.pack(fill="x")
            else:
                note_label.pack_forget()
        place()
        if key != state_seen.get("key"):
            state_seen["key"], state_seen["changed_at"] = key, now
        stuck = key not in ("recording", "paused", "transcribing") and now - state_seen["changed_at"] > 120
        final = key in LINGER and not (key == "recorded" and cfg.get("auto_process", True))
        if stuck:
            root.destroy()
            return
        if final:
            state_seen["final_at"] = state_seen["final_at"] or now
            if now - state_seen["final_at"] > LINGER[key]:
                root.destroy()
                return
        else:
            state_seen["final_at"] = None
        root.after(250, tick)

    place()
    root.after(50, tick)
    root.mainloop()
    return 0
