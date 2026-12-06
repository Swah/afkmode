"""Checks on a synthetic recording with known markers: timestamp alignment, word timestamps, frame seek accuracy,
contact sheets, clips, boundaries, idempotent reprocessing and interrupted files.

The video part needs only FFmpeg. The transcription part also needs faster-whisper, a model that is already
downloaded (name or folder in AFKMODE_TALK_TEST_MODEL, default large-v3-turbo; AFKMODE_TALK_TEST_MODELS_DIR for its
cache folder; AFKMODE_TALK_TEST_DEVICE for auto/cuda/cpu) and Windows text-to-speech voices to make the speech.
Anything missing skips those tests cleanly. Real screen and microphone capture needs a desktop: tests/smoke_record.py.
"""

from __future__ import annotations

import argparse
import json
import os


from pathlib import Path

import pytest

from afkmode_talk import config as cfgmod
from afkmode_talk import frames, media, sessions, transcribe
from afkmode_talk.cli import cmd_import

from conftest import ffmpeg_ready

TOLERANCE = 0.5
TEST_MODEL = os.environ.get("AFKMODE_TALK_TEST_MODEL") or "large-v3-turbo"
TEST_MODELS_DIR = os.environ.get("AFKMODE_TALK_TEST_MODELS_DIR") or None

pytestmark = pytest.mark.skipif(not ffmpeg_ready(), reason="FFmpeg and FFprobe are not on PATH")


def _norm(word: str) -> str:
    return "".join(ch for ch in word.lower() if ch.isalpha())


def _model_unavailable() -> str | None:
    """Why the transcription tests cannot run here, or None."""
    try:
        import faster_whisper  # noqa: F401
        import numpy  # noqa: F401
    except ImportError:
        return "faster-whisper (the 'transcribe' extra) is not installed"
    if Path(TEST_MODEL).is_dir():
        return None
    try:
        from faster_whisper.utils import download_model
        transcribe.prepare_model_env({"models_dir": TEST_MODELS_DIR})
        download_model(TEST_MODEL, local_files_only=True, cache_dir=TEST_MODELS_DIR)
    except Exception as exc:
        return f"the {TEST_MODEL!r} model is not downloaded ({type(exc).__name__})"
    return None


def _import(cfg, video: Path, *, process: bool, note: str, project: str | None = None):
    args = argparse.Namespace(video=str(video), project=project, note=note, move=False, track=0,
                              no_process=not process)
    cmd_import(cfg, args)
    return sessions.resolve(Path(cfg["sessions_dir"]), "latest")


@pytest.fixture(scope="module")
def world(tmp_path_factory):
    """The fixture video, an imported session without transcription, and the settings used to make them."""
    import make_fixture
    work = tmp_path_factory.mktemp("talk-fixture")
    make_fixture.main(work / "fixture")
    expected = json.loads((work / "fixture" / "expected.json").read_text(encoding="utf-8"))
    with pytest.MonkeyPatch.context() as mp:
        mp.setenv("AFKMODE_CONFIG_DIR", str(work / "cfg"))
        mp.setenv("AFKMODE_TALK_SESSIONS_DIR", str(work / "sessions"))
        if os.environ.get("AFKMODE_TALK_TEST_DEVICE"):
            mp.setenv("AFKMODE_TALK_DEVICE", os.environ["AFKMODE_TALK_TEST_DEVICE"])
        mp.setenv("AFKMODE_TALK_MODEL", TEST_MODEL)
        cfg = cfgmod.load()
    cfg["transcription"]["models_dir"] = TEST_MODELS_DIR
    session = _import(cfg, work / "fixture" / "fixture.mkv", process=False, note="synthetic fixture")
    return {"work": work, "expected": expected, "cfg": cfg, "session": session}


@pytest.fixture(scope="module")
def transcribed(world):
    reason = _model_unavailable()
    if reason:
        pytest.skip(reason)
    if not world["expected"]["speech"]:
        pytest.skip("no text-to-speech voices on this machine to make the fixture speech")
    doc = transcribe.process(world["session"], world["cfg"])
    return {**world, "doc": doc, "files": sorted(p.name for p in world["session"].iterdir())}


# --- video: only FFmpeg ----------------------------------------------------------------------------------------

def test_original_is_copied_not_moved(world):
    assert (world["work"] / "fixture" / "fixture.mkv").exists()
    meta = json.loads((world["session"] / "session.json").read_text(encoding="utf-8"))
    assert "at import" in meta["project"]["identity_captured"]
    assert sessions.status(world["session"])["state"] == "imported"


def test_audio_offset_is_measured(world):
    tl = media.timeline(world["session"] / "recording.mkv")
    assert abs(tl["audio"][0]["offset"] - world["expected"]["audio_offset"]) <= 0.05


def _redness(path):
    from PIL import Image, ImageStat
    with Image.open(path) as im:
        r, g, b = ImageStat.Stat(im.convert("RGB")).mean
    return r - (g + b) / 2


def test_exact_frames_hit_the_flash(world):
    lo, hi = world["expected"]["markers"]["red_flash"]
    items = frames.extract(world["session"], [lo - 0.1, lo + 0.05, (lo + hi) / 2, hi + 0.1])
    red = [_redness(i["path"]) > 150 for i in items]
    assert red == [False, True, True, False], items
    for i in items:
        # The decoded frame is the first one at or after the request: never earlier, at most one frame later.
        assert i["actual"] >= i["requested"] - 0.002, i
        assert i["actual"] - i["requested"] < 1 / 30, i


def test_frame_names_are_deterministic(world):
    a = frames.extract(world["session"], [3.5])[0]["path"]
    b = frames.extract(world["session"], [3.5])[0]["path"]
    assert a == b
    assert a.endswith("frame_00003.500.png")


def test_boundaries_are_clamped(world):
    items = frames.extract(world["session"], [-2.0, 9999.0])
    assert items[0]["clamped_to"] == 0.0
    assert items[1]["clamped_to"] < 9999.0
    for i in items:
        assert Path(i["path"]).exists()


def test_native_resolution(world):
    from PIL import Image
    item = frames.extract(world["session"], [1.0])[0]
    with Image.open(item["path"]) as im:
        assert im.size == (1280, 720)


def test_range_and_transition(world):
    lo, hi = world["expected"]["markers"]["blue_transition"]
    assert len(frames.extract_range(world["session"], lo - 0.5, hi + 0.5, fps=4)) == 9


def test_contact_sheet(world):
    flash = world["expected"]["markers"]["red_flash"][0]
    result = frames.sheet(world["session"], frames.range_times(flash - 4, flash + 2, count=9), title="reaction window")
    assert Path(result["sheet"]).exists()
    assert len(result["frames"]) == 9


def test_clip(world):
    result = frames.clip(world["session"], 12.0, 14.0)
    assert abs(media.timeline(Path(result["clip"]))["duration"] - 2.0) <= 0.15


# --- transcription: model and voices needed -----------------------------------------------------------------------

def test_session_files_after_transcription(transcribed):
    for name in ("session.json", "status.json", "transcript.json", "transcript.md", "recording.mkv"):
        assert name in transcribed["files"], name
    assert sessions.status(transcribed["session"])["state"] == "done"


def test_no_bulk_screenshots_by_default(transcribed):
    assert "frames" not in transcribed["files"], "processing must not create frames"
    assert "work" not in transcribed["files"], "temporary audio should be removed"


def test_phrase_onsets_align_with_file_timeline(transcribed):
    words = [w for s in transcribed["doc"]["segments"] for w in s["words"]]
    for phrase in transcribed["expected"]["phrases"]:
        near = [w for w in words if _norm(w["word"]) == phrase["first_word"] and abs(w["start"] - phrase["onset"]) < 3]
        assert near, f"{phrase['first_word']!r} not found near {phrase['onset']}s"
        assert abs(near[0]["start"] - phrase["onset"]) <= TOLERANCE


def test_word_timestamps_are_ordered_and_inside_segments(transcribed):
    for s in transcribed["doc"]["segments"]:
        assert s["words"]
        for w in s["words"]:
            assert w["start"] <= w["end"]
            assert w["start"] >= s["start"] - 0.05
            assert w["end"] <= s["end"] + 0.05


def test_no_speech_invented_in_silence(transcribed):
    for s in transcribed["doc"]["segments"]:
        for lo, hi in ((5.0, 8.0), (14.0, 16.0)):
            assert not (s["start"] < hi and s["end"] > lo and s["text"]), f"speech in silence: {s}"


def test_clear_speech_is_not_flagged(transcribed):
    assert not [s for s in transcribed["doc"]["segments"] if s["suspect"]]


def test_english_and_french_are_both_transcribed(transcribed):
    text = " ".join(s["text"].lower() for s in transcribed["doc"]["segments"])
    assert "bug" in text and "animation" in text
    assert "saccad" in text or "secondes" in text, text


def test_reprocessing_is_skipped_unless_forced(transcribed):
    path = transcribed["session"] / "transcript.json"
    before = path.stat().st_mtime
    transcribe.process(transcribed["session"], transcribed["cfg"])
    assert before == path.stat().st_mtime


def test_truncated_recording_still_processes(transcribed):
    src = transcribed["work"] / "fixture" / "fixture.mkv"
    cut = transcribed["work"] / "truncated.mkv"
    data = src.read_bytes()
    cut.write_bytes(data[: int(len(data) * 0.6)])     # like a crash mid-recording: no index, no duration
    s = _import(transcribed["cfg"], cut, process=True, note="truncated")
    assert sessions.status(s)["state"] == "done"
    assert json.loads((s / "transcript.json").read_text(encoding="utf-8"))["segments"]


