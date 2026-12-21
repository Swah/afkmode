"""Pause and resume: a paused recording is a series of FFmpeg segments joined into one ``recording.mkv``.

Pausing stops FFmpeg cleanly (the ``q`` key, so the file is finalised) and the cursor logger; nothing is captured
while paused, so paused material never reaches a file. Resuming starts a new FFmpeg on the same settings (same
monitor, microphone and encoder) into ``segments/NNN.mkv``. A recording that is never paused is written straight
to ``recording.mkv``, exactly as before; the first pause moves that file to ``segments/001.mkv``.

On stop the segments are joined. Each segment keeps the recorder's clock convention: its timestamps are wall-clock
seconds after that segment's own FFmpeg start ``t0``. The join lays the segments end to end on one clock, the
*recording clock*: segment ``i`` starts at ``C_i``, the sum of the earlier segments' durations, so a wall-clock
moment ``w`` inside it sits at ``C_i + (w - t0_i - file_start_i)``. Video is copied through the concat demuxer
(which applies exactly that shift). Audio is re-encoded so it stays sample-contiguous, as the transcriber
expects: each segment's audio is placed at its stream offset, padded or trimmed to the segment's length, and the
pieces are concatenated. Transcript, frames and clips then work on the joined file unchanged.

``recording.active_intervals`` in session.json maps wall-clock time onto that clock: one entry per segment,
``{"start_unix", "end_unix", "offset_s"}``, where ``offset_s`` is the recording-clock time at ``start_unix``.
Without pauses it is a single interval with offset 0, which is what an unpaused recording always meant. mouse.csv
rows, input.csv transitions, annotations.jsonl drawings and game events are remapped through it; anything outside every interval is dropped.
"""

from __future__ import annotations

import os
import shutil
from pathlib import Path

from . import annotations, input_track, media, mouse, sessions

DIR = "segments"
JOIN_LIST = "concat.txt"


def segment_path(session: Path, number: int) -> Path:
    return session / DIR / f"{number:03d}.mkv"


def describe(session: Path, seg: dict) -> dict:
    """Probe a finished segment file and store its file start, length and audio layout in ``seg``."""
    try:
        tl = media.timeline(session / seg["file"])
    except Exception as exc:
        seg["error"] = f"could not read the segment: {exc}"
        return seg
    seg.update(file_start=tl["file_start"], duration=tl["duration"],
               audio=[{"offset": a.get("offset") or 0.0, "title": a.get("title")} for a in tl["audio"]])
    span = (seg["end_unix"] - seg["t0_unix"]) if seg.get("end_unix") else 86400.0
    if not tl["video"] or not tl["duration"]:
        seg["error"] = "the segment has no video"
    elif tl["duration"] > span + 5:
        # A segment that holds no packets reports wall-clock times as its length; joining it would never end.
        seg["error"] = f"the segment claims {tl['duration']:.1f} s but was recorded for {span:.1f} s"
    if seg.get("end_unix") is None and tl["duration"]:
        seg["end_unix"] = round(seg["t0_unix"] + tl["file_start"] + tl["duration"], 3)
    return seg


def usable(session: Path, segs: list[dict]) -> list[dict]:
    return [s for s in segs if not s.get("error") and s.get("duration") and (session / s["file"]).is_file()]


def intervals(segs: list[dict]) -> list[dict]:
    """Wall-clock active intervals and where each starts on the joined recording clock (see the module doc)."""
    out, clock = [], 0.0
    for s in segs:
        out.append({"start_unix": s["t0_unix"], "end_unix": s["end_unix"],
                    "offset_s": round(clock - s["file_start"], 6)})
        clock += s["duration"]
    return out


def clock_at(active: list[dict], t_unix: float) -> float | None:
    """Recording-clock seconds for a wall-clock time, or None when it falls in a pause (or outside the recording)."""
    for iv in active:
        if iv["start_unix"] <= t_unix <= iv["end_unix"]:
            return iv["offset_s"] + (t_unix - iv["start_unix"])
    return None


def _join_args(session: Path, segs: list[dict], out: Path) -> list[str]:
    lines = ["ffconcat version 1.0"]
    for s in segs:
        lines += [f"file '{Path(s['file']).name}'", f"duration {s['duration']:.6f}"]
    listing = session / DIR / JOIN_LIST
    listing.write_text("\n".join(lines) + "\n", encoding="utf-8")
    tracks = min(len(s["audio"]) for s in segs)
    args = [media.tool("ffmpeg"), "-hide_banner", "-loglevel", "error", "-y", "-f", "concat", "-safe", "0",
            "-i", str(listing)]
    for s in segs:
        args += ["-i", str(session / s["file"])]
    graph = []
    for k in range(tracks):
        labels = ""
        for i, s in enumerate(segs):
            delay = max(0, round(s["audio"][k]["offset"] * 1000))
            dur = f"{s['duration']:.6f}"
            graph.append(f"[{i + 1}:a:{k}]asetpts=N/SR/TB,adelay=delays={delay}:all=1,"
                         f"apad=whole_dur={dur},atrim=duration={dur}[s{k}_{i}]")
            labels += f"[s{k}_{i}]"
        graph.append(f"{labels}concat=n={len(segs)}:v=0:a=1[a{k}]")
    args += ["-map", "0:v:0"]
    if graph:
        args += ["-filter_complex", ";".join(graph)]
    for k in range(tracks):
        args += ["-map", f"[a{k}]"]
    # -copyts keeps the concat demuxer's timestamps as they are, so the recording clock is exactly the file's.
    args += ["-copyts", "-c:v", "copy", "-c:a", "flac"]
    for k in range(tracks):
        title = segs[0]["audio"][k].get("title")
        if title:
            args += [f"-metadata:s:a:{k}", f"title={title}"]
    return args + [str(out)]


def join(session: Path, segs: list[dict], out: Path) -> dict:
    """Join the usable segments into ``out``. Returns the summary stored as ``recording.join``."""
    good = usable(session, segs)
    if not good:
        raise RuntimeError("No recorded segment could be read, so there is nothing to join.")
    tmp = session / DIR / "joined.mkv"
    expected = sum(s["duration"] for s in good)
    media.run(_join_args(session, good, tmp), timeout=300 + 2 * expected)   # copies video, re-encodes audio only
    tl = media.timeline(tmp)
    if not tl["video"] or tl["duration"] is None or abs(tl["duration"] - expected) > max(1.0, 0.02 * expected):
        raise RuntimeError(f"The joined recording lasts {tl['duration']} s instead of {expected:.3f} s; "
                           f"the segments are kept in {session / DIR}.")
    os.replace(tmp, out)
    return {"segments": len(good), "skipped": [s["file"] for s in segs if s not in good],
            "expected_duration_s": round(expected, 3)}


def remap_mouse(path: Path, t0_unix: float, active: list[dict]) -> int:
    """Rewrite mouse.csv from seconds since ``t0_unix`` to the recording clock. Returns the rows dropped."""
    if not path.is_file():
        return 0
    kept, dropped = [], 0
    for t, x, y, b in mouse.read_csv(path):
        clock = clock_at(active, t0_unix + t)
        if clock is None:
            dropped += 1
            continue
        kept.append(f"{clock:.3f},{x},{y},{b}\n")
    tmp = path.with_suffix(".csv.tmp")
    tmp.write_text(mouse.HEADER + "\n" + "".join(kept), encoding="ascii", newline="\n")
    os.replace(tmp, path)
    return dropped


def remap_input(session: Path, t0_unix: float, active: list[dict], segs: list[dict]) -> dict:
    """Keep the original in segments/ until joined metadata is saved, so retries remap it only once."""
    path = session / input_track.FILE
    original = session / DIR / input_track.FILE
    if not original.exists():
        os.replace(path, original)
    tmp = original.with_suffix(".csv.tmp")
    rows = input_track.read_csv(original)
    i, kept, start = 0, 0, 0.0
    with tmp.open("w", encoding="ascii", newline="\n") as out:
        out.write(input_track.HEADER + "\n")
        for n, (iv, seg) in enumerate(zip(active, segs)):
            end = start + seg["duration"]
            while i < len(rows):
                t, device, control, state = rows[i]
                wall = round(t0_unix + t, 3)
                if wall > iv["end_unix"]:
                    break
                i += 1
                clock = clock_at([iv], wall)
                if clock is not None:
                    clock = min(end, max(start, clock)) if n else min(end, clock)
                    out.write(input_track.csv_line((clock, device, control, state)))
                    kept += 1
            start = end
    os.replace(tmp, path)
    return {"t": "seconds on the joined recording clock; subtract timeline.file_start for the file timeline",
            "dropped_rows": len(rows) - kept}


def remap_annotations(session: Path, t0_unix: float, active: list[dict]) -> None:
    """Like remap_input, keeps the original in segments/ so a retry starts from it. A drawing never spans a pause."""
    path, original = session / annotations.FILE, session / DIR / annotations.FILE
    if not original.exists():
        if not path.is_file():
            return
        os.replace(path, original)
    kept = []
    for item in annotations.read(original):
        start, end = t0_unix + item["start"], t0_unix + item["end"]
        for iv in active:
            lo, hi = max(start, iv["start_unix"]), min(end, iv["end_unix"])
            if lo <= hi:
                kept.append({**item, "start": round(clock_at([iv], lo), 3), "end": round(clock_at([iv], hi), 3)})
                break
    annotations.write(path, kept)


def finalize(session: Path) -> dict | None:
    """Join a paused session's segments and move the cursor, input and drawing logs onto the joined clock.

    Idempotent, and safe to call again after a failure or a crash (``afkmode talk process`` does): segments are
    deleted only after a joined file of the expected length is in place. Returns the updated ``recording`` metadata,
    or None for a session without segments."""
    meta = sessions.read_json(session / "session.json", {}) or {}
    rec = meta.get("recording") or {}
    segs = rec.get("segments")
    if not segs:
        return None
    out = session / (rec.get("file") or "recording.mkv")
    if not rec.get("joined"):
        for s in segs:
            if s.get("duration") is None and not s.get("error"):
                describe(session, s)
        good = usable(session, segs)
        rec["join"] = join(session, segs, out)
        rec["active_intervals"] = intervals(good)
        rec["joined"] = True
        input_meta = rec.get("input") or {}
        if input_meta.get("file"):
            input_meta.update(remap_input(session, rec["started_at_unix"], rec["active_intervals"], good))
        remap_annotations(session, rec["started_at_unix"], rec["active_intervals"])
        mouse_meta = rec.get("mouse") or {}
        if mouse_meta.get("file"):
            dropped = remap_mouse(session / mouse_meta["file"], rec["started_at_unix"], rec["active_intervals"])
            mouse_meta["t"] = ("seconds on the recording clock (paused time removed, see active_intervals); "
                               "subtract timeline.file_start for the file timeline (afkmode talk mouse does)")
            if dropped:
                mouse_meta["dropped_rows"] = dropped
        meta["recording"] = rec
        sessions.write_json(session / "session.json", meta)
        shutil.rmtree(session / DIR, ignore_errors=True)
    return rec
