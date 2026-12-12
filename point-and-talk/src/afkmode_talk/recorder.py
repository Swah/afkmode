"""Start/stop screen + microphone recording with ffmpeg.

`start` captures project identity, creates the session folder and launches a detached host process. The host
runs ffmpeg, waits for a stop request, stops ffmpeg gracefully (the `q` key on stdin, so the file is
finalised), runs the end-of-session extension hooks, then transcribes the session when auto_process is on.

Timestamps: every input uses the wall clock and ffmpeg keeps them (-copyts) minus the launch time, so the
screen and microphone streams share one timeline and their real start offset is preserved in the file.
The host also logs the cursor (mouse.py) and collects game events (extensions.py) against the same t0, so
mouse.csv and events.jsonl line up with the recording.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time
import traceback
from pathlib import Path

from . import __version__
from . import config as cfgmod
from . import extensions, media, metadata, notify, sessions
from . import platform as plat

STOP_REQUEST = "stop.request"


def build_ffmpeg_args(cfg: dict, out: Path, t0: float) -> tuple[list[str], dict]:
    return plat.get_backend().capture.build_args(cfg, out, t0)


def active(root: Path) -> dict | None:
    data = sessions.read_json(root / sessions.ACTIVE_FILE)
    if not data:
        return None
    if sessions.pid_alive(data.get("host_pid")):
        return data
    # The host died (crash, reboot, killed): mark the session interrupted, keep whatever was recorded.
    session = Path(data["session"]) if data.get("session") else None
    if session and session.is_dir() and sessions.status(session).get("state") in ("starting", "recording", "stopping"):
        sessions.set_status(session, "interrupted", error="The recording process ended unexpectedly. "
                            "The partial recording is kept; run `afkmode talk process` on it to transcribe what exists.")
    (root / sessions.ACTIVE_FILE).unlink(missing_ok=True)
    return None


def _context(session: Path, name: str | None, path: Path | None, cfg: dict, **extra) -> dict:
    return {"session_id": session.name, "session_dir": session, "project": name, "project_root": path,
            "config": extensions.public_config(cfg), **extra}


def _with_project_layers(cfg: dict, name: str | None, path: Path | None) -> dict:
    """The settings including the recorded project's own config (its plugins, its events file).

    The main hotkey and a bare `afkmode talk start` load the settings before they know which project
    `default_project` names, so those settings carry no project layer: reload them for that project."""
    resolved = cfg.get("_resolved")
    if path is None or resolved is None or getattr(resolved, "project_root", None) is not None:
        return cfg
    return cfgmod.load(name)


def start(cfg: dict, project: str | None = None, build: str | None = None, note: str | None = None,
          wait: float = 10.0) -> Path:
    root = Path(cfg["sessions_dir"])
    root.mkdir(parents=True, exist_ok=True)
    media.tool("ffmpeg")
    plat.require_supported("Recording")      # fail early, with a clear message, where capture is not supported
    requested = time.time()
    # Claim the machine's one recording slot before any slow step, so a second press (or a second
    # `afkmode talk start`) during start-up finds it taken instead of starting a parallel recording.
    _claim(root)
    try:
        name, path = cfgmod.resolve_project(cfg, project or cfg.get("default_project"))
        cfg = _with_project_layers(cfg, name, path)
        session = sessions.new_session_dir(root, name)
        _write_claim(root, session, os.getpid())
        sessions.set_status(session, "starting")
        if cfg.get("overlay", True):
            _spawn("_overlay", session)      # visible feedback before the slower steps below
        info = metadata.project_identity(name, path)
        if build:
            info.setdefault("build", {})
            info["build"].update(version=build, source="given on the command line")
        ext = extensions.Extensions(cfg)
        extra = ext.session_start(_context(session, name, path, cfg, started_at_unix=requested))
        if isinstance(extra.get("build"), str) and not build:
            info.setdefault("build", {})
            info["build"].update(version=extra["build"], source="reported by a project plugin")
        doc = {
            "schema": 1,
            "session_id": session.name,
            "created_at": sessions.now_iso(),
            "requested_at_unix": round(requested, 3),
            "project": info,
            "note": note,
            "recording": None,
            "transcription": None,
            "tool_version": __version__,
        }
        if extra:
            doc["extra"] = extra
        if ext.errors:
            doc["plugin_errors"] = list(ext.errors)
        sessions.write_json(session / "session.json", doc)
        host_proc = _spawn("_host", session)
    except BaseException as exc:
        (root / sessions.ACTIVE_FILE).unlink(missing_ok=True)
        if "session" in locals():
            sessions.set_status(session, "failed", error=f"Could not start recording: {exc}")
        raise
    # Hand the claim to the host until it records its own pid (it rewrites the file once ffmpeg runs).
    if (sessions.read_json(root / sessions.ACTIVE_FILE) or {}).get("starting"):
        _write_claim(root, session, host_proc.pid)
    deadline = time.time() + wait
    while time.time() < deadline:
        state = sessions.status(session).get("state")
        if state in ("recording", "failed"):
            break
        time.sleep(0.2)
    st = sessions.status(session)
    if st.get("state") == "failed":
        raise RuntimeError(st.get("error") or "Recording failed to start; see ffmpeg.log in " + str(session))
    return session


def python_for_background() -> str:
    """pythonw (no console window) next to the running interpreter when there is one."""
    exe = Path(sys.executable)
    pythonw = exe.with_name("pythonw.exe")
    return str(pythonw if pythonw.exists() else exe)


def python_with_console() -> str:
    exe = Path(sys.executable)
    python = exe.with_name("python.exe")
    return str(python if python.exists() else exe)


def _claim(root: Path) -> None:
    """Atomically create the active-recording file, or raise RecordingBusy if a live process holds it."""
    marker = root / sessions.ACTIVE_FILE
    for _ in range(3):
        try:
            fd = os.open(marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
        except FileExistsError:
            info = active(root)              # clears the file when its owner is dead
            if info:
                raise RecordingBusy(info)
            continue
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump({"session": None, "host_pid": os.getpid(), "starting": True,
                       "claimed_at": sessions.now_iso()}, fh)
        return
    raise RuntimeError(f"Could not claim {marker}; delete it if no recording is running.")


def _write_claim(root: Path, session: Path, pid: int) -> None:
    sessions.write_json(root / sessions.ACTIVE_FILE, {"session": str(session), "host_pid": pid, "starting": True,
                                                       "claimed_at": sessions.now_iso()})


class RecordingBusy(RuntimeError):
    """A recording is already starting or running."""

    def __init__(self, info: dict):
        self.info = info
        what = "starting" if info.get("starting") else "running"
        super().__init__(f"A recording is already {what}. Stop it first (`afkmode talk stop` or the hotkey).")


def _spawn(command: str, session: Path) -> subprocess.Popen:
    """Start a detached background process (`_host` recorder or `_overlay` indicator) for a session."""
    flags = 0
    if os.name == "nt":
        flags = subprocess.DETACHED_PROCESS | subprocess.CREATE_NEW_PROCESS_GROUP | subprocess.CREATE_NO_WINDOW
    return subprocess.Popen([python_for_background(), "-m", "afkmode_talk", command, str(session)],
                            creationflags=flags, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, close_fds=True)


def stop(cfg: dict, wait: float = 30.0) -> Path | None:
    root = Path(cfg["sessions_dir"])
    info = active(root)
    if not info:
        return None
    if not info.get("session"):
        raise RecordingBusy(info)            # claimed a moment ago; the session folder is not made yet
    session = Path(info["session"])
    (session / STOP_REQUEST).write_text(sessions.now_iso(), encoding="utf-8")
    deadline = time.time() + wait
    while time.time() < deadline:
        if sessions.status(session).get("state") not in ("starting", "recording", "stopping"):
            break
        time.sleep(0.2)
    return session


def _finish_mouse_meta(rec: dict, stats: dict) -> None:
    m = rec["mouse"]
    m.update(stats)
    video = ((rec.get("timeline") or {}).get("video") or [{}])[0]
    size = [video.get("width"), video.get("height")]
    if m.get("capture_size") and all(size) and list(m["capture_size"]) != size:
        mismatch = (f"The video is {size[0]}x{size[1]} but the assumed capture area is "
                    f"{m['capture_size'][0]}x{m['capture_size'][1]}: the origin is probably wrong "
                    "(see origin_source and monitors).")
        m["warning"] = f"{m['warning']} {mismatch}" if m.get("warning") else mismatch


def _wants_review(cfg: dict, meta: dict, doc: dict) -> bool:
    """A general recording belongs to no project, so there is nothing to review it against."""
    general = cfgmod.is_general((meta.get("project") or {}).get("name"))
    return bool(cfg.get("auto_review", True) and doc.get("segments") and not general)


def host(session: Path) -> int:
    """Long-running background process for one recording."""
    project_name = ((sessions.read_json(session / "session.json", {}) or {}).get("project") or {}).get("name")
    cfg = cfgmod.load(project_name)
    root = Path(cfg["sessions_dir"])
    sounds = cfg.get("sounds", True)
    backend = plat.get_backend()
    out = session / "recording.mkv"
    log = open(session / "ffmpeg.log", "w", encoding="utf-8", errors="replace")
    mouse_meta, mouse_log = None, None
    try:
        dpi = backend.capture.make_process_dpi_aware() if cfg["capture"].get("log_mouse", True) else None
        t0 = time.time()
        args, settings = build_ffmpeg_args(cfg, out, t0)
        proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=log, stderr=log,
                                creationflags=media.CREATE_NO_WINDOW)
        mouse_meta, mouse_log = backend.capture.start_cursor_log(cfg, session, settings, round(t0, 3), dpi)
    except Exception as exc:
        log.close()
        (root / sessions.ACTIVE_FILE).unlink(missing_ok=True)
        sessions.set_status(session, "failed", error=str(exc))
        backend.notify.sound("error", sounds)
        backend.notify.message("Point and Talk: recording failed", str(exc), error=True, wait=True)
        return 1

    sessions.write_json(root / sessions.ACTIVE_FILE, {"session": str(session), "host_pid": os.getpid(),
                                                       "ffmpeg_pid": proc.pid, "started_at": sessions.now_iso()})
    meta = sessions.read_json(session / "session.json", {})
    meta["recording"] = {"file": out.name, "settings": settings, "command": args, "started_at": sessions.now_iso(),
                         "started_at_unix": round(t0, 3)}
    if mouse_meta:
        meta["recording"]["mouse"] = mouse_meta
    sessions.write_json(session / "session.json", meta)

    # Recording is live once ffmpeg has written the output header, which needs the first frames of every
    # input. (Waiting for the file to grow instead delayed the beep by ~5 s: MKV buffers its first cluster.)
    started = False
    deadline = time.time() + 15
    log_path = session / "ffmpeg.log"
    while time.time() < deadline and proc.poll() is None:
        try:
            if "Output #0" in log_path.read_text(encoding="utf-8", errors="replace"):
                started = True
                break
        except OSError:
            pass
        time.sleep(0.05)
    if not started:
        if proc.poll() is None:
            proc.kill()
        proc.wait()
        if mouse_log:
            mouse_log.stop()
        log.close()
        tail = (session / "ffmpeg.log").read_text(encoding="utf-8", errors="replace").strip().splitlines()[-6:]
        error = "ffmpeg did not start recording:\n" + "\n".join(tail)
        sessions.set_status(session, "failed", error=error)
        (root / sessions.ACTIVE_FILE).unlink(missing_ok=True)
        backend.notify.sound("error", sounds)
        backend.notify.message("Point and Talk: recording failed", error, error=True, wait=True)
        return 1

    sessions.set_status(session, "recording")
    backend.notify.sound("start", sounds)

    stop_file = session / STOP_REQUEST
    while proc.poll() is None and not stop_file.exists():
        time.sleep(0.25)

    ended_unix = time.time()
    clean = proc.poll() is None
    if clean:
        sessions.set_status(session, "stopping")
        try:
            proc.stdin.write(b"q")
            proc.stdin.flush()
            proc.wait(timeout=60)
        except Exception:
            proc.kill()
            proc.wait()
            clean = False
    mouse_stats = mouse_log.stop() if mouse_log else None
    log.close()
    stop_file.unlink(missing_ok=True)
    (root / sessions.ACTIVE_FILE).unlink(missing_ok=True)

    meta = sessions.read_json(session / "session.json", {})
    meta["recording"]["stopped_at"] = sessions.now_iso()
    meta["recording"]["ended_at_unix"] = round(ended_unix, 3)
    meta["recording"]["ffmpeg_exit_code"] = proc.returncode
    try:
        tl = media.timeline(out)
        meta["recording"]["timeline"] = tl
        meta["recording"]["duration_s"] = tl["duration"]
    except Exception as exc:
        meta["recording"]["timeline_error"] = str(exc)
    if mouse_stats is not None and meta["recording"].get("mouse"):
        _finish_mouse_meta(meta["recording"], mouse_stats)
    sessions.write_json(session / "session.json", meta)

    _run_end_hooks(session, cfg, meta, t0, ended_unix)

    if not clean or proc.returncode not in (0, None):
        sessions.set_status(session, "interrupted", error=f"ffmpeg ended unexpectedly (exit code {proc.returncode}); "
                            "the partial recording is kept. See ffmpeg.log.")
        backend.notify.sound("error", sounds)
        backend.notify.message("Point and Talk: recording interrupted",
                               f"ffmpeg stopped unexpectedly. The partial recording is kept in\n{session}", error=True)
    else:
        sessions.set_status(session, "recorded")
        backend.notify.sound("stop", sounds)

    if cfg.get("auto_process", True) and out.exists():
        from . import transcribe
        try:
            doc = transcribe.process(session, cfg)
            backend.notify.sound("done", sounds)
            if cfg.get("open_folder", True):
                backend.notify.open_folder(session, select=session / "transcript.md")
            if _wants_review(cfg, meta, doc):
                from . import review
                try:
                    review.open_window(session)
                except Exception as exc:     # the transcript is fine; only the review did not open
                    (session / "review-error.txt").write_text(traceback.format_exc(), encoding="utf-8")
                    backend.notify.message("Point and Talk: review did not open",
                                           f"{exc}\n\nOpen it with: afkmode talk review {session.name}", error=True)
            if doc.get("warnings"):
                backend.notify.message("Point and Talk: check the microphone", " ".join(doc["warnings"]), error=True)
        except Exception as exc:
            backend.notify.sound("error", sounds)
            backend.notify.message("Point and Talk: transcription failed",
                                   f"{exc}\n\nSession: {session}\nRetry with: afkmode talk process {session.name}",
                                   error=True, wait=True)
            (session / "processing-error.txt").write_text(traceback.format_exc(), encoding="utf-8")
            return 1
    return 0


def _run_end_hooks(session: Path, cfg: dict, meta: dict, started_unix: float, ended_unix: float) -> None:
    """Collect game events and artifacts. Never fails the recording."""
    try:
        project = meta.get("project") or {}
        name = project.get("name")
        _, path = cfgmod.resolve_project(cfg, name)
        if path is None and project.get("path"):
            path = Path(project["path"])
        file_start = ((meta.get("recording") or {}).get("timeline") or {}).get("file_start")
        ext = extensions.Extensions(cfg)
        ctx = _context(session, name, path, cfg, started_at_unix=started_unix, ended_at_unix=ended_unix)
        extensions.finish_session(session, cfg, ext, ctx, file_start)
    except Exception:
        (session / "hooks-error.txt").write_text(traceback.format_exc(), encoding="utf-8")
