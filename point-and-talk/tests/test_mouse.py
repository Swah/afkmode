"""Cursor log lookups: position at a time, clicks around it, ranges, crop conversion, missing logs, the ring.

No ffmpeg or desktop needed: the sessions here are a session.json and a hand-written mouse.csv.
"""

from __future__ import annotations

import io
import json
from contextlib import redirect_stderr
from pathlib import Path

import pytest

from afkmode_talk import mouse
from afkmode_talk.cli import main as cli


def assert_eq(a, b):
    assert a == b


def assert_in(a, b):
    assert a in b


def assert_notin(a, b):
    assert a not in b


# Log times are seconds since ffmpeg's t0; the file starts 1.2 s later, so file time = log time - 1.2.
CSV = """t,x,y,buttons
0.900,10,20,0
1.700,100,200,0
2.000,110,210,1
2.150,110,210,0
4.200,500,300,2
4.900,700,320,2
5.000,700,320,0
6.000,1919,1079,0
6.500,2500,-40,0
7.000,300,
"""   # the last line is cut, as after a crash


def _session(work: Path, name: str, csv: str | None = CSV, file_start: float = 1.2) -> Path:
    s = work / name
    s.mkdir(parents=True, exist_ok=True)
    rec = {"file": "recording.mkv",
           "timeline": {"file_start": file_start, "duration": 10.0, "video": [{"width": 1920, "height": 1080}]}}
    if csv is not None:
        rec["mouse"] = {"file": "mouse.csv", "coords": "video pixels", "origin": [0, 0], "origin_source": "test"}
        (s / "mouse.csv").write_text(csv, encoding="ascii")
    (s / "session.json").write_text(json.dumps({"session_id": name, "recording": rec}), encoding="utf-8")
    return s


class TestMouseLookup:
    @pytest.fixture(autouse=True)
    def _setup(self, tmp_path):
        self.work = tmp_path
        self.track = mouse.Track(mouse.read_csv(_session(tmp_path, "plain") / "mouse.csv"), offset=1.2,
                                 frame_size=(1920, 1080))

    def test_header_and_cut_line_are_skipped(self):
        rows = mouse.read_csv(self.work / "plain" / "mouse.csv")
        assert_eq(len(rows), 9)
        assert_eq(rows[0], (0.9, 10, 20, 0))

    def test_position_is_the_last_sample_at_or_before_t(self):
        assert_eq(self.track.at(0.5)["x"], 100)            # log 1.7 -> file 0.5, exact hit
        p = self.track.at(2.0)                                     # log 3.2: last sample was log 2.15
        assert_eq((p["x"], p["y"], p["buttons"], p["sample_t"]), (110, 210, [], 0.95))
        assert_eq(self.track.at(3.4)["buttons"], ["right"])  # log 4.6: right button held
        assert (self.track.at(4.8)["in_frame"])            # 1919,1079 is the last pixel
        assert not (self.track.at(5.5)["in_frame"])           # cursor on another monitor
        early = self.track.at(-0.5)
        assert early["x"] is None
        assert_in("before the first", early["note"])

    def test_clicks_in_a_window(self):
        clicks = self.track.clicks(0.0, 2.0, ref=1.0)
        assert_eq([(c["button"], c["t"], c["dt"]) for c in clicks], [("left", 0.8, -0.2)])
        assert_eq(clicks[0]["held_s"], 0.15)
        assert_notin("drag_to", clicks[0])
        right = self.track.clicks(2.5, 4.0)[0]
        assert_eq((right["button"], right["x"], right["y"], right["held_s"]), ("right", 500, 300, 0.8))
        assert_eq(right["drag_to"], [700, 320])
        assert_eq(self.track.clicks(4.0, 9.0), [])

    def test_crop_converts_positions(self):
        cropped = mouse.Track(mouse.read_csv(self.work / "plain" / "mouse.csv"), offset=1.2, frame_size=(1920, 1080),
                              crop="1280:720:320:180")
        p = cropped.at(3.4)
        assert_eq((p["x"], p["y"], p["in_frame"]), (180, 120, True))
        assert not (cropped.at(0.5)["in_frame"])             # 100,200 is left of the crop
        assert_eq(cropped.clicks(2.5, 4.0)[0]["drag_to"], [380, 140])
        with pytest.raises(ValueError):
            mouse.parse_crop("iw/2:ih:0:0")

    def test_range_samples_are_thinned(self):
        every = self.track.samples(0.0, 5.0, every=0.25)
        assert_eq(every[0], {"t": 0.0, "x": 10, "y": 20, "in_frame": True, "buttons": []})  # at --from
        assert_in(0.8, [s["t"] for s in every])                                 # button change kept
        assert_eq(every[-1]["t"], 4.8)                                       # last sample in range
        assert_eq(len(self.track.samples(0.0, 5.0, every=0)), 1 + 7)         # every logged sample
        thinned = self.track.samples(0.0, 1.0, every=1.0)
        assert_eq([s["t"] for s in thinned], [0.0, 0.8, 0.95])               # 0.5 dropped, clicks kept

    def test_query_uses_the_file_timeline(self):
        result = mouse.query(self.work / "plain", times=[2.0], window=3.0, start=0.0, end=1.0)
        assert_eq(result["log_offset_s"], 1.2)
        assert_eq(result["video_size"], [1920, 1080])
        at = result["at"][0]
        assert_eq((at["x"], at["y"]), (110, 210))
        assert_eq([c["button"] for c in at["clicks"]], ["left", "right"])
        assert_eq(len(result["range"]["clicks"]), 1)

    def test_missing_log_is_a_clear_message(self):
        s = _session(self.work, "imported", csv=None)
        with pytest.raises(mouse.NoMouseLog) as ctx:
            mouse.query(s, times=[1.0])
        assert_in("No mouse log", str(ctx.value))
        err = io.StringIO()
        with redirect_stderr(err):
            rc = cli(["mouse", str(s), "-t", "00:01.0"])
        assert_eq(rc, 1)
        assert_in("No mouse log", err.getvalue())
        assert_notin("Traceback", err.getvalue())

    def test_ring_is_drawn_at_the_cursor(self):
        from PIL import Image
        path = self.work / "ring.png"
        Image.new("RGB", (100, 100), (40, 80, 40)).save(path)
        mouse.draw_ring(path, 50, 50, held=False, radius=18)
        with Image.open(path) as im:
            assert_eq(im.getpixel((50, 50)), (40, 80, 40))      # the hotspot itself stays visible
            assert_eq(im.getpixel((68, 50)), (255, 220, 0))     # yellow on the ring


