"""Thin wrappers around ffmpeg / ffprobe."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
from functools import lru_cache
from pathlib import Path

CREATE_NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


class MissingDependency(RuntimeError):
    pass


@lru_cache(maxsize=None)
def tool(name: str) -> str:
    found = shutil.which(name)
    if not found:
        raise MissingDependency(
            f"{name} was not found on PATH. Install FFmpeg (for example `winget install Gyan.FFmpeg`) "
            f"and reopen the terminal, then run `afkmode talk doctor`."
        )
    return found


def run(args: list[str], check: bool = True, **kw) -> subprocess.CompletedProcess:
    kw.setdefault("capture_output", True)
    kw.setdefault("text", True)
    kw.setdefault("encoding", "utf-8")
    kw.setdefault("errors", "replace")
    proc = subprocess.run(args, creationflags=CREATE_NO_WINDOW, **kw)
    if check and proc.returncode != 0:
        tail = (proc.stderr or "").strip().splitlines()[-15:]
        raise RuntimeError(f"{Path(args[0]).name} failed ({proc.returncode}):\n" + "\n".join(tail))
    return proc


def probe(path: Path) -> dict:
    proc = run([tool("ffprobe"), "-v", "error", "-print_format", "json", "-show_format", "-show_streams", str(path)])
    return json.loads(proc.stdout)


def _f(value, default=None):
    try:
        return float(value)
    except (TypeError, ValueError):
        return default


def _hms(value: str | None) -> float | None:
    """Parse Matroska's per-stream DURATION tag, e.g. 00:01:02.500000000."""
    if not value:
        return None
    try:
        h, m, s = value.split(":")
        return int(h) * 3600 + int(m) * 60 + float(s)
    except ValueError:
        return None


def timeline(path: Path) -> dict:
    """Summarise a recording's streams on the *file timeline*: seconds after the file's start_time.
    This is what ffmpeg -ss and media players use, and what every timestamp in a session refers to."""
    info = probe(path)
    fmt = info.get("format", {})
    file_start = _f(fmt.get("start_time"), 0.0)
    duration = _f(fmt.get("duration"))
    video, audio = [], []
    for s in info.get("streams", []):
        start = _f(s.get("start_time"), file_start)
        entry = {
            "index": s.get("index"),
            "codec": s.get("codec_name"),
            "offset": round(start - file_start, 6),
            "duration": _f(s.get("duration")) or _hms((s.get("tags") or {}).get("DURATION")),
            "title": (s.get("tags") or {}).get("title"),
        }
        if s.get("codec_type") == "video":
            rate = s.get("avg_frame_rate") or s.get("r_frame_rate") or "0/1"
            num, _, den = rate.partition("/")
            entry.update(width=s.get("width"), height=s.get("height"),
                         fps=(float(num) / float(den)) if _f(den) else None)
            video.append(entry)
        elif s.get("codec_type") == "audio":
            entry.update(channels=s.get("channels"), sample_rate=_f(s.get("sample_rate")))
            audio.append(entry)
    if duration is None:
        duration = _duration_by_decoding(path)
    elif "matroska" in (fmt.get("format_name") or "") and file_start > 0:
        duration -= file_start     # Matroska reports the end timestamp, not the length, when the file starts late
    return {"file_start": file_start, "duration": duration, "video": video, "audio": audio}


def _duration_by_decoding(path: Path) -> float | None:
    """Fallback for files whose header has no duration (e.g. an interrupted recording)."""
    proc = run([tool("ffprobe"), "-v", "error", "-select_streams", "v:0", "-show_entries", "packet=pts_time",
                "-of", "csv=p=0", str(path)], check=False)
    times = [_f(x) for x in proc.stdout.split() if _f(x) is not None]
    return (max(times) - min(times)) if times else None


def list_dshow_devices() -> dict[str, list[str]]:
    proc = run([tool("ffmpeg"), "-hide_banner", "-list_devices", "true", "-f", "dshow", "-i", "dummy"], check=False)
    devices: dict[str, list[str]] = {"audio": [], "video": []}
    for line in proc.stderr.splitlines():
        m = re.search(r'"(.+)" \((audio|video)\)', line)
        if m:
            devices[m.group(2)].append(m.group(1))
    return devices


@lru_cache(maxsize=None)
def has_encoder(name: str) -> bool:
    proc = run([tool("ffmpeg"), "-hide_banner", "-encoders"], check=False)
    return re.search(rf"\b{re.escape(name)}\b", proc.stdout) is not None


@lru_cache(maxsize=None)
def has_filter(name: str) -> bool:
    proc = run([tool("ffmpeg"), "-hide_banner", "-filters"], check=False)
    return re.search(rf"\b{re.escape(name)}\b", proc.stdout) is not None


def input_queue_option(help_text: str) -> bool:
    """True when `-thread_queue_size` is still an input (demuxer) option in this `ffmpeg -h full` text.

    FFmpeg 7.x documents it as "queued packets from the demuxer"; FFmpeg 9.1 made it a muxer option and refuses it
    in front of an input ("cannot be applied to input url"). When the help says nothing usable, keep the old
    behaviour and pass it."""
    m = re.search(r"^-thread_queue_size\s+(.+)$", help_text, re.MULTILINE)
    return m is None or "demuxer" in m.group(1)


@lru_cache(maxsize=None)
def has_input_thread_queue_size() -> bool:
    proc = run([tool("ffmpeg"), "-hide_banner", "-h", "full"], check=False)
    return input_queue_option((proc.stdout or "") + (proc.stderr or ""))
