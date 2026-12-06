"""Build a synthetic Point and Talk recording with known markers (no microphone or screen needed).

Video: 34 s test pattern, 1280x720 @ 30 fps, a full-frame RED flash from 13.000 to 13.600 s and a BLUE
"transition" from 20.000 to 21.000 s. Audio: Windows text-to-speech (English and French voices) placed so
that speech onset lands at known file-timeline times. The audio stream starts 1.25 s after the video and the
whole file starts at 0.4 s, like a real capture where the microphone opens late.

Writes fixture.mkv and expected.json into the output folder. Without a usable text-to-speech voice (not Windows, or
the voices are missing) the audio track is silent and expected.json says "speech": false; the frame, clip and
timeline tests still work on it.
Usage: python tests/make_fixture.py OUT_DIR [--silent]
"""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
import wave
from pathlib import Path


RATE = 16000
AUDIO_OFFSET = 1.25          # audio stream starts this long after the video
FILE_TS_OFFSET = 0.4         # whole file timeline starts at 0.4 s (non-zero start_time)
DURATION = 34.0
PHRASES = [
    # (file-timeline onset, voice, culture, text, first word to look for)
    (2.0, "Microsoft Zira Desktop", "en-US", "Okay, starting the first level now.", "okay"),
    (9.0, "Microsoft David Desktop", "en-US",
     "Bug here. The score counter did not update when I pressed the button.", "bug"),
    (17.0, "Microsoft Hortense Desktop", "fr-FR",
     "Attends, l'animation d'avant, il y a quelques secondes, était vraiment saccadée.", "attends"),
    (26.0, "Microsoft Zira Desktop", "en-US",
     "Ignore that last comment. Design idea: make the menu open a little faster.", "ignore"),
]
MARKERS = {"red_flash": [13.0, 13.6], "blue_transition": [20.0, 21.0]}


def tts(text: str, voice: str, out: Path) -> None:
    # PowerShell 7 can use the OneCore voices (the French ones); Windows PowerShell 5.1 silently cannot.
    shell = shutil.which("pwsh") or "powershell"
    ps = (
        "$ErrorActionPreference='Stop';"
        "Add-Type -AssemblyName System.Speech;"
        "$s=New-Object System.Speech.Synthesis.SpeechSynthesizer;"
        f"$s.SelectVoice('{voice}');"
        "$f=New-Object System.Speech.AudioFormat.SpeechAudioFormatInfo(16000,"
        "[System.Speech.AudioFormat.AudioBitsPerSample]::Sixteen,[System.Speech.AudioFormat.AudioChannel]::Mono);"
        f"$s.SetOutputToWaveFile('{out}',$f);"
        f"$s.Speak(\"{text}\");$s.Dispose()"
    )
    proc = subprocess.run([shell, "-NoProfile", "-Command", ps], capture_output=True, text=True)
    if proc.returncode != 0 or not out.exists():
        raise RuntimeError(f"Text-to-speech with {voice!r} failed (needs PowerShell 7 for French voices): "
                           f"{proc.stderr.strip()[:300]}")


def read_wav(path: Path):
    import numpy as np
    with wave.open(str(path)) as w:
        assert w.getframerate() == RATE and w.getnchannels() == 1
        return np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32)


def onset(samples, threshold: float = 0.02) -> int:
    """First sample of the first 10 ms window louder than threshold * peak."""
    import numpy as np
    win = RATE // 100
    peak = np.abs(samples).max() or 1
    for i in range(0, len(samples) - win, win):
        if np.sqrt(np.mean(samples[i:i + win] ** 2)) > threshold * peak:
            return i
    return 0


def speak_available() -> bool:
    """True when this machine can synthesize the fixture phrases (Windows with the System.Speech voices)."""
    if sys.platform != "win32":
        return False
    try:
        import numpy  # noqa: F401
    except ImportError:
        return False
    probe = Path(__import__("tempfile").gettempdir()) / "afkmode-talk-voice-probe.wav"
    try:
        for voice in dict.fromkeys(p[1] for p in PHRASES):
            tts("Test.", voice, probe)
        return True
    except (RuntimeError, OSError):
        return False
    finally:
        probe.unlink(missing_ok=True)


def main(out_dir: Path, speech: bool | None = None) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    if speech is None:
        speech = speak_available()
    audio_len = int((DURATION - AUDIO_OFFSET) * RATE)
    expected = []
    track = None
    if speech:
        import numpy as np
        track = np.zeros(audio_len, dtype=np.float32)
    for i, (t, voice, culture, text, first) in enumerate(PHRASES if speech else []):
        wav = out_dir / f"phrase{i}.wav"
        tts(text, voice, wav)
        clip = read_wav(wav)
        lead = onset(clip)
        start = int((t - AUDIO_OFFSET) * RATE) - lead      # so that speech onset lands exactly at t
        track[start:start + len(clip)] += clip[: max(0, audio_len - start)]
        expected.append({"onset": t, "end": round(t + (len(clip) - lead) / RATE, 3), "voice": voice,
                         "language": culture[:2], "text": text, "first_word": first})
        wav.unlink()
    audio = out_dir / "narration.wav"
    with wave.open(str(audio), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        if track is None:
            w.writeframes(bytes(2 * audio_len))                    # silence, no numpy needed
        else:
            w.writeframes(np.clip(track, -32768, 32767).astype(np.int16).tobytes())

    vf = (f"testsrc2=size=1280x720:rate=30:duration={DURATION}[base];"
          f"color=red:size=1280x720:rate=30:duration={DURATION}[red];"
          f"color=blue:size=1280x720:rate=30:duration={DURATION}[blue];"
          f"[base][red]overlay=enable='between(t,{MARKERS['red_flash'][0]},{MARKERS['red_flash'][1] - 0.001})'[a];"
          f"[a][blue]overlay=enable='between(t,{MARKERS['blue_transition'][0]},{MARKERS['blue_transition'][1] - 0.001})'[v]")
    video = out_dir / "video.mkv"
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-filter_complex", vf, "-map", "[v]",
                    "-c:v", "libx264", "-preset", "veryfast", "-crf", "20", "-g", "60", "-bf", "0", str(video)],
                   check=True)
    fixture = out_dir / "fixture.mkv"
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-i", str(video),
                    "-itsoffset", str(AUDIO_OFFSET), "-i", str(audio), "-map", "0:v", "-map", "1:a",
                    "-c:v", "copy", "-c:a", "flac", "-metadata:s:a:0", "title=mic",
                    "-output_ts_offset", str(FILE_TS_OFFSET), str(fixture)], check=True)
    video.unlink()
    audio.unlink()
    (out_dir / "expected.json").write_text(json.dumps({
        "fps": 30, "duration": DURATION, "audio_offset": AUDIO_OFFSET, "file_ts_offset": FILE_TS_OFFSET,
        "markers": MARKERS, "speech": speech, "phrases": expected}, indent=2), encoding="utf-8")
    print(fixture)


if __name__ == "__main__":
    main(Path(sys.argv[1]), speech=False if "--silent" in sys.argv else None)
