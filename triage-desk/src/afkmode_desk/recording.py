"""The set's recording, when it has one: the preview the page plays and the frames the owner grabs from it.

A Point and Talk session is found through afkmode-point-and-talk when it is installed (its configured sessions
folder, its recording file and the crop its review used most); a plain video needs nothing but FFmpeg. Without
either, or without FFmpeg, the page simply has no player. The preview is made once, in the background, beside the
set; each grabbed frame comes from the original at full size, cropped like the preview.
"""
from __future__ import annotations

import shutil
import subprocess
import threading
from pathlib import Path

from afkmode_core.plugins import tool_available

from .contract import DeskSet, confined, grab_name

PREVIEW_WIDTH = 1280
GRAB_WIDTH = 1920
NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


def talk_video(session_id: str) -> tuple[Path | None, str, str, str]:
    """(recording file, crop, error, note) for a Point and Talk session id, through afkmode-point-and-talk."""
    if not tool_available("talk"):
        return None, "", (f"session {session_id} is a Point and Talk recording and afkmode-point-and-talk is not "
                          "installed (afkmode install talk desk), or give recording.video instead"), ""
    from afkmode_talk import config as talk_config
    from afkmode_talk import frames as talk_frames
    from afkmode_talk import sessions as talk_sessions
    try:
        root = Path(talk_config.load()["sessions_dir"])
        folder = talk_sessions.resolve(root, session_id)
    except Exception as exc:          # not found, ambiguous or a broken config: say so on the page
        return None, "", f"session {session_id} not found ({exc})", ""
    video = talk_sessions.recording_file(folder)
    if not video:
        return None, "", f"no recording in session {session_id}", ""
    most_used = getattr(talk_frames, "most_used_crop", None)
    if most_used is None:
        return video, "", "", ("uncropped: this afkmode-point-and-talk does not report the review's crop "
                               "(update it, or give recording.crop)")
    return video, most_used(folder) or "", "", ""


class Recording:
    """State: ``none`` (the set has no recording), ``building`` (making the preview), ``ready`` or ``failed``."""

    def __init__(self, desk_set: DeskSet, start: bool = True):
        self.state, self.error, self.progress, self.duration, self.note = "none", "", 0.0, 0.0, ""
        self.video: Path | None = None
        self.crop = ""
        self.session = desk_set.talk_session
        self.preview = desk_set.preview_path
        self.frames_dir = desk_set.frames_dir
        self.lock = threading.Lock()
        self.ffmpeg = shutil.which("ffmpeg")
        if not start or not (desk_set.talk_session or desk_set.video):
            return
        if not self.ffmpeg:
            self.state, self.error = "failed", "ffmpeg is not on PATH"
            return
        if desk_set.talk_session:
            self.video, auto_crop, error, note = talk_video(desk_set.talk_session)
            if desk_set.crop in ("", "auto"):
                self.note = note
            if error:
                self.state, self.error = "failed", error
                return
        else:
            self.video, auto_crop = desk_set.video, ""
        if not self.video or not self.video.is_file():
            self.state, self.error = "failed", "the recording's video is not on this machine"
            self.video = None
            return
        self.crop = desk_set.crop if desk_set.crop not in ("", "auto") else auto_crop
        self.duration = self.probe_duration()
        if self.preview.is_file():
            self.state = "ready"
        else:
            self.state = "building"
            threading.Thread(target=self.build_preview, daemon=True).start()

    def probe_duration(self) -> float:
        probe = shutil.which("ffprobe")
        if not probe:
            return 0.0
        run = subprocess.run([probe, "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0",
                              str(self.video)], capture_output=True, text=True, creationflags=NO_WINDOW)
        try:
            return float(run.stdout.strip())
        except ValueError:
            return 0.0

    def filters(self, width: int) -> str:
        return ",".join(([f"crop={self.crop}"] if self.crop else []) + [f"scale={width}:-2:flags=lanczos"])

    def build_preview(self) -> None:
        """H.264 and AAC, a keyframe every half second so the page seeks and steps quickly."""
        tmp = self.preview.with_name(self.preview.stem + ".tmp.mp4")
        tmp.parent.mkdir(parents=True, exist_ok=True)
        args = [self.ffmpeg, "-hide_banner", "-loglevel", "error", "-nostats", "-y", "-i", str(self.video),
                "-map", "0:v:0", "-map", "0:a:0?", "-vf", self.filters(PREVIEW_WIDTH),
                "-c:v", "libx264", "-preset", "veryfast", "-crf", "24", "-g", "15", "-pix_fmt", "yuv420p",
                "-c:a", "aac", "-b:a", "96k", "-movflags", "+faststart", "-progress", "pipe:1", str(tmp)]
        try:
            proc = subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                    creationflags=NO_WINDOW)
            for line in proc.stdout:
                if line.startswith("out_time_us=") and self.duration:
                    try:
                        self.progress = min(1.0, int(line.split("=", 1)[1]) / 1e6 / self.duration)
                    except ValueError:
                        pass
            err = proc.stderr.read()
            if proc.wait() != 0 or not tmp.is_file():
                raise RuntimeError(err.strip().splitlines()[-1] if err.strip() else f"ffmpeg exited {proc.returncode}")
            tmp.replace(self.preview)
            self.state, self.progress = "ready", 1.0
        except Exception as exc:      # the page shows it; the rest of the triage goes on
            self.state, self.error = "failed", f"preview: {exc}"
            tmp.unlink(missing_ok=True)

    def status(self) -> dict:
        return {"state": self.state, "error": self.error, "note": self.note, "progress": round(self.progress, 3),
                "duration": round(self.duration, 3), "session": self.session, "crop": self.crop,
                "url": "/media/preview.mp4" if self.state == "ready" else ""}

    def grab(self, template: str, item_id: str, t: float) -> str:
        """The frame at ``t`` seconds on the video's clock, from the original, into the set's frames folder."""
        if not self.video:
            raise RuntimeError(self.error or "this set has no recording")
        t = max(0.0, min(t, self.duration or t))
        name = grab_name(template, item_id, t)
        out = confined(self.frames_dir, name, "grabbed frame")
        out.parent.mkdir(parents=True, exist_ok=True)
        with self.lock:
            if not out.is_file():
                run = subprocess.run([self.ffmpeg, "-hide_banner", "-loglevel", "error", "-y", "-ss", f"{t:.3f}",
                                      "-i", str(self.video), "-map", "0:v:0", "-frames:v", "1",
                                      "-vf", self.filters(GRAB_WIDTH), "-q:v", "2", str(out)],
                                     capture_output=True, text=True, creationflags=NO_WINDOW)
                if run.returncode != 0 or not out.is_file():
                    out.unlink(missing_ok=True)
                    raise RuntimeError(run.stderr.strip()[-300:] or "ffmpeg found no frame there")
        return name
