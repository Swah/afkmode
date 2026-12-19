"""Frame extraction on demand: exact single frames, ranges, labelled contact sheets and short clips.

Times are seconds on the recording's file timeline, the same base as transcript.json. Each output records the
timestamp of the frame actually decoded (from ffmpeg's showinfo), which can differ from the request by up to one
frame interval. Output file names derive only from the request, so repeating a command gives the same paths.
Nothing here runs automatically: the reviewing agent decides which moments are worth looking at.
"""

from __future__ import annotations

import json
import re
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from . import media, sessions

TIME_RE = re.compile(r"^(?:(\d+):)?(?:(\d+):)?(\d+(?:\.\d+)?)$")


def parse_time(text: str | float) -> float:
    """Accept 75, 75.25, 1:15.25 or 0:01:15.25 (the transcript's [mm:ss.s] format pastes directly)."""
    if isinstance(text, (int, float)):
        return float(text)
    text = text.strip().strip("[]")
    m = TIME_RE.match(text)
    if not m:
        raise ValueError(f"Not a time: {text!r} (use seconds like 75.2 or mm:ss.s like 01:15.2)")
    a, b, s = m.groups()
    if b is not None:          # h:m:s
        return int(a) * 3600 + int(b) * 60 + float(s)
    if a is not None:          # m:s
        return int(a) * 60 + float(s)
    return float(s)


def tag(t: float) -> str:
    return f"{t:09.3f}"        # 00012.500: sorts correctly and is stable across runs


def _bounds(rec: Path) -> tuple[dict, float, float]:
    tl = media.timeline(rec)
    if not tl["video"]:
        raise RuntimeError("The recording has no video track.")
    fps = tl["video"][0].get("fps") or 30.0
    duration = tl["duration"] or 0.0
    last = max(0.0, duration - 1.0 / fps)
    return tl, fps, last


def _extract_one(rec: Path, file_start: float, t: float, out: Path, width: int | None,
                 crop: str | None = None) -> float | None:
    chain = [f"crop={crop}"] if crop else []
    if width:
        chain.append(f"scale={width}:-2:flags=lanczos")
    vf = ",".join(chain + ["showinfo"])
    proc = media.run([media.tool("ffmpeg"), "-hide_banner", "-y", "-ss", f"{t:.3f}", "-i", str(rec), "-copyts",
                      "-map", "0:v:0", "-frames:v", "1", "-vf", vf, str(out)], check=False)
    pick = 0   # showinfo can log a second, unused frame after the one written; the first is the one saved
    if proc.returncode != 0 or not out.exists() or out.stat().st_size == 0:
        # Past the real end of the video (durations in headers can overshoot): take the last decodable frame.
        proc = media.run([media.tool("ffmpeg"), "-hide_banner", "-y", "-sseof", "-1.5", "-i", str(rec), "-copyts",
                          "-map", "0:v:0", "-vf", vf, "-update", "1", str(out)], check=False)
        if proc.returncode != 0 or not out.exists() or out.stat().st_size == 0:
            raise RuntimeError(f"Could not extract a frame at {t:.3f}s:\n" + "\n".join(proc.stderr.splitlines()[-5:]))
        pick = -1  # with -update 1 the file keeps the last frame
    found = re.findall(r"pts_time:\s*([-\d.]+)", proc.stderr)
    return round(float(found[pick]) - file_start, 3) if found else None


def _record(session: Path, entry: dict) -> None:
    folder = session / "frames"
    folder.mkdir(exist_ok=True)
    with (folder / "manifest.jsonl").open("a", encoding="utf-8") as fh:
        fh.write(json.dumps({"at": sessions.now_iso(), **entry}, ensure_ascii=False) + "\n")


def extract(session: Path, times: list[float], width: int | None = None, fmt: str = "png",
            subdir: str | None = None, crop: str | None = None, mark_cursor: bool = False,
            mark_input: bool = False) -> list[dict]:
    """crop uses ffmpeg's W:H:X:Y, e.g. 1280:720:320:180, to keep unrelated desktop content out of evidence.
    mark_cursor rings the logged cursor position (mouse.csv) on each image and adds it to the JSON."""
    rec = sessions.recording_file(session)
    if not rec:
        raise FileNotFoundError(f"No recording in {session}")
    tl, _fps, last = _bounds(rec)
    track = None
    if mark_cursor:
        from . import mouse
        track, _info = mouse.load(session, crop)          # raises a clear error when there is no mouse log
        base_w = track.frame[0] if track.frame else tl["video"][0].get("width")
        scale = (width / base_w) if (width and base_w) else 1.0
    inputs = None
    if mark_input:
        from . import input_track
        inputs, _info = input_track.load(session)
    folder = session / "frames" / (subdir or "")
    folder.mkdir(parents=True, exist_ok=True)
    jobs = []
    for req in times:
        t = min(max(req, 0.0), last)
        suffix = ((f"_crop{crop.replace(':', 'x')}" if crop else "") + (f"_w{width}" if width else "")
                  + ("_cursor" if mark_cursor else "") + ("_input" if mark_input else ""))
        jobs.append((req, t, folder / f"frame_{tag(req)}{suffix}.{fmt}"))

    def work(job):
        req, t, out = job
        actual = _extract_one(rec, tl["file_start"], t, out, width, crop)
        item = {"requested": round(req, 3), "actual": actual, "path": str(out)}
        if t != req:
            item["clamped_to"] = round(t, 3)
        if actual is not None and abs(actual - t) > 0.5:
            item["note"] = "requested time is past the last frame; this is the last frame of the recording"
        if track is not None:
            from . import mouse
            pos = track.at(actual if actual is not None else t)
            item["cursor"] = {k: pos.get(k) for k in ("sample_t", "x", "y", "buttons", "in_frame", "note")
                              if k in pos}
            if pos.get("x") is not None and pos.get("in_frame", True):
                mouse.draw_ring(out, pos["x"] * scale, pos["y"] * scale, bool(pos["buttons"]),
                                radius=max(8, round(18 * scale)))
        if inputs is not None:
            item["input"] = inputs.held_at(actual if actual is not None else t)
            _input_caption(out, input_track.captions(item["input"]))
        return item

    with ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(work, jobs))
    _record(session, {"mode": "frames", "items": results})
    return results


def most_used_crop(session: Path) -> str | None:
    """The crop (W:H:X:Y) the session's extracted frames used most, from their manifest, or None. A tool that
    grabs more frames of the session (the Triage Desk) uses it so they match the review's evidence."""
    manifest = session / "frames" / "manifest.jsonl"
    if not manifest.is_file():
        return None
    counts: dict[str, int] = {}
    for m in re.finditer(r"_crop(\d+)x(\d+)x(\d+)x(\d+)", manifest.read_text(encoding="utf-8", errors="replace")):
        crop = ":".join(m.groups())
        counts[crop] = counts.get(crop, 0) + 1
    return max(counts, key=counts.get) if counts else None


def range_times(start: float, end: float, fps: float | None = None, count: int | None = None) -> list[float]:
    if end < start:
        start, end = end, start
    if count:
        if count == 1:
            return [round(start, 3)]
        step = (end - start) / (count - 1)
        return [round(start + i * step, 3) for i in range(count)]
    step = 1.0 / (fps or 2.0)
    n = int((end - start) / step + 1e-6) + 1
    if n > 300:
        raise ValueError(f"{n} frames requested; narrow the range or lower --fps (max 300).")
    return [round(start + i * step, 3) for i in range(n)]


def extract_range(session: Path, start: float, end: float, fps: float, width: int | None = None,
                  crop: str | None = None, mark_cursor: bool = False) -> list[dict]:
    times = range_times(start, end, fps=fps)
    return extract(session, times, width=width, crop=crop, subdir=f"range_{tag(start)}-{tag(end)}_{fps:g}fps",
                   mark_cursor=mark_cursor)


def sheet(session: Path, times: list[float], cols: int | None = None, thumb_width: int = 640,
          title: str | None = None, name: str | None = None, crop: str | None = None,
          mark_cursor: bool = False, mark_input: bool = False) -> dict:
    """A labelled grid of frames: cheap for an agent to read in one image, still legible for large UI text."""
    from PIL import Image, ImageDraw

    from .transcribe import fmt_time

    sub = name or (f"sheet_{tag(times[0])}-{tag(times[-1])}_n{len(times)}"
                   + (f"_crop{crop.replace(':', 'x')}" if crop else "")    # a cropped sheet must not overwrite
                   + ("_cursor" if mark_cursor else "") + ("_input" if mark_input else ""))
    items = extract(session, times, subdir=sub + "_frames", crop=crop, mark_cursor=mark_cursor, mark_input=mark_input)
    cols = cols or (3 if len(items) <= 9 else 4)
    rows = (len(items) + cols - 1) // cols
    thumbs = []
    for it in items:
        im = Image.open(it["path"]).convert("RGB")
        h = round(im.height * thumb_width / im.width)
        thumbs.append(im.resize((thumb_width, h), Image.LANCZOS))
    th = max(t.height for t in thumbs)
    label_h, pad, head = 30, 6, (36 if title else 0)
    sheet_img = Image.new("RGB", (cols * (thumb_width + pad) + pad, head + rows * (th + label_h + pad) + pad), (24, 24, 24))
    draw = ImageDraw.Draw(sheet_img)
    font = _font(20)
    if title:
        draw.text((pad + 4, 8), title, fill=(255, 255, 255), font=font)
    for i, (it, im) in enumerate(zip(items, thumbs)):
        x = pad + (i % cols) * (thumb_width + pad)
        y = head + pad + (i // cols) * (th + label_h + pad)
        shown = it["actual"] if it["actual"] is not None else it["requested"]
        draw.rectangle([x, y, x + thumb_width, y + label_h], fill=(0, 0, 0))
        draw.text((x + 6, y + 4), f"#{i + 1}  {fmt_time(shown)}  ({shown:.3f}s)", fill=(255, 230, 90), font=font)
        sheet_img.paste(im, (x, y + label_h))
    out = session / "frames" / f"{sub}.png"
    sheet_img.save(out, optimize=True)
    result = {"sheet": str(out), "frames": items, "columns": cols}
    _record(session, {"mode": "sheet", **result})
    return result


def _input_caption(path: Path, captions: list[str]) -> None:
    from PIL import Image, ImageDraw

    with Image.open(path) as source:
        frame = source.convert("RGB")
    pad = max(2, frame.width // 100)
    size = max(8, round(frame.width / 44))
    font = _font(size)
    rows = []
    for caption in captions:
        line = ""
        for word in caption.split():
            candidate = f"{line} {word}" if line else word
            if line and font.getlength(candidate) > frame.width - 2 * pad:
                rows.append(line)
                line = word
            else:
                line = candidate
        rows.append(line)
    gap = round(size * 1.4)
    image = Image.new("RGB", (frame.width, frame.height + len(rows) * gap + 2 * pad), (0, 0, 0))
    image.paste(frame)
    draw = ImageDraw.Draw(image)
    for i, row in enumerate(rows):
        draw.text((pad, frame.height + pad + i * gap), row, fill=(255, 255, 255), font=font)
    image.save(path)


def _font(size: int):
    from PIL import ImageFont
    for candidate in ("C:/Windows/Fonts/segoeui.ttf", "C:/Windows/Fonts/arial.ttf", "DejaVuSans.ttf"):
        try:
            return ImageFont.truetype(candidate, size)
        except OSError:
            continue
    return ImageFont.load_default()


def clip(session: Path, start: float, end: float, with_audio: bool = True, width: int | None = None) -> dict:
    rec = sessions.recording_file(session)
    if not rec:
        raise FileNotFoundError(f"No recording in {session}")
    tl, _fps, last = _bounds(rec)
    start, end = max(0.0, min(start, end)), min(max(start, end), (tl["duration"] or last))
    if end - start > 120:
        raise ValueError("Clips are limited to 2 minutes; the original recording stays the source of truth.")
    out = session / "frames" / f"clip_{tag(start)}-{tag(end)}.mp4"
    out.parent.mkdir(exist_ok=True)
    args = [media.tool("ffmpeg"), "-hide_banner", "-loglevel", "error", "-y", "-ss", f"{start:.3f}", "-i", str(rec),
            "-t", f"{end - start:.3f}", "-map", "0:v:0"]
    if with_audio and tl["audio"]:
        args += ["-map", "0:a:0", "-c:a", "aac", "-b:a", "128k"]
    if width:
        args += ["-vf", f"scale={width}:-2"]
    args += ["-c:v", "libx264", "-preset", "veryfast", "-crf", "20", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
             str(out)]
    media.run(args)
    result = {"clip": str(out), "start": round(start, 3), "end": round(end, 3)}
    _record(session, {"mode": "clip", **result})
    return result
