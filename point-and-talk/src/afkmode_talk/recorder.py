"""Start/stop screen + microphone recording with ffmpeg.

`start` captures project identity, creates the session folder and launches a detached host process. The host
runs ffmpeg, waits for a stop request, stops ffmpeg gracefully (the `q` key on stdin, so the file is
finalised), runs the end-of-session extension hooks, then transcribes the session when auto_process is on.

Timestamps: every input uses the wall clock and ffmpeg keeps them (-copyts) minus the launch time, so the
screen and microphone streams share one timeline and their real start offset is preserved in the file.
The host also logs the cursor, keyboard and gamepad transitions, and collects game events against the same t0. It runs
the hold-to-draw marker and tells games about it in live_state.json (livestate.py); ffmpeg never stops for that.

Pause and resume (`pause_toggle`, the pause hotkey) stop ffmpeg and the cursor log, then record a new segment on the
same settings; stop joins the segments into recording.mkv without the paused time (see segments.py).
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
from . import annotations, extensions, livestate, media, metadata, notify, segments, sessions
from . import platform as plat

STOP_REQUEST = "stop.request"
PAUSE_REQUEST = "pause.request"
MIC_POLL_S = 1.0                             # how often a recording that follows the default microphone checks it
MIC_GONE_WAIT_S = 4                          # seconds to wait for a new default when the recorded microphone vanished
# States in which the host process owns the session.
LIVE_STATES = ("starting", "recording", "pausing", "paused", "resuming", "stopping")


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
    if session and session.is_dir() and sessions.status(session).get("state") in LIVE_STATES:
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
        if sessions.status(session).get("state") not in LIVE_STATES:
            break
        time.sleep(0.2)
    return session


def pause_toggle(cfg: dict, wait: float = 30.0) -> str:
    """Pause the running recording, or resume a paused one, whatever its project.

    Returns "paused", "resumed", "idle" (nothing is recording: a no-op), "busy" (starting, stopping, or a pause
    or resume still in progress) or "ended" (the recording ended instead, e.g. it could not resume)."""
    root = Path(cfg["sessions_dir"])
    info = active(root)
    if not info:
        return "idle"
    if info.get("starting") or not info.get("session"):
        return "busy"
    session = Path(info["session"])
    state = sessions.status(session).get("state")
    if state == "recording":
        request, target, result = "pause", "paused", "paused"
    elif state == "paused":
        request, target, result = "resume", "recording", "resumed"
    else:
        return "busy"
    marker = session / PAUSE_REQUEST
    try:
        with open(marker, "x", encoding="utf-8") as fh:   # one request at a time
            fh.write(request)
    except FileExistsError:
        return "busy"
    deadline = time.time() + wait
    while time.time() < deadline:
        state = sessions.status(session).get("state")
        if state == target and not marker.exists():
            return result
        if state not in LIVE_STATES:
            return "ended"
        time.sleep(0.1)
    return "busy"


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


def _wait_live(proc, log_path: Path, offset: int = 0, timeout: float = 15.0) -> bool:
    """True once ffmpeg has written the output header ("Output #0" in its log after ``offset`` bytes), which needs
    the first frames of every input. (Waiting for the file to grow instead delayed the beep by ~5 s: MKV buffers
    its first cluster.)"""
    deadline = time.time() + timeout
    while time.time() < deadline and proc.poll() is None:
        try:
            with open(log_path, "rb") as fh:
                fh.seek(offset)
                if b"Output #0" in fh.read():
                    return True
        except OSError:
            pass
        time.sleep(0.05)
    return False


def _stop_ffmpeg(proc) -> bool:
    """Ask ffmpeg to finish its file (the `q` key), so the file is finalised. False when it had to be killed."""
    try:
        proc.stdin.write(b"q")
        proc.stdin.flush()
        proc.wait(timeout=60)
        return True
    except Exception:
        proc.kill()
        proc.wait()
        return False


def _log_tail(log_path: Path, offset: int = 0) -> str:
    try:
        with open(log_path, "rb") as fh:
            fh.seek(offset)
            text = fh.read().decode("utf-8", errors="replace")
    except OSError:
        return ""
    return "\n".join(text.strip().splitlines()[-6:])


def _pinned(cfg: dict, settings: dict, mic: str | None = None) -> dict:
    """The settings a resumed segment records with: the capture backend, monitor and microphones the first segment
    resolved, so `monitor: cursor` is not re-evaluated and every segment can be joined. The microphone is ``mic``
    when given (a switch to the new default device); with `mic_device: default` it is resolved again, so a resume
    records from the device in use now; otherwise it is the one the last segment recorded."""
    cap = dict(cfg["capture"], backend=settings.get("backend"))
    if settings.get("backend") == "ddagrab":
        cap["monitor"] = settings.get("monitor")
    follows = str(settings.get("mic_setting") or "").strip().lower() == "default"
    mic = mic or ("default" if follows else settings.get("mic_device"))
    aud = dict(cfg["audio"], mic_device=mic, system_device=settings.get("system_device"))
    return {**cfg, "capture": cap, "audio": aud}


def _take_request(path: Path) -> str | None:
    try:
        text = path.read_text(encoding="utf-8").strip()
    except OSError:
        return None
    path.unlink(missing_ok=True)
    return text


def _save_recording(session: Path, **values) -> None:
    meta = sessions.read_json(session / "session.json", {})
    meta["recording"].update(values)
    sessions.write_json(session / "session.json", meta)


class _NoCompanions:
    """What the host holds when no companion endpoint is configured: every call does nothing."""

    def set_state(self, *a, **k): pass
    def wait_finalized(self, *a, **k): pass
    def close(self, *a, **k): pass


def _companions(session: Path, cfg: dict, project: str | None):
    """The participants' connections (companions.py), or a stand-in that does nothing when none is configured,
    so a project without endpoints loads no module and runs no thread."""
    raw = cfg.get("companions")
    if not (isinstance(raw, dict) and raw.get("endpoints")):
        return _NoCompanions()
    try:
        from . import companions
        return companions.Manager(session, cfg, project).start()
    except Exception:
        (session / "companions-error.txt").write_text(traceback.format_exc(), encoding="utf-8")
        return _NoCompanions()


def host(session: Path) -> int:
    """Long-running background process for one recording."""
    project_name = ((sessions.read_json(session / "session.json", {}) or {}).get("project") or {}).get("name")
    cfg = cfgmod.load(project_name)
    comp = _companions(session, cfg, project_name)
    try:
        return _record(session, cfg, comp)
    finally:
        comp.close("interrupted")            # a no-op once the session was closed properly


def _record(session: Path, cfg: dict, comp) -> int:
    root = Path(cfg["sessions_dir"])
    sounds = cfg.get("sounds", True)
    backend = plat.get_backend()
    out = session / "recording.mkv"
    log_path = session / "ffmpeg.log"
    log = open(log_path, "w", encoding="utf-8", errors="replace")
    mouse_meta, mouse_log = None, None
    try:
        wants_pixels = cfg["capture"].get("log_mouse", True) or cfg.get("draw_hotkey")
        dpi = backend.capture.make_process_dpi_aware() if wants_pixels else None
        t0 = time.time()
        args, settings = build_ffmpeg_args(cfg, out, t0)
        proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=log, stderr=log,
                                creationflags=media.CREATE_NO_WINDOW)
        mouse_meta, mouse_log = backend.capture.start_cursor_log(cfg, session, settings, round(t0, 3), dpi)
    except Exception as exc:
        log.close()
        (root / sessions.ACTIVE_FILE).unlink(missing_ok=True)
        sessions.set_status(session, "failed", error=str(exc))
        comp.close("discarded", "capture did not start")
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

    if not _wait_live(proc, log_path):
        if proc.poll() is None:
            proc.kill()
        proc.wait()
        if mouse_log:
            mouse_log.stop()
        log.close()
        error = "ffmpeg did not start recording:\n" + _log_tail(log_path)
        sessions.set_status(session, "failed", error=error)
        (root / sessions.ACTIVE_FILE).unlink(missing_ok=True)
        comp.close("discarded", "capture did not start")
        backend.notify.sound("error", sounds)
        backend.notify.message("Point and Talk: recording failed", error, error=True, wait=True)
        return 1

    input_meta, input_log = backend.capture.start_input_log(cfg, session, round(t0, 3))
    if input_meta:
        _save_recording(session, input=input_meta)
    live = livestate.LiveState(cfg["live_state_file"])
    live.set(recording=True)
    marker_meta, marker = backend.capture.start_marker(cfg, session, settings, round(t0, 3), live)
    if marker_meta:
        _save_recording(session, annotations=marker_meta)
    sessions.set_status(session, "recording")
    spans = [{"start_unix": round(t0, 3), "end_unix": None}]   # the participants' intervals (companions.py)
    comp.set_state("recording", t0=t0, intervals=spans)
    backend.notify.sound("start", sounds)
    if settings.get("mic_warning"):
        backend.notify.message("Point and Talk: microphone", settings["mic_warning"])

    # Pause stops ffmpeg and the cursor log; resume starts a new segment on the same settings (segments.py).
    stop_file, pause_file = session / STOP_REQUEST, session / PAUSE_REQUEST
    done: list[dict] = []                    # finished segments, once the recording has been paused
    seg = {"file": out.name, "t0_unix": round(t0, 3), "mic_device": settings.get("mic_device")}
    pauses: list[dict] = []
    live_at, active_s = time.time(), 0.0
    failure = None
    # With `mic_device: default` a change of the system's default recording device (or ffmpeg ending because its
    # microphone went away) switches microphones: a pause and an immediate resume on the new device, with no beep.
    next_mic_check = time.time() + MIC_POLL_S
    while not stop_file.exists():
        ended = proc is not None and proc.poll() is not None
        switch_to = None
        if proc is not None and (ended or time.time() >= next_mic_check):
            next_mic_check = time.time() + MIC_POLL_S
            for _ in range(MIC_GONE_WAIT_S if ended else 1):   # an unplugged default takes a moment to move on
                try:
                    switch_to = backend.capture.followed_mic(settings)
                except Exception:
                    switch_to = None
                if switch_to or not ended:
                    break
                time.sleep(1.0)
        if ended and not switch_to:
            break                            # ffmpeg ended by itself
        request = "switch" if switch_to else _take_request(pause_file)
        if request in ("pause", "switch") and proc is not None:
            if marker:
                marker.pause()               # first: a drawing in progress ends inside the recorded time
            sessions.set_status(session, "pausing", active_s=round(active_s, 3))
            if mouse_log:
                mouse_log.pause()
            if input_log:
                input_log.pause()
            paused_at = time.time()
            active_s += paused_at - live_at
            seg["end_unix"] = round(paused_at, 3)
            stopped = _stop_ffmpeg(proc)
            seg["ffmpeg_exit_code"], proc = proc.returncode, None
            if seg["file"] == out.name and out.exists():   # first pause: the recording so far becomes segment 1
                first = segments.segment_path(session, 1)
                first.parent.mkdir(exist_ok=True)
                os.replace(out, first)
                seg["file"] = first.relative_to(session).as_posix()
            if request != "switch":
                done.append(segments.describe(session, seg))
            elif seg["file"] != out.name and (session / seg["file"]).exists():
                try:
                    done.append(segments.describe(session, seg))
                except Exception:            # the microphone vanished mid-write: drop what cannot be read
                    pass
            pause = {"paused_at_unix": round(paused_at, 3), "resumed_at_unix": None}
            if request == "switch":
                pause.update(reason="mic_switch", from_mic=settings.get("mic_device"), to_mic=switch_to)
            pauses.append(pause)
            spans[-1]["end_unix"] = round(paused_at, 3)
            comp.set_state("paused", "device" if request == "switch" else "user", intervals=spans)
            _save_recording(session, segments=done, pauses=pauses)
            if request == "pause" and (not stopped or seg["ffmpeg_exit_code"] != 0):
                failure = f"ffmpeg did not stop cleanly when pausing (exit code {seg['ffmpeg_exit_code']})"
                break
            if request == "pause":
                sessions.set_status(session, "paused", active_s=round(active_s, 3))
                backend.notify.sound("pause", sounds)
        if request in ("resume", "switch") and proc is None:
            sessions.set_status(session, "resuming", active_s=round(active_s, 3))
            path = segments.segment_path(session, len(done) + 1)
            offset = log_path.stat().st_size if log_path.exists() else 0
            t0_seg = time.time()
            try:
                seg_args, seg_settings = build_ffmpeg_args(_pinned(cfg, settings, switch_to), path, t0_seg)
                proc = subprocess.Popen(seg_args, stdin=subprocess.PIPE, stdout=log, stderr=log,
                                        creationflags=media.CREATE_NO_WINDOW)
            except Exception as exc:
                failure = f"Could not resume the recording: {exc}"
                break
            seg = {"file": path.relative_to(session).as_posix(), "t0_unix": round(t0_seg, 3),
                   "mic_device": seg_settings.get("mic_device")}
            _save_recording(session, segments=done + [seg])   # findable by `process` if this host dies
            if not _wait_live(proc, log_path, offset):
                if proc.poll() is None:
                    proc.kill()
                proc.wait()
                proc = None
                path.unlink(missing_ok=True)
                _save_recording(session, segments=done)
                failure = "ffmpeg did not start again after the pause:\n" + _log_tail(log_path, offset)
                break
            live_at = time.time()
            spans.append({"start_unix": round(t0_seg, 3), "end_unix": None})
            comp.set_state("recording", intervals=spans)
            pauses[-1]["resumed_at_unix"] = round(live_at, 3)
            _save_recording(session, pauses=pauses)
            if seg_settings.get("mic_device") != settings.get("mic_device"):
                source = "windows-default" if request == "switch" else seg_settings.get("mic_source")
                settings.update(mic_device=seg_settings.get("mic_device"), mic_source=source)
                meta = sessions.read_json(session / "session.json", {})
                meta["recording"]["settings"].update(mic_device=settings["mic_device"],
                                                     mic_source=settings["mic_source"])
                sessions.write_json(session / "session.json", meta)   # the badge shows the microphone now recorded
            if mouse_log:
                mouse_log.resume()
            if input_log:
                input_log.resume()
            if marker:
                marker.resume()
            sessions.set_status(session, "recording", active_s=round(active_s, 3))
            if request == "resume":
                backend.notify.sound("resume", sounds)
        time.sleep(0.25)

    marker_stats = marker.stop() if marker else None
    live.close()
    input_stats = input_log.stop() if input_log else None
    ended_unix = time.time()
    clean = failure is None
    if spans[-1]["end_unix"] is None:
        spans[-1]["end_unix"] = round(ended_unix, 3)
    comp.set_state("stopping", intervals=spans)
    if proc is not None:
        if proc.poll() is None:
            sessions.set_status(session, "stopping")
            clean = _stop_ffmpeg(proc) and clean
        else:
            clean = False
        returncode = proc.returncode
    else:
        sessions.set_status(session, "stopping")
        returncode = done[-1].get("ffmpeg_exit_code") if done else None
    mouse_stats = mouse_log.stop() if mouse_log else None
    log.close()
    stop_file.unlink(missing_ok=True)
    pause_file.unlink(missing_ok=True)
    (root / sessions.ACTIVE_FILE).unlink(missing_ok=True)

    if done:                                 # paused at least once: join the segments into recording.mkv
        if proc is not None:
            seg.update(end_unix=round(ended_unix, 3), ffmpeg_exit_code=proc.returncode)
            done.append(segments.describe(session, seg))
        if pauses and pauses[-1]["resumed_at_unix"] is None:
            pauses[-1]["stopped_while_paused"] = True
        _save_recording(session, segments=done, pauses=pauses,
                        paused_s=round(sum((p["resumed_at_unix"] or ended_unix) - p["paused_at_unix"]
                                           for p in pauses), 3))
        try:
            segments.finalize(session)
        except Exception as exc:
            clean = False
            failure = (f"The recorded segments could not be joined: {exc} They are kept in "
                       f"{session / segments.DIR}; retry with `afkmode talk process {session.name}`.")

    meta = sessions.read_json(session / "session.json", {})
    meta["recording"]["stopped_at"] = sessions.now_iso()
    meta["recording"]["ended_at_unix"] = round(ended_unix, 3)
    meta["recording"]["ffmpeg_exit_code"] = returncode
    if not done:
        meta["recording"]["active_intervals"] = [{"start_unix": round(t0, 3), "end_unix": round(ended_unix, 3),
                                                  "offset_s": 0.0}]
    try:
        tl = media.timeline(out)
        meta["recording"]["timeline"] = tl
        meta["recording"]["duration_s"] = tl["duration"]
        annotations.add_video_times(session, tl["file_start"])
    except Exception as exc:
        meta["recording"]["timeline_error"] = str(exc)
    if mouse_stats is not None and meta["recording"].get("mouse"):
        _finish_mouse_meta(meta["recording"], mouse_stats)
    if input_stats is not None:
        meta["recording"]["input"].update(input_stats)
    if marker_stats is not None:
        meta["recording"]["annotations"].update(marker_stats)
    sessions.write_json(session / "session.json", meta)

    _take_in_participants(session, cfg, comp, ended_unix)
    _run_end_hooks(session, cfg, meta, t0, ended_unix)
    _merge_participant_context(session, comp)

    if failure or not clean or returncode not in (0, None):
        error = failure or (f"ffmpeg ended unexpectedly (exit code {returncode}); the partial recording is kept. "
                            "See ffmpeg.log.")
        sessions.set_status(session, "interrupted", error=error)
        comp.close("interrupted", "the recording ended on an error")
        backend.notify.sound("error", sounds)
        backend.notify.message("Point and Talk: recording interrupted",
                               f"{error}\n\nWhat was recorded is kept in\n{session}", error=True)
    else:
        sessions.set_status(session, "recorded")
        comp.close("ended")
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
        rec = meta.get("recording") or {}
        file_start = (rec.get("timeline") or {}).get("file_start")
        active_intervals = rec.get("active_intervals")
        ext = extensions.Extensions(cfg)
        ctx = _context(session, name, path, cfg, started_at_unix=started_unix, ended_at_unix=ended_unix)
        if active_intervals:
            ctx["active_intervals_unix"] = [[iv["start_unix"], iv["end_unix"]] for iv in active_intervals]
        extensions.finish_session(session, cfg, ext, ctx, file_start, active_intervals)
    except Exception:
        (session / "hooks-error.txt").write_text(traceback.format_exc(), encoding="utf-8")


def _take_in_participants(session: Path, cfg: dict, comp, ended_unix: float) -> None:
    """Wait for the participants to hand over (counted from the stop), then take in their manifests and list them
    in session.json. Never fails the recording: an error is written beside the session."""
    if isinstance(comp, _NoCompanions):
        return
    try:
        from . import companions, participants
        s = companions.settings(cfg)
        comp.wait_finalized(ended_unix + s["finalize_timeout_s"])
        entries, summary = comp.report()
        participants.store(session, participants.take_in_all(session, s, entries), summary)
    except Exception:
        (session / "companions-error.txt").write_text(traceback.format_exc(), encoding="utf-8")


def _merge_participant_context(session: Path, comp) -> None:
    """After the end hooks wrote events.jsonl: add the participants' context lines and the marks to it."""
    if isinstance(comp, _NoCompanions):
        return
    try:
        from . import participants
        participants.merge_context(session)
    except Exception:
        (session / "companions-error.txt").write_text(traceback.format_exc(), encoding="utf-8")
