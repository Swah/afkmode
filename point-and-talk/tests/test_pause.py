"""Pause and resume through the real recorder host, with synthetic wall-clock FFmpeg inputs instead of the screen."""

from __future__ import annotations

import json
import threading
import time

from afkmode_talk import config as cfgmod
from afkmode_talk import media, mouse, recorder, sessions
from afkmode_talk import platform as plat
from afkmode_talk.platform.base import Capture
from afkmode_talk.platform.unsupported import UnsupportedBackend

from conftest import needs_ffmpeg


class FakeLogger:
    """Writes a cursor row when logging starts and again on resume, as the real logger does; nothing while paused."""

    def __init__(self, path, t0):
        self.path, self.t0 = path, t0
        self.path.write_text(mouse.HEADER + "\n", encoding="ascii")
        self.resume()

    def resume(self):
        with open(self.path, "a", encoding="ascii") as fh:
            fh.write(f"{time.time() - self.t0:.3f},10,20,0\n")

    def pause(self):
        pass

    def stop(self):
        return {"rows": 2, "polls": 2}


class SyntheticCapture(Capture):
    """lavfi video and audio paced like live devices and stamped with the wall clock, with the recorder's -copyts."""

    def build_args(self, cfg, out, t0):
        live = ["-use_wallclock_as_timestamps", "1", "-f", "lavfi", "-i"]
        args = [media.tool("ffmpeg"), "-hide_banner", "-nostats", "-loglevel", "info", "-y",
                *live, "testsrc2=size=160x120:rate=10,realtime", *live, "sine=sample_rate=16000,arealtime",
                "-map", "0:v", "-map", "1:a", "-copyts", "-output_ts_offset", f"-{t0:.3f}",
                "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-g", "20", "-pix_fmt", "yuv420p",
                "-c:a", "flac", "-metadata:s:a:0", "title=mic", str(out)]
        return args, {"backend": "synthetic", "mic_device": "sine", "mic_track": 0, "fps": 10,
                      "ffmpeg_t0_unix": round(t0, 3)}

    def start_cursor_log(self, cfg, session, settings, t0, dpi):
        return {"file": mouse.FILE, "origin": [0, 0]}, FakeLogger(session / mouse.FILE, t0)


def _wait_state(session, state, timeout=20.0):
    deadline = time.time() + timeout
    while time.time() < deadline and sessions.status(session).get("state") != state:
        time.sleep(0.05)
    assert sessions.status(session).get("state") == state


def _event(path, name):
    with open(path, "a", encoding="utf-8") as fh:
        fh.write(json.dumps({"t": time.time(), "event": name}) + "\n")


@needs_ffmpeg
def test_paused_time_is_left_out_of_the_joined_recording(sessions_dir, profile, tmp_path):
    events = tmp_path / "events.jsonl"
    profile({"talk": {"auto_process": False, "events": {"file": str(events)}}})
    backend = UnsupportedBackend("test")
    backend.is_supported, backend.capture = True, SyntheticCapture()
    plat.set_backend(backend)
    cfg = cfgmod.load()
    assert recorder.pause_toggle(cfg) == "idle"             # nothing recording: the hotkey does nothing

    session = sessions.new_session_dir(sessions_dir, None)
    sessions.write_json(session / "session.json", {"schema": 1, "project": {"name": None}, "recording": None})
    sessions.set_status(session, "starting")
    result = {}
    worker = threading.Thread(target=lambda: result.update(code=recorder.host(session)))
    worker.start()
    try:
        _wait_state(session, "recording")
        time.sleep(0.6)
        _event(events, "first")
        time.sleep(0.6)
        assert recorder.pause_toggle(cfg) == "paused"
        time.sleep(0.8)
        _event(events, "while paused")                      # must not reach events.jsonl
        time.sleep(1.2)
        assert recorder.pause_toggle(cfg) == "resumed"
        resumed = time.time()
        time.sleep(0.6)
        _event(events, "second")
        time.sleep(0.6)
        assert recorder.pause_toggle(cfg) == "paused"
        recorder.stop(cfg)                                  # stop while paused keeps everything recorded
    finally:
        if worker.is_alive():
            (session / recorder.STOP_REQUEST).write_text("stop", encoding="utf-8")
        worker.join(60)
    assert result.get("code") == 0

    states = [h["state"] for h in sessions.status(session)["history"]]
    assert states.count("paused") == 2 and states.count("recorded") == 1 and states[-1] == "recorded"
    assert (session / "recording.mkv").is_file() and not (session / "segments").exists()
    rec = sessions.read_json(session / "session.json")["recording"]
    assert len(rec["active_intervals"]) == 2 and rec["pauses"][-1]["stopped_while_paused"]
    wall = rec["ended_at_unix"] - rec["started_at_unix"]
    assert 1.5 < rec["duration_s"] < wall - 1.0 and rec["paused_s"] > 2.0  # the 2 s pause is not in the file
    tl = media.timeline(session / "recording.mkv")
    assert abs(tl["audio"][0]["duration"] - tl["video"][0]["duration"]) < 0.5  # audio follows video across the join

    # Events and cursor rows are on the joined file's timeline: paused ones dropped, later ones moved back.
    out = [json.loads(line) for line in (session / "events.jsonl").read_text(encoding="utf-8").splitlines()]
    assert [e["event"] for e in out] == ["first", "second"]
    second = out[1]
    assert 0 < out[0]["video_s"] < second["video_s"] < rec["duration_s"]
    assert second["video_s"] < second["t"] - rec["started_at_unix"] - 1.5
    track, _ = mouse.load(session)
    assert len(track.rows) == 2
    assert 0 < track.rows[1][0] < min(resumed - rec["started_at_unix"] - 1.5, rec["duration_s"])
    assert recorder.pause_toggle(cfg) == "idle"
