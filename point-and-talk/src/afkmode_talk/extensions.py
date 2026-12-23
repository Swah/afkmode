"""Extension points: project plugins in the ``talk`` group, and the game event log.

A plugin is listed under ``plugins:`` in the profile or project config (``path/to/file.py:callable`` or
``module:callable``; give ``group: talk`` to load it only here). The callable receives the resolved afkmode
configuration and returns an object (or a dict) that provides any of these hooks:

- ``session_start(context) -> dict``: extra metadata for ``session.json`` (build, scene, save slot, seed...).
- ``collect_events(context) -> iterable of dict``: timestamped game events (each with ``t``, see ``read_event_line``).
- ``session_end(context) -> list of paths``: files (logs, saves) to copy into the session folder.

``context`` is a dict: ``session_id``, ``session_dir``, ``project`` (name or None), ``project_root`` (or None),
``config`` (the talk settings), ``started_at_unix`` and, for the end hooks, ``ended_at_unix`` and
``active_intervals_unix`` (the ``[start, end]`` wall-clock spans actually recorded; a pause leaves a gap between two).

A failing plugin never fails a recording: the error is stored in ``session.json`` under ``plugin_errors``.
"""

from __future__ import annotations

import json
import shutil
from datetime import datetime
from pathlib import Path
from typing import Any, Callable, Iterable

from afkmode_core import plugins as core_plugins

from . import sessions

HOOKS = ("session_start", "collect_events", "session_end")
TIME_KEYS = ("t", "time", "timestamp", "ts")
EVENTS_FILE = "events.jsonl"
ARTIFACTS_DIR = "artifacts"
MAX_CARRIED_KEYS = 10_000                  # state keys carried into one recorded interval, at most


def public_config(cfg: dict) -> dict:
    return {k: v for k, v in cfg.items() if not k.startswith("_")}


class Extensions:
    """The loaded talk plugins. Hooks are optional on each plugin; errors are collected, not raised."""

    def __init__(self, cfg: dict, plugins: list[Any] | None = None):
        self.errors: list[str] = []
        self.plugins: list[Any] = []
        if plugins is not None:
            self.plugins = list(plugins)
            return
        resolved = cfg.get("_resolved")
        if resolved is None:
            return
        try:
            factories = core_plugins.load(resolved, "talk")
        except Exception as exc:
            self.errors.append(f"plugins could not be loaded: {exc}")
            return
        for factory in factories:
            try:
                self.plugins.append(factory(resolved))
            except Exception as exc:
                self.errors.append(f"plugin {getattr(factory, '__name__', factory)!r} failed to start: {exc}")

    def _hooks(self, name: str) -> list[Callable[[dict], Any]]:
        out = []
        for plugin in self.plugins:
            hook = plugin.get(name) if isinstance(plugin, dict) else getattr(plugin, name, None)
            if callable(hook):
                out.append(hook)
        return out

    def _call(self, name: str, context: dict) -> list[Any]:
        results = []
        for hook in self._hooks(name):
            try:
                results.append(hook(dict(context)))
            except Exception as exc:
                self.errors.append(f"{name}: {type(exc).__name__}: {exc}")
        return results

    def session_start(self, context: dict) -> dict:
        merged: dict = {}
        for result in self._call("session_start", context):
            if isinstance(result, dict):
                merged.update(result)
            elif result is not None:
                self.errors.append(f"session_start must return a dict, not {type(result).__name__}")
        return merged

    def collect_events(self, context: dict) -> list[dict]:
        events: list[dict] = []
        for result in self._call("collect_events", context):
            for item in result or []:
                if isinstance(item, dict):
                    events.append(item)
        return events

    def session_end(self, context: dict) -> list[Path]:
        paths: list[Path] = []
        for result in self._call("session_end", context):
            for item in result or []:
                paths.append(Path(item))
        return paths


# --- events -----------------------------------------------------------------------------------------------

def parse_time(value: Any) -> float | None:
    """Unix seconds from a number, a numeric string, or ISO 8601 (a naive time is local time)."""
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return float(value)
    if isinstance(value, str):
        text = value.strip()
        try:
            return float(text)
        except ValueError:
            pass
        try:
            return datetime.fromisoformat(text.replace("Z", "+00:00")).timestamp()
        except ValueError:
            return None
    return None


def event_time(event: dict) -> float | None:
    for key in TIME_KEYS:
        if key in event:
            return parse_time(event[key])
    return None


def read_event_lines(path: Path) -> tuple[list[dict], int]:
    """(events, skipped line count) from a JSON-lines file. Blank lines are ignored; others that are not a JSON
    object are counted as skipped."""
    events, skipped = [], 0
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                item = json.loads(line)
            except ValueError:
                skipped += 1
                continue
            if isinstance(item, dict):
                events.append(item)
            else:
                skipped += 1
    return events, skipped


def state_key(event: dict) -> str | None:
    """The key of a state line (``"kind": "state"`` with a string ``key``), or None for an event. Any other ``kind``
    is an event's own field and means nothing here."""
    key = event.get("kind") == "state" and event.get("key")
    return key if isinstance(key, str) and key else None


def align_events(events: Iterable[dict], start_unix: float, end_unix: float, file_start: float | None = None,
                 active_intervals: list[dict] | None = None) -> tuple[list[dict], int]:
    """Keep the lines inside [start_unix, end_unix] and add their position in the recording.

    ``offset_s`` is seconds since the recording started (the ffmpeg clock zero). ``video_s`` is the same moment on
    the video file's timeline (what transcript times and ``afkmode talk frames`` use): ``offset_s - file_start``,
    added only when the file start is known. With ``active_intervals`` (``recording.active_intervals``, see
    segments.py) only lines inside an interval are kept, and ``offset_s`` is on the recording clock, so paused time
    is skipped. Events outside the window or in a pause are filtered out silently.

    **State lines carry in.** A state line (``"kind": "state"``, see ``state_key``) holds its ``value`` for its
    ``key`` until the next state line with that key. For each key, the last state line set before a recorded
    interval, in the gap just before it (before the recording started, or during a pause), is placed at that
    interval's start with ``"carried": true`` and its own ``t``, so the state in force is known from the first
    recorded moment. A ``null`` value clears the key: one set before the recording is left out, one set during a
    pause is carried, so the value from before the pause stops at the resume.

    Every caller passes the lines of one source at a time (a project's events, one participant's context), so a key
    belongs to its source. Returns (aligned lines sorted by time, number dropped for lacking a usable timestamp)."""
    from .segments import clock_at
    intervals = sorted(active_intervals or [{"start_unix": start_unix, "end_unix": end_unix, "offset_s": 0.0}],
                       key=lambda iv: iv["start_unix"])
    kept: list[tuple[float, dict]] = []
    untimed = 0
    # gap index -> key -> (t, line): the last state line seen in the gap before interval i (outside every interval)
    gaps: dict[int, dict[str, tuple[float, dict]]] = {}
    for event in events:
        t = event_time(event)
        if t is None:
            untimed += 1
            continue
        offset = clock_at(intervals, t)
        if offset is not None:
            out = dict(event)
            out.pop("carried", None)
            out.pop("ref_file", None)                  # only the participants' intake sets it
            out["offset_s"] = round(offset, 3)
            out.pop("video_s", None)
            if file_start is not None:
                out["video_s"] = round(offset - file_start, 3)
            kept.append((t, out))
            continue
        key = state_key(event)
        if key is None:
            continue
        nxt = next((i for i, iv in enumerate(intervals) if t < iv["start_unix"]), None)
        if nxt is None:
            continue                                   # after the recording ended
        if nxt > 0 and t <= intervals[nxt - 1]["end_unix"]:
            continue                                   # cannot happen (clock_at would have placed it); kept safe
        gap = gaps.setdefault(nxt, {})
        if key not in gap and len(gap) >= MAX_CARRIED_KEYS:
            continue
        if key not in gap or t >= gap[key][0]:
            gap[key] = (t, event)
    for i, by_key in gaps.items():
        iv = intervals[i]
        for t, event in by_key.values():
            if event.get("value") is None and i == 0:
                continue
            out = dict(event)
            out["carried"] = True
            out.pop("ref_file", None)
            out["offset_s"] = round(iv["offset_s"], 3)
            out.pop("video_s", None)
            if file_start is not None:
                out["video_s"] = round(iv["offset_s"] - file_start, 3)
            kept.append((t, out))
    kept.sort(key=lambda pair: (pair[1]["offset_s"], pair[0]))
    return [e for _, e in kept], untimed


def events_file_path(cfg: dict, project_root: Path | None) -> Path | None:
    value = (cfg.get("events") or {}).get("file")
    if not value:
        return None
    text = str(value)
    if "{project_root}" in text:
        if project_root is None:
            return None
        text = text.replace("{project_root}", str(project_root))
    path = Path(text).expanduser()
    if not path.is_absolute() and project_root is not None:
        path = Path(project_root) / path
    return path


def collect_session_events(session: Path, cfg: dict, ext: Extensions, context: dict, file_start: float | None,
                           active_intervals: list[dict] | None = None) -> dict | None:
    """Write ``events.jsonl`` for the session from plugins and the configured file. Returns the summary stored in
    ``session.json`` (or None when no source is configured)."""
    start, end = context.get("started_at_unix"), context.get("ended_at_unix")
    root = context.get("project_root")
    sources: list[str] = []
    events: list[dict] = []
    skipped = 0
    path = events_file_path(cfg, Path(root) if root else None)
    if path is not None:
        if path.is_file():
            items, skipped = read_event_lines(path)
            events.extend(items)
            sources.append("file")
        else:
            ext.errors.append(f"events.file not found: {path}")
    from_plugins = ext.collect_events(context)
    if from_plugins or ext._hooks("collect_events"):
        events.extend(from_plugins)
        sources.append("plugin")
    if not sources:
        return None
    if start is None or end is None:
        ext.errors.append("events not collected: the recording window is unknown")
        return None
    aligned, untimed = align_events(events, start, end, file_start, active_intervals)
    lines = "".join(json.dumps(e, ensure_ascii=False, default=str) + "\n" for e in aligned)
    (session / EVENTS_FILE).write_text(lines, encoding="utf-8")
    from .context import write_timeline
    write_timeline(session)
    return {"file": EVENTS_FILE, "count": len(aligned), "sources": sources, "unreadable_lines": skipped,
            "without_timestamp": untimed, "window_unix": [round(start, 3), round(end, 3)],
            "offset_s": "seconds since the recording started, paused time excluded",
            "video_s": "seconds on the video file's timeline"}


def copy_artifacts(session: Path, paths: Iterable[Path]) -> list[str]:
    """Copy files into ``<session>/artifacts``; returns the names stored. Missing files are skipped."""
    stored: list[str] = []
    dest = session / ARTIFACTS_DIR
    for src in paths:
        src = Path(src)
        if not src.is_file():
            continue
        dest.mkdir(exist_ok=True)
        name, n = src.name, 2
        while (dest / name).exists():
            name, n = f"{src.stem}-{n}{src.suffix}", n + 1
        shutil.copy2(src, dest / name)
        stored.append(f"{ARTIFACTS_DIR}/{name}")
    return stored


def finish_session(session: Path, cfg: dict, ext: Extensions, context: dict, file_start: float | None,
                   active_intervals: list[dict] | None = None) -> dict:
    """The end-of-recording hooks. Stores the results in ``session.json`` and returns what was added."""
    added: dict = {}
    events = collect_session_events(session, cfg, ext, context, file_start, active_intervals)
    if events:
        added["events"] = events
    stored = copy_artifacts(session, ext.session_end(context))
    if stored:
        added["artifacts"] = stored
    if ext.errors:
        added["plugin_errors"] = list(ext.errors)
    if added:
        meta = sessions.read_json(session / "session.json", {})
        meta.update(added)
        sessions.write_json(session / "session.json", meta)
    return added
