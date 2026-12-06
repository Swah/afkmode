"""Find one-frame glitches (flicker, popping, an icon that jumps for a single frame) in a time range.

Screenshots and contact sheets sample a few moments, so a defect that lasts one frame is almost never caught.
This scans every frame instead. A pixel is "transient" in frame i when it differs from both frame i-1 and
frame i+1 while those two neighbours agree with each other: the signature of something that appears, vanishes
or jumps for exactly one frame. Smooth camera motion changes the neighbours too, so it scores low.

For each hit it saves a native-resolution strip of the previous, glitch and next frames around the changed
area, so a reviewer can look at exactly three frames instead of hundreds.
"""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

from . import media, sessions
from .frames import _extract_one, _record, tag

NEEDS_NUMPY = "The glitch scan needs numpy: install the 'transcribe' extra of afkmode-point-and-talk, or numpy itself."
THRESHOLD = 40          # grey levels (0-255) a pixel must jump by, against both neighbours
WORK_WIDTH = 640        # analysis resolution; strips are cut from the native frames


def _decode(rec: Path, start: float, end: float, crop: str | None, file_start: float):
    import numpy as np
    chain = ([f"crop={crop}"] if crop else []) + [f"scale={WORK_WIDTH}:-2", "format=gray", "showinfo"]
    # -t as an *input* option: as an output option it is measured against the copied (non-zero) timestamps.
    args = [media.tool("ffmpeg"), "-hide_banner", "-ss", f"{max(0.0, start):.3f}", "-t", f"{end - start:.3f}",
            "-i", str(rec), "-copyts", "-map", "0:v:0", "-vf", ",".join(chain), "-fps_mode", "passthrough",
            "-f", "rawvideo", "-"]
    proc = subprocess.run(args, capture_output=True, creationflags=media.CREATE_NO_WINDOW)
    if proc.returncode != 0:
        raise RuntimeError("ffmpeg could not decode the range:\n" + proc.stderr.decode(errors="replace")[-600:])
    err = proc.stderr.decode(errors="replace")
    times = [round(float(t) - file_start, 3) for t in re.findall(r"pts_time:\s*([-\d.]+)", err)]
    size = re.search(r"s:(\d+)x(\d+)", err)
    w, h = (int(size.group(1)), int(size.group(2))) if size else (WORK_WIDTH, None)
    frames = np.frombuffer(proc.stdout, dtype=np.uint8)
    h = h or len(frames) // (w * max(1, len(times)))
    n = len(frames) // (w * h)
    return frames[: n * w * h].reshape(n, h, w), times[:n], (w, h)


CELL = 16              # analysis pixels per grid cell when looking for the densest cluster


def _densest_cluster(mask):
    """Score a frame by its densest connected group of changed cells, not by changes scattered everywhere
    (camera motion and dithered foliage leave thin noise across the whole frame; a popping icon is compact)."""
    import numpy as np
    h, w = mask.shape
    gh, gw = h // CELL, w // CELL
    cells = mask[: gh * CELL, : gw * CELL].reshape(gh, CELL, gw, CELL).sum(axis=(1, 3))
    peak = int(cells.max())
    if peak < CELL * CELL * 0.08:        # less than 8 % of the densest cell changed: just noise
        return None
    strong = cells >= max(peak * 0.25, CELL * CELL * 0.05)
    start = np.unravel_index(int(cells.argmax()), cells.shape)
    seen, stack, members = {start}, [start], []
    while stack:
        y, x = stack.pop()
        members.append((y, x))
        for dy, dx in ((1, 0), (-1, 0), (0, 1), (0, -1)):
            ny, nx = y + dy, x + dx
            if 0 <= ny < gh and 0 <= nx < gw and strong[ny, nx] and (ny, nx) not in seen:
                seen.add((ny, nx))
                stack.append((ny, nx))
    if len(members) > gh * gw * 0.25:    # a quarter of the screen changing at once is a cut or a fade, not a glitch
        return None
    ys = [m[0] for m in members]
    xs = [m[1] for m in members]
    count = int(sum(cells[y, x] for y, x in members))
    return count, (min(xs) * CELL, min(ys) * CELL, (max(xs) + 1) * CELL, (max(ys) + 1) * CELL)


def find(session: Path, start: float, end: float, crop: str | None = None, top: int = 6,
         threshold: int = THRESHOLD) -> dict:
    try:
        import numpy as np
    except ImportError as exc:
        raise RuntimeError(NEEDS_NUMPY) from exc
    from PIL import Image, ImageDraw

    rec = sessions.recording_file(session)
    if not rec:
        raise FileNotFoundError(f"No recording in {session}")
    if end - start > 120:
        raise ValueError("Scan at most 2 minutes at a time; narrow the range around the remark.")
    tl = media.timeline(rec)
    native_w = tl["video"][0]["width"]
    stack, times, (w, h) = _decode(rec, start, end, crop, tl["file_start"])
    if len(stack) < 3:
        raise RuntimeError(f"Only {len(stack)} frames decoded between {start:.3f}s and {end:.3f}s; check the range.")

    # Screen capture repeats frames when nothing changed; compare distinct frames only.
    keep = [0] + [i for i in range(1, len(stack)) if np.any(stack[i] != stack[i - 1])]
    stack, times = stack[keep], [times[i] for i in keep]

    hits = []
    for i in range(1, len(stack) - 1):
        a, b, c = (stack[i - 1].astype(np.int16), stack[i].astype(np.int16), stack[i + 1].astype(np.int16))
        transient = (np.minimum(np.abs(b - a), np.abs(b - c)) > threshold) & (np.abs(c - a) <= threshold // 2)
        if int(transient.sum()) < 12:
            continue
        cluster = _densest_cluster(transient)
        if cluster is None:
            continue
        count, box = cluster
        hits.append({"i": i, "t": times[i], "prev_t": times[i - 1], "next_t": times[i + 1], "pixels": count,
                     "box": box})

    # Strongest first, at most one hit per 0.2 s so one glitch does not fill the list.
    chosen = []
    for hit in sorted(hits, key=lambda x: -x["pixels"]):
        if all(abs(hit["t"] - c["t"]) > 0.2 for c in chosen):
            chosen.append(hit)
        if len(chosen) >= top:
            break
    chosen.sort(key=lambda x: x["t"])

    # Map the analysis box back to native pixels and save prev | glitch | next strips.
    scale = (int(crop.split(":")[0]) if crop else native_w) / w
    off_x, off_y = (int(crop.split(":")[2]), int(crop.split(":")[3])) if crop else (0, 0)
    name = f"glitches_{tag(start)}-{tag(end)}" + (f"_crop{crop.replace(':', 'x')}" if crop else "")
    folder = session / "frames" / name
    folder.mkdir(parents=True, exist_ok=True)
    native_h = tl["video"][0]["height"]
    results = []
    for n, hit in enumerate(chosen, 1):
        x0, y0, x1, y1 = hit["box"]
        pad = 60
        bx0 = max(0, int(x0 * scale) + off_x - pad)
        by0 = max(0, int(y0 * scale) + off_y - pad)
        bw = min(int((x1 - x0) * scale) + 2 * pad, 900, native_w - bx0)
        bh = min(int((y1 - y0) * scale) + 2 * pad, 600, native_h - by0)
        box = f"{bw}:{bh}:{bx0}:{by0}"
        panels = []
        for label, t in (("before", hit["prev_t"]), ("GLITCH", hit["t"]), ("after", hit["next_t"])):
            out = folder / f"hit{n}_{tag(t)}_{label.lower()}.png"
            _extract_one(rec, tl["file_start"], t, out, None, box)
            panels.append((label, t, out))
        ims = [Image.open(p).convert("RGB") for _, _, p in panels]
        strip = Image.new("RGB", (sum(i.width for i in ims) + 20, max(i.height for i in ims) + 34), (24, 24, 24))
        draw = ImageDraw.Draw(strip)
        x = 0
        for (label, t, _), im in zip(panels, ims):
            draw.text((x + 6, 8), f"{label}  {t:.3f}s", fill=(255, 80, 80) if label == "GLITCH" else (230, 230, 230))
            strip.paste(im, (x, 34))
            x += im.width + 10
        strip_path = folder / f"hit{n}_{tag(hit['t'])}_strip.png"
        strip.save(strip_path)
        for im in ims:
            im.close()
        results.append({"time": hit["t"], "pixels_changed_for_one_frame": hit["pixels"],
                        "native_box": box, "strip": str(strip_path)})
    summary = {"range": [start, end], "frames_scanned": len(stack), "candidates": len(hits), "hits": results,
               "note": "Hits are one-frame changes; check each strip. Some can be legitimate (a particle, a blink)."}
    _record(session, {"mode": "glitches", **summary})
    return summary
