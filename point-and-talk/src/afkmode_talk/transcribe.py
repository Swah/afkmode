"""Local transcription with faster-whisper: word timestamps, VAD, CUDA with CPU fallback.

All times in transcript.json / transcript.md are seconds on the recording's file timeline (what `afkmode talk frames`,
ffmpeg -ss and media players use). The microphone track is extracted with `adelay`, which pads the delay between
the start of the file and the start of the audio (the track's timeline offset) with silence once, so whisper's
times need no further offset. Packets are not re-timed one by one: with Bluetooth microphones the wall-clock
packet times jitter, and `aresample=async=1` read every late packet as a gap and filled it with silence, which
chopped the speech. faster-whisper's VAD maps its times back to the original audio, so
skipping silence never shifts timestamps.
"""

from __future__ import annotations

import os
import site
import sys
import time
from pathlib import Path

from . import config as cfgmod
from . import annotations, media, sessions

LOW_CONFIDENCE_LOGPROB = -0.8   # clear speech scores around -0.2; noise hallucinations around -1
UTTERANCE_GAP_S = 1.5
# Phrases Whisper is known to invent from noise or silence. Only flagged when short and alone.
COMMON_HALLUCINATIONS = {"thank you", "thanks for watching", "thank you for watching", "merci", "merci beaucoup",
                         "you", "bye", "sous-titrage st 501", "sous-titres réalisés par la communauté d'amara.org"}
SILENT_PEAK_DBFS = -30.0     # normal speech peaks well above this; an unplugged input sits around -35 to -50


def mic_level(wav: Path) -> dict:
    import wave

    import numpy as np
    with wave.open(str(wav)) as w:
        a = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768.0
    if not len(a):
        return {"peak_dbfs": -120.0, "rms_dbfs": -120.0}
    peak = float(np.abs(a).max()) or 1e-6
    rms = float(np.sqrt(np.mean(a ** 2))) or 1e-6
    return {"peak_dbfs": round(20 * np.log10(peak), 1), "rms_dbfs": round(20 * np.log10(rms), 1)}


def _add_cuda_dll_dirs() -> None:
    """pip's nvidia-cublas-cu12 / nvidia-cudnn-cu12 wheels put DLLs in site-packages/nvidia/*/bin."""
    if os.name != "nt":
        return
    roots = [Path(p) for p in site.getsitepackages() + [site.getusersitepackages()]]
    roots.append(Path(sys.prefix) / "Lib" / "site-packages")
    for root in roots:
        nvidia = root / "nvidia"
        if not nvidia.is_dir():
            continue
        for bin_dir in nvidia.glob("*/bin"):
            try:
                os.add_dll_directory(str(bin_dir))
            except (OSError, AttributeError):
                pass
            os.environ["PATH"] = str(bin_dir) + os.pathsep + os.environ.get("PATH", "")


def prepare_model_env(tcfg: dict) -> None:
    """Keep every Hugging Face file (model cache, Xet chunk cache, logs) inside models_dir when it is set, for
    this process only. A machine-wide HF_HOME on an unplugged drive would otherwise break downloads.
    Must run before huggingface_hub / faster_whisper are imported."""
    models_dir = tcfg.get("models_dir")
    if models_dir:
        home = Path(models_dir) / "hf-home"
        home.mkdir(parents=True, exist_ok=True)
        os.environ["HF_HOME"] = str(home)
    os.environ.setdefault("HF_HUB_DISABLE_TELEMETRY", "1")


def fmt_time(seconds: float) -> str:
    seconds = max(0.0, seconds)
    h, rem = divmod(seconds, 3600)
    m, s = divmod(rem, 60)
    return (f"{int(h)}:{int(m):02d}:{s:04.1f}" if h >= 1 else f"{int(m):02d}:{s:04.1f}")


def extract_mic(recording: Path, track: int, out: Path, offset_s: float = 0.0) -> None:
    """Mono 16 kHz WAV of one audio track, shifted once by its timeline offset so times match the file timeline."""
    delay_ms = max(0, round(offset_s * 1000))
    media.run([media.tool("ffmpeg"), "-hide_banner", "-loglevel", "error", "-y", "-i", str(recording),
               "-map", f"0:a:{track}", "-af", f"adelay=delays={delay_ms}:all=1",
               "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", str(out)])


def _load_model(name: str, device: str, compute_type: str, models_dir: str | None):
    from faster_whisper import WhisperModel
    return WhisperModel(name, device=device, compute_type=compute_type, download_root=models_dir)


def _candidates(tcfg: dict) -> list[tuple[str, str]]:
    device, compute = tcfg.get("device") or "auto", tcfg.get("compute_type") or "auto"
    if device == "auto":
        return [("cuda", "float16" if compute == "auto" else compute), ("cpu", "int8" if compute == "auto" else compute)]
    return [(device, compute if compute != "auto" else ("float16" if device == "cuda" else "int8"))]


def process(session: Path, cfg: dict, force: bool = False, track: int | None = None,
            overrides: dict | None = None, echo=None) -> dict:
    """Transcribe a session. Any failure is recorded in status.json (state `failed`, with the error), so the
    badge, `afkmode talk status` and `afkmode talk process --pending` all see it; the recording itself is never touched."""
    try:
        return _process(session, cfg, force, track, overrides, echo)
    except sessions.SessionBusy:
        raise                      # another process owns the session; its status is not ours to change
    except Exception as exc:
        from .recorder import LIVE_STATES
        if sessions.status(session).get("state") not in LIVE_STATES:
            sessions.set_status(session, "failed", error=f"Transcription failed: {type(exc).__name__}: {exc}. "
                                f"The recording is intact; retry with `afkmode talk process {session.name}`.")
        raise


def _process(session: Path, cfg: dict, force: bool, track: int | None, overrides: dict | None, echo) -> dict:
    echo = echo or (lambda *_: None)
    tcfg = dict(cfg["transcription"])
    tcfg.update({k: v for k, v in (overrides or {}).items() if v is not None})
    st = sessions.status(session)
    from .recorder import LIVE_STATES
    if st.get("state") in LIVE_STATES:
        raise RuntimeError(f"{session.name} is still recording.")
    if st.get("state") == "done" and (session / "transcript.json").exists() and not force:
        echo(f"{session.name} is already transcribed (use --force to redo it).")
        return sessions.read_json(session / "transcript.json")

    with sessions.Lock(session / "process.lock"):
        recording = sessions.recording_file(session)
        if not recording:                    # a paused recording whose segments were not joined (crash, error)
            from . import segments
            if segments.finalize(session):
                recording = sessions.recording_file(session)
        if not recording:
            raise FileNotFoundError(f"No recording file in {session}")
        meta = sessions.read_json(session / "session.json", {})
        if track is None:
            track = (((meta.get("recording") or {}).get("settings") or {}).get("mic_track")) or 0
        tl = media.timeline(recording)
        annotations.add_video_times(session, tl["file_start"])   # not done yet when the recorder was cut off
        if not tl["audio"]:
            raise RuntimeError("The recording has no audio track to transcribe.")
        if track >= len(tl["audio"]):
            raise RuntimeError(f"Audio track {track} does not exist (the file has {len(tl['audio'])}).")

        sessions.set_status(session, "transcribing", progress=0.0, error=None)
        work = session / "work"
        work.mkdir(exist_ok=True)
        wav = work / "mic-16k.wav"
        t_start = time.time()
        echo("Extracting the microphone track...")
        extract_mic(recording, track, wav, tl["audio"][track].get("offset") or 0.0)

        level = mic_level(wav)
        warnings = []
        if level["peak_dbfs"] < SILENT_PEAK_DBFS:
            warnings.append(f"The microphone track is nearly silent (peak {level['peak_dbfs']} dBFS): check that "
                            f"talk.audio.mic_device is the microphone you speak into (`afkmode talk devices`; `default` follows Windows).")
            echo("WARNING: " + warnings[-1])

        _add_cuda_dll_dirs()
        prepare_model_env(tcfg)
        language = tcfg.get("language") or "auto"
        kwargs = dict(
            language=None if language == "auto" else language,
            multilingual=language == "auto",
            beam_size=int(tcfg.get("beam_size") or 5),
            word_timestamps=True,
            vad_filter=bool(tcfg.get("vad", True)),
            condition_on_previous_text=False,
            initial_prompt=tcfg.get("initial_prompt"),
        )
        errors, result = [], None
        for device, compute in _candidates(tcfg):
            try:
                echo(f"Loading {tcfg['model']} on {device} ({compute})...")
                t_model = time.time()
                model = _load_model(tcfg["model"], device, compute, tcfg.get("models_dir"))
                load_s = time.time() - t_model
                t_asr = time.time()
                segments_iter, info = model.transcribe(str(wav), **kwargs)
                segments, last_update = [], 0.0
                for seg in segments_iter:
                    segments.append(seg)
                    if time.time() - last_update > 2 and info.duration:
                        last_update = time.time()
                        sessions.set_status(session, "transcribing", progress=round(min(seg.end / info.duration, 1), 3))
                        echo(f"  {fmt_time(seg.end)} / {fmt_time(info.duration)}")
                result = (device, compute, info, segments, load_s, time.time() - t_asr)
                break
            except Exception as exc:  # CUDA/cuDNN missing or out of memory: fall back to the next device
                errors.append(f"{device}/{compute}: {type(exc).__name__}: {exc}")
                echo(f"  {device} failed: {exc}")
        if result is None:
            sessions.set_status(session, "failed", error="Transcription failed:\n" + "\n".join(errors))
            raise RuntimeError("Transcription failed:\n" + "\n".join(errors))

        device, compute, info, segments, load_s, asr_s = result
        total_s = time.time() - t_start
        audio = tl["audio"][track]
        doc = {
            "schema": 1,
            "session_id": session.name,
            "time_base": "seconds from the start of the recording file (file timeline); pass them unchanged to afkmode talk frames",
            "source": {"file": recording.name, "audio_track": track, "audio_track_title": audio.get("title"),
                       "audio_stream_offset_s": audio["offset"], "duration_s": tl["duration"]},
            "language": info.language, "language_probability": round(info.language_probability or 0, 3),
            "language_setting": language,
            "settings": {"model": tcfg["model"], "device": device, "compute_type": compute,
                         "beam_size": kwargs["beam_size"], "vad": kwargs["vad_filter"], "word_timestamps": True,
                         "initial_prompt": kwargs["initial_prompt"], "faster_whisper": _fw_version()},
            "fallbacks": errors,
            "mic_level": level,
            "warnings": warnings,
            "timing": {"model_load_s": round(load_s, 2), "transcribe_s": round(asr_s, 2), "total_s": round(total_s, 2),
                       "realtime_factor": round(asr_s / tl["duration"], 4) if tl["duration"] else None},
            "segments": [{
                "id": i, "start": _num(s.start), "end": _num(s.end), "text": s.text.strip(),
                "avg_logprob": _num(s.avg_logprob), "no_speech_prob": _num(s.no_speech_prob),
                "words": [{"start": _num(w.start), "end": _num(w.end), "word": w.word,
                           "probability": _num(w.probability)} for w in (s.words or [])],
            } for i, s in enumerate(segments)],
        }
        for seg in doc["segments"]:
            seg["suspect"] = bool(is_suspect(seg))
        sessions.write_json(session / "transcript.json", doc)
        (session / "transcript.md").write_text(render_markdown(meta, doc), encoding="utf-8")
        wav.unlink(missing_ok=True)
        (session / "processing-error.txt").unlink(missing_ok=True)   # from an earlier failed attempt
        try:
            work.rmdir()
        except OSError:
            pass

        meta["transcription"] = {k: doc[k] for k in ("language", "settings", "timing")}
        meta["transcription"]["completed_at"] = sessions.now_iso()
        sessions.write_json(session / "session.json", meta)
        sessions.set_status(session, "done", progress=1.0, error=None, warnings=warnings)
        echo(f"Done: {len(segments)} segments, {doc['timing']['transcribe_s']} s on {device} "
             f"(audio {fmt_time(tl['duration'] or 0)}).")
        return doc


def _num(value, digits: int = 3) -> float:
    """A plain Python float: faster-whisper can return NumPy scalars, which JSON cannot store."""
    return round(float(value), digits)


def _fw_version() -> str | None:
    try:
        import faster_whisper
        return faster_whisper.__version__
    except Exception:
        return None


def _utterances(seg: dict) -> list[tuple[float, float, str]]:
    """Split a segment at pauses between words, so each Markdown line's time range is where speech really is.
    Whisper segments can span long silences (a segment can cover minutes of silence for a few words)."""
    words = seg.get("words") or []
    if not words:
        return [(seg["start"], seg["end"], seg["text"])]
    groups, current = [], [words[0]]
    for prev, w in zip(words, words[1:]):
        if w["start"] - prev["end"] > UTTERANCE_GAP_S:
            groups.append(current)
            current = []
        current.append(w)
    groups.append(current)
    return [(g[0]["start"], g[-1]["end"], "".join(w["word"] for w in g).strip()) for g in groups]


def is_suspect(seg: dict) -> bool:
    """Low-confidence speech, or a known Whisper filler phrase on its own. Flagged, never dropped."""
    words = seg.get("words") or []
    mean_p = sum(w["probability"] for w in words) / len(words) if words else 1.0
    text = "".join(ch for ch in seg["text"].lower() if ch.isalnum() or ch == " ").strip()
    return (seg["avg_logprob"] < LOW_CONFIDENCE_LOGPROB or mean_p < 0.5
            or (text in COMMON_HALLUCINATIONS and seg["end"] - seg["start"] < 3))


def render_markdown(meta: dict, doc: dict) -> str:
    p = meta.get("project") or {}
    build = (p.get("build") or {}).get("version")
    commit = (p.get("commit") or "")[:10] or "unknown"
    general = cfgmod.is_general(p.get("name"))
    identity = [
        "- General recording, not tied to a project.",
        f"- Frames, clips and cursor positions: `afkmode talk sheet|frames|mouse|clip {doc['session_id']} -h`",
    ] if general else [
        f"- Project: {p.get('name') or 'unknown'}"
        + (f" ({p.get('unknown_reason')})" if p.get("unknown_reason") else ""),
        f"- Branch / commit: {p.get('branch') or 'unknown'} @ {commit}"
        + (f", working tree had {p.get('changed_files')} changed files" if p.get("dirty") else
           (", clean working tree" if p.get("commit") and p.get("dirty") is False else "")),
        f"- Build: {build or 'unknown'}",
    ]
    lines = [
        f"# {'Recording' if general else 'QA session'} {doc['session_id']}",
        "",
        *identity,
        f"- Duration: {fmt_time(doc['source']['duration_s'] or 0)}",
        f"- Transcribed with {doc['settings']['model']} on {doc['settings']['device']}, "
        f"language {doc['language']} ({doc['language_setting']})",
        "- Times are positions in the recording file. `(?)` marks low-confidence or possibly invented speech.",
        "",
    ]
    for w in doc.get("warnings") or []:
        lines[2:2] = [f"> **Warning:** {w}", ""]
    if meta.get("note"):
        lines[2:2] = [f"> {meta['note']}", ""]
    for s in doc["segments"]:
        flag = " (?)" if s.get("suspect") else ""
        for start, end, text in _utterances(s):
            lines.append(f"[{fmt_time(start)} – {fmt_time(end)}] {text}{flag}")
    if not doc["segments"]:
        lines.append("_No speech detected._")
    return "\n".join(lines) + "\n"
