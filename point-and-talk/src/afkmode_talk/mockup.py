"""Mockups of a proposed fix for the Triage Board, as a picture or a short looping GIF.

An agent writes a small HTML page (usually a frame as the background, with the new element drawn over it in HTML, CSS or
SVG) and this module photographs it in a headless browser. A moving fix is the same page with CSS or SVG animations:
the page is loaded once per GIF frame in a grid, each copy stopped at its own moment, and one screenshot of the grid is
cut up. So an animation takes about as long as a still, and needs no recording.
"""

from __future__ import annotations

import html
import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from .triage import ID_RE, IMAGE_DIR

MAX_FRAMES = 60
MAX_SIDE = 16000                                  # the largest screenshot a browser takes reliably
MARGIN = 200                                      # headless browsers keep some of the window for themselves

# Stops every animation of one copy of the page at a time in milliseconds.
FREEZE = """<script>addEventListener('load', () => { const t = %d;
document.getAnimations().forEach(a => { a.pause(); a.currentTime = t; });
document.querySelectorAll('svg').forEach(s => { s.pauseAnimations(); s.setCurrentTime(t / 1000); }); });</script>"""

# Picks an option of a page that is also a finding's preview, the way the Triage Board does.
PICK = "<script>addEventListener('load', () => postMessage({option: %s, amounts: {}}, '*'));</script>"


def _browser() -> str:
    roots = [os.environ.get(k) for k in ("ProgramFiles", "ProgramFiles(x86)", "LOCALAPPDATA")]
    for tail in ("Google/Chrome/Application/chrome.exe", "Microsoft/Edge/Application/msedge.exe"):
        for root in roots:
            if root and (Path(root) / tail).is_file():
                return str(Path(root) / tail)
    for name in ("google-chrome", "chromium", "chrome", "msedge"):
        if found := shutil.which(name):
            return found
    raise RuntimeError("No Chrome or Edge found to render the mockup.")


def _photograph(page: Path, out: Path, width: int, height: int, work: Path) -> None:
    done = subprocess.run(
        [_browser(), "--headless=new", "--disable-gpu", "--hide-scrollbars", "--mute-audio", "--no-first-run",
         "--force-device-scale-factor=1", "--allow-file-access-from-files", f"--user-data-dir={work / 'profile'}",
         f"--window-size={width + MARGIN},{height + MARGIN}", "--virtual-time-budget=4000", f"--screenshot={out}",
         page.as_uri()], capture_output=True, text=True, errors="replace", timeout=90)
    if not out.is_file():
        raise RuntimeError("The browser took no picture of the mockup: " + done.stderr[-400:])


def render(session: Path, fid: str, source: Path, option: str | None = None, width: int = 800, height: int = 500,
           seconds: float = 0, fps: int = 10) -> dict:
    """Photograph ``source`` into ``triage/<id>_fix.png``, or ``triage/<id>_<option>.png`` for one option; with
    ``seconds``, a looping ``.gif`` of that length. Links in the page are relative to its own folder."""
    from PIL import Image

    for name in (fid, option):
        if name and not ID_RE.match(name):
            raise ValueError(f"{name!r}: use the finding or option id (letters, digits, '.', '_' or '-')")
    count = max(1, round(seconds * fps)) if seconds else 1
    if count > MAX_FRAMES:
        raise ValueError(f"{count} frames; keep it to {MAX_FRAMES} (a shorter loop, or a lower --fps)")
    columns = min(count, max(1, MAX_SIDE // 4 // width))
    rows = -(-count // columns)
    if rows * height > MAX_SIDE:
        raise ValueError("Too many large frames; lower --width, --height or --fps")
    base = f'<base href="{html.escape(source.resolve().parent.as_uri())}/">'
    text = source.read_text(encoding="utf-8") + (PICK % json.dumps(option) if option else "")
    out_dir = session / IMAGE_DIR
    out_dir.mkdir(exist_ok=True)
    out = out_dir / f"{fid}_{option or 'fix'}.{'gif' if seconds else 'png'}"
    with tempfile.TemporaryDirectory(prefix="afkmode-mockup-", ignore_cleanup_errors=True) as tmp:
        work = Path(tmp)
        cells = "".join(
            f'<iframe scrolling="no" srcdoc="{html.escape(base + text + (FREEZE % (n * 1000 / fps) if seconds else ""))}">'
            "</iframe>" for n in range(count))
        page = work / "grid.html"
        page.write_text(
            f"<!doctype html><meta charset=utf-8><style>body{{margin:0;font-size:0;width:{columns * width}px}}"
            f"iframe{{border:0;width:{width}px;height:{height}px}}</style>{cells}", encoding="utf-8")
        _photograph(page, work / "grid.png", columns * width, rows * height, work)
        with Image.open(work / "grid.png") as grid:
            frames = [grid.convert("RGB").crop((n % columns * width, n // columns * height,
                                                (n % columns + 1) * width, (n // columns + 1) * height))
                      for n in range(count)]
    if seconds:
        frames[0].save(out, save_all=True, append_images=frames[1:], duration=round(1000 / fps), loop=0, optimize=True)
    else:
        frames[0].save(out)
    return {"id": fid, "image": out.relative_to(session).as_posix(), "frames": count, "bytes": out.stat().st_size}
