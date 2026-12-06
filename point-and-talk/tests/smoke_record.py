"""Real capture smoke test: screen + microphone through the actual recorder, then automatic transcription.

Needs an interactive desktop and a microphone. With --speak, a phrase is played through the speakers at a known
wall-clock time; if the microphone hears the speakers, the report shows how far the transcript's first word
lands from that time on the recording timeline (an end-to-end alignment check). Without speakers reaching the
microphone, do the human check instead: clap once on camera / while a visible change happens and compare.

Usage:  python tests/smoke_record.py --seconds 10 --speak [--sessions-dir DIR] [--keep]
Recordings contain whatever is on screen: they stay local, and without --keep the session folder is deleted
after the report.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--seconds", type=float, default=10)
    ap.add_argument("--speak", action="store_true")
    ap.add_argument("--sessions-dir")
    ap.add_argument("--project", default=None)
    ap.add_argument("--keep", action="store_true")
    a = ap.parse_args()
    if a.sessions_dir:
        os.environ["AFKMODE_TALK_SESSIONS_DIR"] = a.sessions_dir

    from afkmode_talk import config, recorder, sessions
    cfg = config.load()
    t_req = time.time()
    session = recorder.start(cfg, project=a.project, note="smoke test")
    t_rec = time.time()
    print(f"recording: {session} (start took {t_rec - t_req:.2f} s)")

    spoken_at = None
    if a.speak:
        time.sleep(2)
        shell = shutil.which("pwsh") or "powershell"
        spoken_at = time.time()
        subprocess.run([shell, "-NoProfile", "-Command",
                        "Add-Type -AssemblyName System.Speech;"
                        "$s=New-Object System.Speech.Synthesis.SpeechSynthesizer;$s.Rate=0;"
                        "$s.Speak('Bug here. The smoke test counter did not update.')"], check=True)
    time.sleep(max(0.0, a.seconds - (time.time() - t_rec)))

    t_stop = time.time()
    recorder.stop(cfg)
    deadline = time.time() + 300
    while time.time() < deadline and sessions.status(session).get("state") not in ("done", "failed", "interrupted"):
        time.sleep(0.5)
    st = sessions.status(session)
    meta = sessions.read_json(session / "session.json", {})
    rec = meta.get("recording") or {}
    tl = rec.get("timeline") or {}
    report = {"state": st.get("state"), "error": st.get("error"), "stop_to_done_s": round(time.time() - t_stop, 2),
              "duration_s": rec.get("duration_s"), "file_start": tl.get("file_start"),
              "video_offsets": [v["offset"] for v in tl.get("video", [])],
              "audio_offsets": [x["offset"] for x in tl.get("audio", [])],
              "encoder": (rec.get("settings") or {}).get("encoder"),
              "mic": (rec.get("settings") or {}).get("mic_device")}
    doc = sessions.read_json(session / "transcript.json")
    if doc:
        report["transcription"] = {"device": doc["settings"]["device"], "timing": doc["timing"],
                                   "segments": [(s["start"], s["end"], s["text"]) for s in doc["segments"]]}
        if spoken_at and doc["segments"]:
            # Recording timeline zero = the file's first timestamp, which is t0 + file_start in wall-clock time.
            t0 = rec["settings"]["ffmpeg_t0_unix"]
            expected = spoken_at - (t0 + tl["file_start"])
            first = doc["segments"][0]["words"][0]["start"] if doc["segments"][0]["words"] else doc["segments"][0]["start"]
            report["alignment"] = {"tts_started_at_s": round(expected, 3), "first_word_at_s": first,
                                   "difference_s": round(first - expected, 3),
                                   "note": "includes speaker output latency (~0.1-0.3 s) and ASR word-boundary error"}
    print(json.dumps(report, indent=2, ensure_ascii=True))
    if not a.keep:
        shutil.rmtree(session, ignore_errors=True)
        print("session folder deleted (use --keep to keep it)")
    return 0 if st.get("state") == "done" else 1


if __name__ == "__main__":
    sys.exit(main())
