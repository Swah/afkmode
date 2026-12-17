"""Keyboard and gamepad transitions on the recording clock."""

from __future__ import annotations

import bisect
import math
import re
from collections import defaultdict, deque
from pathlib import Path

from . import mouse, sessions

FILE = "input.csv"
HEADER = "t,device,control,state"
GAME_KEYS = {
    "Up", "Down", "Left", "Right", "W", "A", "S", "D", "Space", "Enter", "Escape", "Tab",
    "Shift", "Ctrl", "Alt", *(str(n) for n in range(10)), *(f"Numpad{n}" for n in range(10)),
    *(f"F{n}" for n in range(1, 25)),
}
ALL_KEYS = GAME_KEYS | {
    *"ABCDEFGHIJKLMNOPQRSTUVWXYZ", "Backspace", "CapsLock", "Insert", "Delete", "Home", "End",
    "PageUp", "PageDown", "PrintScreen", "ScrollLock", "Pause", "Meta", "Menu", "NumLock",
    "NumpadAdd", "NumpadSubtract", "NumpadMultiply",
    "NumpadDivide", "NumpadDecimal", "Semicolon", "Equal", "Comma", "Minus", "Period",
    "Slash", "Backquote", "BracketLeft", "Backslash", "BracketRight", "Quote", "IntlBackslash",
}
PAD_BUTTONS = (
    "A", "B", "X", "Y", "LeftShoulder", "RightShoulder", "LeftTrigger", "RightTrigger",
    "Back", "Start", "LeftThumb", "RightThumb", "DPadUp", "DPadDown", "DPadLeft", "DPadRight", "Guide",
)
STICKS = ("LeftStick", "RightStick")
DIRECTIONS = ("right", "up-right", "up", "up-left", "left", "down-left", "down", "down-right")
DIR_STATES = {f"dir={d}" for d in (*DIRECTIONS, "center")}
POLICIES = ("game", "all", "off")
AFTER_FFMPEG_START = "seconds since recording.started_at_unix; subtract timeline.file_start for the file timeline"
Row = tuple[float, str, str, str]


class NoInputLog(FileNotFoundError):
    """The session has no input.csv."""


def key_name(name: str, policy: str) -> str | None:
    if policy == "all" and name in ALL_KEYS:
        return name
    if policy == "game" and name in GAME_KEYS:
        return "key" if len(name) == 1 and name.isalpha() else name
    return None


def direction(x: float, y: float, deadzone: float) -> str:
    if math.hypot(x, y) <= deadzone:
        return "center"
    return DIRECTIONS[math.floor(math.atan2(y, x) / (math.pi / 4) + 0.5) % 8]


def csv_line(row: Row) -> str:
    t, device, control, state = row
    return f"{t:.3f},{device},{control},{state}\n"


def parse_row(line: str, policy: str = "all") -> Row | None:
    fields = line.strip().split(",")
    if len(fields) != 4:
        return None
    raw_t, device, control, state = fields
    try:
        t = float(raw_t)
    except ValueError:
        return None
    if not math.isfinite(t):
        return None
    if device == "keyboard":
        name = control if control == "key" and policy in ("game", "all") else key_name(control, policy)
        if name and state in ("down", "up"):
            return t, device, name, state
    elif re.fullmatch(r"gamepad[0-9]{1,3}", device):
        if ((control in PAD_BUTTONS and state in ("down", "up"))
                or (control in STICKS and state in DIR_STATES)):
            return t, device, control, state
    return None


def read_csv(path: Path) -> list[Row]:
    with path.open(encoding="ascii", errors="replace") as fh:
        return sorted((row for line in fh if (row := parse_row(line)) is not None), key=lambda row: row[0])


class Track:
    def __init__(self, rows: list[Row], offset: float):
        self.rows = [(round(t - offset, 3), device, control, state) for t, device, control, state in rows]
        self.times = [row[0] for row in self.rows]
        self.holds = self._holds()

    def _holds(self) -> list[dict]:
        holds = []
        opened = defaultdict(deque)
        for t, device, control, state in self.rows:
            key = device, control
            pending = opened[key]
            if pending and (state != "down" or control != "key"):
                if state == "down":
                    continue
                hold = pending.popleft()
                hold["end"] = t
                if not hold.get("ambiguous"):
                    hold["held_s"] = round(t - hold["t"], 3)
            if state in ("up", "dir=center"):
                continue
            hold = {"t": t, "device": device, "control": control, "state": state, "end": None, "held_s": None}
            if pending:   # overlapping masked letters have no individual release identity in the CSV
                hold["ambiguous"] = True
                for other in pending:
                    other["ambiguous"] = True
            pending.append(hold)
            holds.append(hold)
        return holds

    def held_at(self, t: float) -> list[dict]:
        active = {(h["device"], h["control"], h["state"]) for h in self.holds
                  if h["t"] <= t and (h["end"] is None or t < h["end"])}
        return [dict(device=d, control=c, state=s) for d, c, s in sorted(active)]

    def between(self, start: float, end: float) -> dict:
        lo = bisect.bisect_left(self.times, start)
        hi = bisect.bisect_right(self.times, end)
        return {
            "from": round(start, 3), "to": round(end, 3), "held_at_start": self.held_at(start),
            "events": [dict(t=t, device=d, control=c, state=s) for t, d, c, s in self.rows[lo:hi]],
            "holds": [h for h in self.holds if h["t"] <= end and (h["end"] is None or h["end"] > start)],
        }


def load(session: Path, device: str | None = None) -> tuple[Track, dict]:
    rec = (sessions.read_json(session / "session.json", {}) or {}).get("recording") or {}
    meta = rec.get("input") or {}
    path = session / FILE
    # During join recovery, the intermediate CSV may still be on the wall clock.
    if rec.get("segments") and not rec.get("joined"):
        raise NoInputLog("Input is unavailable until the recording segments are joined. Run afkmode talk process.")
    if not path.is_file():
        why = meta.get("error") or meta.get("reason") or "the recorder did not capture input"
        raise NoInputLog(f"No input log in {session.name} ({why}).")
    offset, source = mouse.file_start(session, rec)
    rows = read_csv(path)
    if device:
        rows = [row for row in rows if row[1].rstrip("0123456789") == device]
    return Track(rows, offset), {
        "session": session.name, "file": str(path),
        "time_base": "seconds on the recording file's timeline, as in transcript.md and afkmode talk frames",
        "log_offset_s": round(offset, 3), "log_offset_source": source,
        "devices": meta.get("devices", sorted({row[1] for row in rows})), "key_policy": meta.get("key_policy"),
    }


def query(session: Path, times: list[float], window: float, start: float | None, end: float | None,
          device: str | None = None) -> dict:
    if not math.isfinite(window) or window < 0:
        raise ValueError("--window must be a finite, non-negative number of seconds.")
    track, out = load(session, device)
    if times:
        out["window_s"] = window
        out["at"] = [{"t": t, "held": track.held_at(t), **track.between(t - window, t + window)} for t in times]
    if start is not None and end is not None:
        out["range"] = track.between(min(start, end), max(start, end))
    return out


def captions(held: list[dict]) -> list[str]:
    devices = defaultdict(list)
    for h in held:
        control = h["control"]
        if h["state"].startswith("dir="):
            control += " " + h["state"][4:]
        devices[h["device"]].append(control)
    return [f"{device}: {', '.join(controls)}" for device, controls in devices.items()] or ["Input: none held"]
