"""Units that need no recording: time parsing, utterances, suspect flags, JSON, glitch scan, claims, general sessions."""

from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path

import pytest

from afkmode_talk import config as cfgmod
from afkmode_talk import frames, media, sessions, transcribe

from conftest import require_ffmpeg


def test_parse_time():
    assert frames.parse_time("75.25") == 75.25
    assert frames.parse_time("01:15.2") == 75.2
    assert frames.parse_time("[01:15.2]") == 75.2
    assert frames.parse_time("0:01:15.25") == 75.25
    with pytest.raises(ValueError):
        frames.parse_time("soon")


def test_range_times():
    assert frames.range_times(10, 11, fps=4) == [10.0, 10.25, 10.5, 10.75, 11.0]
    assert frames.range_times(8, 16, count=9)[1] == 9.0
    with pytest.raises(ValueError):
        frames.range_times(0, 1000, fps=30)


def test_utterances_split_at_pauses():
    def w(s, e, t, p=0.9):
        return {"start": s, "end": e, "word": t, "probability": p}
    seg = {"start": 3.0, "end": 127.7, "text": "a b c d",
           "words": [w(3.0, 3.2, " a"), w(83.4, 83.8, " b"), w(83.9, 84.1, " c"), w(126.6, 127.7, " d")]}
    assert transcribe._utterances(seg) == [(3.0, 3.2, "a"), (83.4, 84.1, "b c"), (126.6, 127.7, "d")]


def test_suspect_flags():
    ok = {"start": 1, "end": 3, "text": "Bug here.", "avg_logprob": -0.24, "words": [{"probability": 0.9}]}
    assert not transcribe.is_suspect(ok)
    assert transcribe.is_suspect(dict(ok, text="Thank you."))
    assert transcribe.is_suspect(dict(ok, avg_logprob=-0.99))


def test_json_accepts_numpy_scalars(tmp_path):
    # A numpy.bool reaching json.dumps must not fail a long session at save time.
    np = pytest.importorskip("numpy")
    path = tmp_path / "numpy.json"
    sessions.write_json(path, {"flag": np.bool_(True), "p": np.float32(0.25), "n": np.int64(3)})
    assert json.loads(path.read_text(encoding="utf-8")) == {"flag": True, "p": 0.25, "n": 3}


def test_glitch_detector_finds_a_one_frame_pop(tmp_path):
    require_ffmpeg()
    pytest.importorskip("numpy")
    from afkmode_talk import glitches
    # A box pans smoothly; a small square shows for exactly one frame (frame 45 = 1.5 s at 30 fps).
    s = tmp_path / "glitch-session"
    s.mkdir()
    (s / "session.json").write_text("{}", encoding="utf-8")
    vf = ("color=c=0x406040:s=640x360:r=30:d=3,drawbox=x='20+t*60':y=150:w=80:h=60:c=0xd0a070:t=fill,"
          "drawbox=x=500:y=40:w=24:h=24:c=white:t=fill:enable='eq(n,45)'")
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", vf,
                    "-c:v", "libx264", "-crf", "12", "-pix_fmt", "yuv420p", "-g", "30", str(s / "recording.mkv")],
                   check=True)
    result = glitches.find(s, 0.0, 3.0)
    assert result["hits"], result
    best = max(result["hits"], key=lambda h: h["pixels_changed_for_one_frame"])
    assert abs(best["time"] - 1.5) <= 0.04
    assert Path(best["strip"]).exists()
    assert len(result["hits"]) == 1, result["hits"]       # the smoothly moving box is not a glitch


def test_failed_transcription_is_recorded(tmp_path):
    require_ffmpeg()
    s = tmp_path / "broken-session"
    s.mkdir()
    (s / "session.json").write_text("{}", encoding="utf-8")
    (s / "recording.mkv").write_bytes(b"not a video")
    sessions.set_status(s, "recorded")
    with pytest.raises(Exception):
        transcribe.process(s, cfgmod.load())
    st = sessions.status(s)
    assert st["state"] == "failed"
    assert "recording is intact" in st["error"]


def test_input_queue_option_follows_ffmpeg_help():
    ffmpeg7 = "-thread_queue_size  set the maximum number of queued packets from the demuxer\n"
    ffmpeg9 = "-thread_queue_size  set the maximum number of queued packets per stream on the muxer\n"
    assert media.input_queue_option(ffmpeg7) is True
    assert media.input_queue_option(ffmpeg9) is False
    assert media.input_queue_option("") is True  # unknown help: keep the old behaviour


def test_overlay_mic_line(tmp_path):
    from afkmode_talk.platform import windows_overlay as ov
    assert ov.mic_text("Headset (Peanut AirPod - Find My)") == "Mic: Headset (Peanut AirPod - Find My)"
    long = ov.mic_text("x" * 80)
    assert long.startswith("Mic: ") and long.endswith("…") and len(long) == len("Mic: ") + ov.MIC_CHARS
    assert ov.mic_text(None) == "Mic: first microphone"
    assert ov.recorded_mic(tmp_path) is None
    sessions.write_json(tmp_path / "session.json", {"recording": {"settings": {"mic_device": "Microphone (USB Camera)"}}})
    assert ov.recorded_mic(tmp_path) == "Microphone (USB Camera)"


def test_missing_dependency_is_explained():
    with pytest.raises(media.MissingDependency) as ctx:
        media.tool("ffmpeg-that-does-not-exist")
    assert "winget" in str(ctx.value)


def test_general_recording_has_no_project_and_no_review():
    from afkmode_talk import metadata, recorder
    # Even a registered checkout named General must not attach a project.
    cfg = {"_projects": {"General": Path("/somewhere")}}
    assert cfgmod.resolve_project(cfg, "general") == ("General", None)
    info = metadata.project_identity("General", None)
    doc = {"session_id": "s", "source": {"duration_s": 1}, "language": "en", "language_setting": "auto",
           "settings": {"model": "m", "device": "cpu"}, "segments": [{"start": 0, "end": 1, "text": "hi"}]}
    assert not recorder._wants_review({"auto_review": True}, {"project": info}, doc)
    assert recorder._wants_review({"auto_review": True}, {"project": {"name": "my-game"}}, doc)
    assert not recorder._wants_review({"auto_review": False}, {"project": {"name": "my-game"}}, doc)
    text = transcribe.render_markdown({"project": info}, doc)
    assert "not tied to a project" in text
    assert "Branch / commit" not in text
    assert "Branch / commit" in transcribe.render_markdown({"project": {"name": "my-game"}}, doc)


def test_second_start_during_start_up_is_refused(tmp_path):
    from afkmode_talk import recorder
    root = tmp_path / "claim"
    root.mkdir()
    marker = root / sessions.ACTIVE_FILE
    recorder._claim(root)                       # a start in progress, owned by this (live) process
    with pytest.raises(recorder.RecordingBusy):
        recorder._claim(root)
    assert recorder.active(root).get("starting")
    with pytest.raises(recorder.RecordingBusy):
        recorder.stop({"sessions_dir": str(root)})   # no session folder yet: refused, not crashed
    # A claim left by a dead process is stale: the next start takes it over.
    sessions.write_json(marker, {"session": None, "host_pid": 999999, "starting": True})
    recorder._claim(root)
    assert json.loads(marker.read_text(encoding="utf-8"))["host_pid"] == os.getpid()


def test_session_lookup(tmp_path):
    root = tmp_path / "s"
    for name, project in (("2026-01-01_100000_my-game", "my-game"), ("2026-01-02_100000_other", "other")):
        d = root / name
        d.mkdir(parents=True)
        (d / "session.json").write_text(json.dumps({"project": {"name": project}}), encoding="utf-8")
    assert sessions.resolve(root, "latest").name == "2026-01-02_100000_other"
    assert sessions.resolve(root, "latest", "my-game").name == "2026-01-01_100000_my-game"
    assert sessions.resolve(root, "2026-01-01").name == "2026-01-01_100000_my-game"
    with pytest.raises(FileNotFoundError):
        sessions.resolve(root, "latest", "nothing")
