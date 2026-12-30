"""Command line: ``afkmode talk <command>`` (through the ``afkmode.commands`` entry point) and ``afkmode-talk``."""

from __future__ import annotations

import argparse
import json
import os
import shutil
import sys
import traceback
from datetime import datetime
from pathlib import Path

from afkmode_core.config import ConfigError

from . import SKILL_DIR, WEB_DIR, __version__
from . import config as cfgmod
from . import media, notify, recorder, sessions
from . import platform as plat


def _root(cfg) -> Path:
    return Path(cfg["sessions_dir"])


def _session(cfg, ref, project=None) -> Path:
    return sessions.resolve(_root(cfg), ref, project)


def _print(data) -> None:
    # ASCII escapes survive any console code page (cp1252 consoles mangle accented text otherwise).
    print(json.dumps(data, indent=2, ensure_ascii=True, default=str))


def _background() -> bool:
    """True when started by the hotkey through pythonw (no console to report to)."""
    return sys.stdout is None or Path(sys.executable).name.lower() == "pythonw.exe"


def skill_path() -> Path:
    """Folder of the review skill: the packaged copy, or the repository's ``skills`` folder in a source checkout."""
    if (SKILL_DIR / "SKILL.md").is_file():
        return SKILL_DIR
    source = Path(__file__).resolve().parents[2] / "skills" / "point-and-talk-review"
    if (source / "SKILL.md").is_file():
        return source
    raise FileNotFoundError("The review skill folder was not found in this installation.")


def _config(a, project=None):
    return cfgmod.load(project if project is not None else getattr(a, "project", None))


# --- recording --------------------------------------------------------------------------------------------

def cmd_toggle(cfg, a):
    toggle(cfg, project=a.project, build=a.build, note=a.note)


def toggle(cfg, project=None, build=None, note=None, press_sound=True) -> str:
    """Start a recording, or stop the running one. A press while one is still starting is ignored, so a
    double press never makes a parallel recording or stops a recording before it begins.
    Returns "started", "stopped" or "busy". The hotkey listener calls this in-process."""
    sounds = cfg.get("sounds", True)
    info = recorder.active(_root(cfg))
    if info and info.get("starting"):
        notify.sound("busy", sounds)
        print("A recording is still starting; press ignored.")
        return "busy"
    if info:
        _stop(cfg)
        return "stopped"
    if press_sound:
        notify.sound("press", sounds)
    try:
        session = recorder.start(cfg, project=project, build=build, note=note)
    except recorder.RecordingBusy:
        notify.sound("busy", sounds)
        print("A recording is still starting; press ignored.")
        return "busy"
    print(f"Recording: {session}\nStop with the hotkey or `afkmode talk stop`.")
    return "started"


def pause_toggle(cfg) -> str:
    """Pause the running recording or resume a paused one (the pause hotkey runs this). Does nothing when idle."""
    result = recorder.pause_toggle(cfg)
    messages = {"paused": "Paused: nothing is recorded until you resume (same hotkey or `afkmode talk pause`).",
                "resumed": "Resumed recording.",
                "idle": "No recording is running; nothing to pause.",
                "busy": "The recording is starting, stopping, or still pausing or resuming; press ignored.",
                "ended": "The recording ended instead; see `afkmode talk status`."}
    if result == "busy":
        notify.sound("busy", cfg.get("sounds", True))
    print(messages[result])
    return result


def cmd_pause(cfg, a):
    pause_toggle(cfg)


def cmd_start(cfg, a):
    notify.sound("press", cfg.get("sounds", True))
    session = recorder.start(cfg, project=a.project, build=a.build, note=a.note)
    print(f"Recording: {session}\nStop with the hotkey or `afkmode talk stop`.")


def cmd_stop(cfg, a):
    _stop(cfg)


def _stop(cfg):
    session = recorder.stop(cfg)
    if not session:
        print("No recording is running.")
        return
    st = sessions.status(session)
    print(f"Stopped: {session} ({st.get('state')}).")
    if cfg.get("auto_process", True):
        print("Transcription runs in the background; check progress with `afkmode talk status`.")


def cmd_status(cfg, a):
    root = _root(cfg)
    act = recorder.active(root)
    out = {"sessions_dir": str(root), "recording": act}
    try:
        s = _session(cfg, a.session)
        st = sessions.status(s)
        out["session"] = {"id": s.name, "path": str(s), "state": st.get("state"), "progress": st.get("progress"),
                          "error": st.get("error"), "updated_at": st.get("updated_at")}
    except FileNotFoundError as exc:
        out["session"] = None
        out["note"] = str(exc)
    _print(out)


# --- sessions ---------------------------------------------------------------------------------------------

def cmd_process(cfg, a):
    from . import transcribe
    if a.pending:
        targets = [s for s in sessions.all_sessions(_root(cfg))
                   if sessions.status(s).get("state") in ("recorded", "interrupted", "failed", "imported")]
        if not targets:
            print("Nothing pending.")
    else:
        targets = [_session(cfg, a.session, a.project)]
    overrides = {"model": a.model, "language": a.language, "device": a.device}
    failed = 0
    for s in targets:
        print(f"== {s.name}")
        try:
            transcribe.process(s, cfg, force=a.force, track=a.track, overrides=overrides, echo=print)
            print(f"   {s / 'transcript.md'}")
        except Exception as exc:
            failed += 1
            print(f"   FAILED: {exc}", file=sys.stderr)
    return 1 if failed else 0


def cmd_import(cfg, a):
    from . import metadata
    src = Path(a.video).resolve()
    if not src.is_file():
        raise FileNotFoundError(src)
    name, path = cfgmod.resolve_project(cfg, a.project or cfg.get("default_project"))
    recorded = datetime.fromtimestamp(src.stat().st_mtime)
    session = sessions.new_session_dir(_root(cfg), name, when=recorded)
    dest = session / f"recording{src.suffix.lower()}"
    if a.move:
        shutil.move(str(src), dest)
    else:
        shutil.copy2(src, dest)
    project = metadata.project_identity(name, path)
    project["identity_captured"] = "at import, not at recording start: branch/commit may differ from what was played"
    tl = media.timeline(dest)
    sessions.write_json(session / "session.json", {
        "schema": 1, "session_id": session.name, "created_at": sessions.now_iso(), "project": project,
        "note": a.note,
        "recording": {"file": dest.name, "imported_from": str(src), "moved": bool(a.move),
                      "file_modified_at": recorded.isoformat(), "settings": {"mic_track": a.track or 0},
                      "timeline": tl, "duration_s": tl["duration"]},
        "transcription": None, "tool_version": __version__,
    })
    sessions.set_status(session, "imported")
    print(f"Imported: {session}")
    if not a.no_process:
        from . import transcribe
        transcribe.process(session, cfg, track=a.track, echo=print)


def cmd_import_bundle(cfg, a):
    from . import bundle
    try:
        bundle.import_bundle(Path(a.bundle), cfg, project=a.project, commit=a.commit, branch=a.branch, build=a.build,
                             note=a.note, tester=a.tester, max_gb=a.max_gb, process=not a.no_process, echo=print)
    except bundle.BundleError as exc:
        print(f"error: the bundle was not imported: {exc}", file=sys.stderr)
        return 2


def cmd_attach(cfg, a):
    from . import companions, participants
    session = _session(cfg, a.session)
    name = ((sessions.read_json(session / "session.json", {}) or {}).get("project") or {}).get("name")
    settings = companions.settings(cfgmod.load(name) if name else cfg)
    try:
        entry = participants.attach(session, Path(a.manifest), settings, mode=a.intake)
    except participants.ManifestError as exc:
        print(f"error: the manifest was not taken in: {exc}", file=sys.stderr)
        return 2
    _print({k: entry.get(k) for k in ("participant", "folder", "result", "intake", "attachments", "refused",
                                      "context_files")})


def cmd_context(cfg, a):
    from . import context, frames
    session = _session(cfg, a.session, a.project)
    if a.timeline:
        data = context.timeline(session)
        text = None if a.json else context.format_timeline(data)
    else:
        if a.t is None:
            raise SystemExit("Give -t TIME (the transcript's [mm:ss.s] or seconds), or --timeline.")
        before = a.window if a.window is not None else a.before
        after = a.window if a.window is not None else a.after
        data = context.at_moment(session, frames.parse_time(a.t), before=before, after=after)
        text = None if a.json else context.format_moment(data)
    if text is None:
        _print(data)
    else:
        if hasattr(sys.stdout, "reconfigure"):
            sys.stdout.reconfigure(errors="replace")     # a label in any script survives any console code page
        print(text)


def cmd_list(cfg, a):
    rows = []
    for s in sessions.all_sessions(_root(cfg))[::-1]:
        meta = sessions.read_json(s / "session.json", {})
        p = meta.get("project") or {}
        if a.project and (p.get("name") or "").lower() != a.project.lower():
            continue
        rows.append({"id": s.name, "state": sessions.status(s).get("state"), "project": p.get("name"),
                     "branch": p.get("branch"), "duration_s": (meta.get("recording") or {}).get("duration_s"),
                     "path": str(s)})
        if len(rows) >= a.limit:
            break
    _print(rows)


def cmd_latest(cfg, a):
    s = _session(cfg, "latest", a.project)
    print(s if a.path_only else json.dumps({"id": s.name, "path": str(s), "state": sessions.status(s).get("state"),
                                            "transcript": str(s / "transcript.md"),
                                            "recording": str(sessions.recording_file(s))}, indent=2))


def cmd_show(cfg, a):
    s = _session(cfg, a.session, a.project)
    _print({"path": str(s), "status": sessions.status(s), "session": sessions.read_json(s / "session.json")})


# --- evidence ---------------------------------------------------------------------------------------------

def cmd_frames(cfg, a):
    from . import frames
    _print(frames.extract(_session(cfg, a.session), [frames.parse_time(t) for t in a.t], width=a.width, fmt=a.format,
                          crop=a.crop, mark_cursor=a.mark_cursor, mark_input=a.mark_input))


def cmd_range(cfg, a):
    from . import frames
    _print(frames.extract_range(_session(cfg, a.session), frames.parse_time(a.start), frames.parse_time(a.end),
                                a.fps, width=a.width, crop=a.crop, mark_cursor=a.mark_cursor))


def cmd_sheet(cfg, a):
    from . import frames
    if a.around is not None:
        t = frames.parse_time(a.around)
        start, end = t - a.before, t + a.after
    elif a.start is not None and a.end is not None:
        start, end = frames.parse_time(a.start), frames.parse_time(a.end)
    else:
        raise SystemExit("Give --around T, or --from and --to.")
    times = frames.range_times(max(0.0, start), end, count=a.count)
    _print(frames.sheet(_session(cfg, a.session), times, cols=a.cols, thumb_width=a.thumb_width, title=a.title,
                        crop=a.crop, mark_cursor=a.mark_cursor, mark_input=a.mark_input))


def cmd_mouse(cfg, a):
    from . import frames, mouse
    if not a.t and (a.start is None or a.end is None):
        raise SystemExit("Give -t T (repeatable), or --from and --to.")
    _print(mouse.query(_session(cfg, a.session), times=[frames.parse_time(t) for t in a.t or []], window=a.window,
                       start=frames.parse_time(a.start) if a.start is not None else None,
                       end=frames.parse_time(a.end) if a.end is not None else None, every=a.every, crop=a.crop))


def cmd_input(cfg, a):
    from . import frames, input_track
    if (a.start is None) != (a.end is None) or (not a.t and a.start is None):
        raise SystemExit("Give -t T (repeatable), or --from and --to.")
    _print(input_track.query(_session(cfg, a.session), times=[frames.parse_time(t) for t in a.t or []],
                             window=a.window, start=frames.parse_time(a.start) if a.start is not None else None,
                             end=frames.parse_time(a.end) if a.end is not None else None, device=a.device))


def cmd_glitches(cfg, a):
    from . import frames, glitches
    _print(glitches.find(_session(cfg, a.session), frames.parse_time(a.start), frames.parse_time(a.end),
                         crop=a.crop, top=a.top, threshold=a.threshold))


def cmd_clip(cfg, a):
    from . import frames
    _print(frames.clip(_session(cfg, a.session), frames.parse_time(a.start), frames.parse_time(a.end),
                       with_audio=not a.no_audio, width=a.width))


def cmd_review(cfg, a):
    from . import review
    session = _session(cfg, a.session, a.project)
    name = ((sessions.read_json(session / "session.json", {}) or {}).get("project") or {}).get("name")
    return review.run(session, cfgmod.load(name) if name else cfg, pause=a.pause)


def cmd_triage_page(cfg, a):
    from . import triage
    try:
        session = _session(cfg, a.session, a.project)
        result = triage.build_page(session, Path(a.page) if a.page is not True else None) if a.page else triage.build(session, open_browser=not a.no_open)
    except triage.FindingsError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    _print(result)


def cmd_thumb(cfg, a):
    from . import frames, triage
    _print(triage.thumbnail(_session(cfg, a.session), a.id, t=frames.parse_time(a.t) if a.t is not None else None,
                            image=a.image, center=a.center, crop=a.crop, zoom=a.zoom, width=a.width))


def cmd_mockup(cfg, a):
    from . import mockup
    _print(mockup.render(_session(cfg, a.session), a.id, a.html, option=a.option, width=a.width, height=a.height,
                         seconds=a.seconds, fps=a.fps))


def cmd_file_issue(cfg, a):
    from . import evidence
    _print(evidence.file_issue(a.repo, a.title, a.body_file, a.attach, a.state, a.label, a.retry_missing))


def cmd_migrate_evidence(cfg, a):
    from . import evidence_migration
    _print(evidence_migration.migrate(a.repo, a.checkout, a.state, a.apply, a.retry_missing))


# --- setup and diagnostics ----------------------------------------------------------------------------------

def cmd_devices(cfg, a):
    _print(plat.require_supported("Device listing").capture.list_devices())


def _fail(msg):
    raise RuntimeError(msg)


def cmd_doctor(cfg, a):
    from .evidence import check_cli

    checks = {}

    def check(name, fn):
        try:
            checks[name] = {"ok": True, "detail": fn()}
        except Exception as exc:
            checks[name] = {"ok": False, "detail": str(exc)}

    backend = plat.get_backend()
    check("platform backend", lambda: backend.name if backend.is_supported else
          _fail(f"{backend.name}: not supported yet (Windows only)"))
    check("ffmpeg", lambda: media.tool("ffmpeg"))
    check("ffprobe", lambda: media.tool("ffprobe"))
    check("GitHub CLI (optional issue attachments)", check_cli)
    if backend.is_supported:
        for name, fn in backend.capture.doctor_checks(cfg).items():
            check(name, fn)
    root = _root(cfg)

    def writable():
        root.mkdir(parents=True, exist_ok=True)
        probe = root / ".write-test"
        probe.write_text("ok")
        probe.unlink()
        return str(root)
    check("sessions folder", writable)
    check("faster-whisper", lambda: __import__("faster_whisper").__version__)

    def cuda():
        from .transcribe import _add_cuda_dll_dirs
        _add_cuda_dll_dirs()
        import ctranslate2
        n = ctranslate2.get_cuda_device_count()
        return f"{n} CUDA device(s); ctranslate2 {ctranslate2.__version__}" if n else _fail("no CUDA device; CPU is used")
    check("CUDA", cuda)
    check("Pillow (contact sheets)", lambda: __import__("PIL").__version__)
    resolved = cfg.get("_resolved")
    check("config", lambda: ", ".join(s.path for s in resolved.sources if s.layer != "defaults")
          or _fail("no profile or project config found; defaults used"))
    _print({"python": sys.executable, "default_project": cfg.get("default_project"),
            "projects": sorted((cfg.get("_projects") or {}).keys()),
            "model": cfg["transcription"]["model"], "checks": checks})
    required = ("platform backend", "ffmpeg", "ffprobe", "microphone", "sessions folder", "faster-whisper")
    return 0 if all(c["ok"] for k, c in checks.items() if k in required) else 1


def cmd_fetch_model(cfg, a):
    """Download the configured model once, so later transcription works offline."""
    from .transcribe import prepare_model_env
    t = cfg["transcription"]
    prepare_model_env(t)
    from faster_whisper.utils import download_model
    name = a.model or t["model"]
    if Path(name).is_dir():
        print(f"{name} is a local model folder; nothing to download.")
        return
    path = download_model(name, cache_dir=t.get("models_dir"))
    print(f"Model {name} ready: {path}")


def cmd_hotkeys(cfg, a):
    from . import hotkeys
    if a.stop:
        print("Hotkey listener stopped." if hotkeys.stop_listener() else "No hotkey listener was running.")
        return 0
    if a.status:
        running = hotkeys.listener_running()
        print("Hotkey listener is running." if running else "Hotkey listener is not running.")
        return 0 if running else 1
    if a.list:
        pairs = cfgmod.hotkey_bindings(cfg, a.hotkey)
        for key, project in pairs:
            print(f"{key}\t{project or cfg.get('default_project') or '(no project)'}")
        pause_key, conflict = cfgmod.pause_binding(cfg, pairs)
        if pause_key:
            print(f"{pause_key}\tpause/resume")
        draw_key, draw_conflict = cfgmod.draw_binding(cfg, pairs, pause_key)
        if draw_key:
            print(f"{draw_key}\thold to draw while recording")
        for problem in filter(None, (conflict, draw_conflict)):
            print(f"warning: {problem}", file=sys.stderr)
        return 0
    return hotkeys.run(a.hotkey)


def cmd_setup(cfg, a):
    from . import setup
    backend = plat.require_supported("Shortcut setup")
    folders = backend.shortcuts.folders()
    exe = setup.find_executable(setup.GUI_EXE)
    actions = setup.plan_shortcuts(cfg, folders, exe, remove=a.remove)
    for line in setup.describe(actions):
        print(line)
    if a.dry_run:
        print("Dry run: nothing was changed.")
        return 0
    for line in setup.apply_plan(actions, backend):
        print(line)
    if a.remove:
        backend.hotkeys.stop_listener()
        print("The hotkey listener was stopped and will not start at sign-in.")
        return 0
    if not a.no_start:
        backend.hotkeys.stop_listener()                      # restart, so configuration changes apply
        backend.shortcuts.launch(Path(folders["startup"]) / setup.LISTENER_NAME)
        print("Started the hotkey listener; it also starts at every sign-in.")
    return 0


def cmd_skill_path(cfg, a):
    print(skill_path())


def web_dir() -> Path:
    """Folder of the browser recorder: the packaged copy, or the repository's ``web`` folder in a source checkout."""
    for folder in (WEB_DIR, Path(__file__).resolve().parents[2] / "web"):
        if (folder / "point-and-talk-recorder.js").is_file():
            return folder
    raise FileNotFoundError("The web recorder was not found in this installation.")


def cmd_web_recorder(cfg, a):
    import base64
    import hashlib
    import re
    folder = web_dir()
    script = folder / "point-and-talk-recorder.js"
    data = script.read_bytes()
    m = re.search(rb'RECORDER_VERSION = "([^"]+)"', data)
    info = {"path": str(script), "example": str(folder / "example"), "recorder_version": m.group(1).decode() if m else None,
            "sha256": hashlib.sha256(data).hexdigest(),
            "integrity": "sha384-" + base64.b64encode(hashlib.sha384(data).digest()).decode()}
    if a.copy_to:
        dest = Path(a.copy_to)
        dest.mkdir(parents=True, exist_ok=True)
        shutil.copy2(script, dest / script.name)
        info["copied_to"] = str(dest / script.name)
    _print(info)


def cmd_deck_recorder(cfg, a):
    from . import deck
    script = deck.deck_dir() / "point_and_talk.gd"
    if not a.copy_to:
        print(script)
        return
    dest = Path(a.copy_to)
    dest.mkdir(parents=True, exist_ok=True)
    shutil.copy2(script, dest / script.name)
    print(f"Copied to {dest / script.name}")


def cmd_deck_send(cfg, a):
    from . import deck
    deck.send(deck.Deck(a.host), Path(a.folder), a.id, a.exe, build=a.build, game_args=a.game_args)


def cmd_deck_fetch(cfg, a):
    from . import deck
    there = deck.Deck(a.host)
    if a.steam:
        a.video, a.move, a.track, a.no_process = str(deck.fetch_steam_video(there, a.id, cfg)), True, 0, False
        return cmd_import(cfg, a)
    made = deck.fetch(there, a.id, cfg, a.project, note=a.note, latest=a.latest)
    if made:
        print(f"{len(made)} new session(s). Ask your agent to review the latest Point and Talk session.")
    else:
        print("No new recording on the Deck. Hold both sticks in for 3 seconds in the game to start one, "
              "and again to stop it.")


def cmd_deck_shell(cfg, a):
    from . import deck
    print(deck.Deck(a.host).run(sys.stdin.read()))


# --- parser -----------------------------------------------------------------------------------------------

def add_commands(sub) -> None:
    """Add every talk command to a subparsers object (used by both entry points)."""
    def rec_opts(sp):
        sp.add_argument("--project", help="project name from the afkmode registry, a checkout path, or General "
                                          "(default: talk.default_project)")
        sp.add_argument("--build", help="build identifier, when the project has no version to read")
        sp.add_argument("--note", help="free text stored with the session")

    for name, fn, hlp in (("toggle", cmd_toggle, "start recording, or stop the running one (the hotkey runs this)"),
                          ("start", cmd_start, "start recording"), ("stop", cmd_stop, "stop the running recording")):
        sp = sub.add_parser(name, help=hlp)
        if name != "stop":
            rec_opts(sp)
        sp.set_defaults(fn=fn)
    sub.add_parser("pause", help="pause the running recording, or resume it (the pause hotkey runs this)"
                   ).set_defaults(fn=cmd_pause)

    sp = sub.add_parser("status", help="running recording and latest session state")
    sp.add_argument("session", nargs="?", default="latest")
    sp.set_defaults(fn=cmd_status)

    sp = sub.add_parser("process", help="transcribe a session (again)")
    sp.add_argument("session", nargs="?", default="latest")
    sp.add_argument("--project")
    sp.add_argument("--force", action="store_true", help="redo a finished transcript")
    sp.add_argument("--pending", action="store_true", help="every recorded, imported, interrupted or failed session")
    sp.add_argument("--model")
    sp.add_argument("--language", help="auto, or a language code such as en or fr")
    sp.add_argument("--device", help="auto, cuda or cpu")
    sp.add_argument("--track", type=int, help="audio track index holding the microphone (default from session)")
    sp.set_defaults(fn=cmd_process)

    sp = sub.add_parser("import", help="make a session from an existing video (screen recorder, phone...)")
    sp.add_argument("video")
    sp.add_argument("--project")
    sp.add_argument("--note")
    sp.add_argument("--move", action="store_true", help="move instead of copy (the default never touches the original)")
    sp.add_argument("--track", type=int, default=0, help="audio track index holding the microphone")
    sp.add_argument("--no-process", action="store_true")
    sp.set_defaults(fn=cmd_import)

    sp = sub.add_parser("import-bundle", help="make a session from a web recorder bundle (zip or folder) and "
                                              "transcribe it locally")
    sp.add_argument("bundle", help="the bundle zip a tester exported, or the folder of parts your storage received")
    sp.add_argument("--project", help="project the recording belongs to (default: talk.default_project)")
    sp.add_argument("--commit", help="commit the tested build was made from (default: the bundle's build metadata)")
    sp.add_argument("--branch", help="branch of that commit (default: the bundle's build metadata)")
    sp.add_argument("--build", help="build version (default: the bundle's build metadata)")
    sp.add_argument("--tester", help="who submitted it, stored as source.submitted_by (a label, not an address)")
    sp.add_argument("--note")
    sp.add_argument("--max-gb", type=float, default=8.0, help="refuse bundles larger than this (default 8)")
    sp.add_argument("--no-process", action="store_true", help="import only; transcribe later with `process`")
    sp.set_defaults(fn=cmd_import_bundle)

    sp = sub.add_parser("attach", help="take in a companion application's record after the session ended "
                                       "(docs/companion-protocol.md)")
    sp.add_argument("session", help="session id, folder, or latest")
    sp.add_argument("manifest", help="the participant's manifest.json")
    sp.add_argument("--intake", choices=["move", "copy", "reference"],
                    help="what to do with the listed files (default: talk.companions.intake)")
    sp.set_defaults(fn=cmd_attach)

    sp = sub.add_parser("context", help="what the application reported about a moment: the states in force, "
                                        "events and notable moments around it, marks, and the attachments covering "
                                        "it (README, Context lines)")
    sp.add_argument("session", nargs="?", default="latest", help="session id, folder, or latest")
    sp.add_argument("--project", help="with latest: the newest session of this project")
    sp.add_argument("-t", help="the moment, on the video's timeline: seconds or mm:ss.s, exactly as transcript.md "
                               "[mm:ss.s] and `frames -t` give it (not wall-clock time, not time since the start "
                               "when the recording was paused)")
    sp.add_argument("--before", type=float, default=10.0, help="list events this many seconds before -t (default 10)")
    sp.add_argument("--after", type=float, default=3.0, help="and this many after (default 3)")
    sp.add_argument("--window", type=float, help="set --before and --after to the same number of seconds")
    sp.add_argument("--timeline", action="store_true", help="every state change, notable moment and mark of the "
                                                           "session instead of one moment (as context.md)")
    sp.add_argument("--json", action="store_true", help="print JSON instead of text")
    sp.set_defaults(fn=cmd_context)

    sp = sub.add_parser("list", help="list sessions, newest first")
    sp.add_argument("--project")
    sp.add_argument("--limit", type=int, default=20)
    sp.set_defaults(fn=cmd_list)

    sp = sub.add_parser("latest", help="the newest session")
    sp.add_argument("--project")
    sp.add_argument("--path-only", action="store_true")
    sp.set_defaults(fn=cmd_latest)

    sp = sub.add_parser("show", help="a session's metadata and status")
    sp.add_argument("session", nargs="?", default="latest")
    sp.add_argument("--project")
    sp.set_defaults(fn=cmd_show)

    sp = sub.add_parser("frames", help="exact frames at one or more times")
    sp.add_argument("session")
    sp.add_argument("-t", action="append", required=True, help="time in seconds or mm:ss.s; repeatable")
    sp.add_argument("--width", type=int, help="scale down to this width (default: native resolution)")
    sp.add_argument("--format", default="png", choices=["png", "jpg"])
    sp.add_argument("--crop", help="ffmpeg W:H:X:Y region, to leave unrelated desktop content out")
    sp.add_argument("--mark-cursor", action="store_true", help="ring the logged cursor position (needs mouse.csv)")
    sp.set_defaults(fn=cmd_frames)
    sp.add_argument("--mark-input", action="store_true", help="caption held controls (needs input.csv)")

    sp = sub.add_parser("range", help="frames sampled across a time range")
    sp.add_argument("session")
    sp.add_argument("--from", dest="start", required=True)
    sp.add_argument("--to", dest="end", required=True)
    sp.add_argument("--fps", type=float, default=2.0)
    sp.add_argument("--width", type=int)
    sp.add_argument("--crop", help="ffmpeg W:H:X:Y region")
    sp.add_argument("--mark-cursor", action="store_true", help="ring the logged cursor position (needs mouse.csv)")
    sp.set_defaults(fn=cmd_range)

    sp = sub.add_parser("sheet", help="labelled contact sheet of evenly spaced frames")
    sp.add_argument("session")
    sp.add_argument("--around", help="centre time; with --before/--after")
    sp.add_argument("--before", type=float, default=4.0)
    sp.add_argument("--after", type=float, default=2.0)
    sp.add_argument("--from", dest="start")
    sp.add_argument("--to", dest="end")
    sp.add_argument("--count", type=int, default=9)
    sp.add_argument("--cols", type=int)
    sp.add_argument("--thumb-width", type=int, default=640)
    sp.add_argument("--title")
    sp.add_argument("--crop", help="ffmpeg W:H:X:Y region")
    sp.add_argument("--mark-cursor", action="store_true", help="ring the logged cursor position (needs mouse.csv)")
    sp.set_defaults(fn=cmd_sheet)
    sp.add_argument("--mark-input", action="store_true", help="caption held controls (needs input.csv)")

    sp = sub.add_parser("mouse", help="cursor position, buttons and clicks at given times or across a range")
    sp.add_argument("session")
    sp.add_argument("-t", action="append", help="time in seconds or mm:ss.s; repeatable")
    sp.add_argument("--window", type=float, default=3.0, help="list clicks this many seconds either side of -t")
    sp.add_argument("--from", dest="start")
    sp.add_argument("--to", dest="end")
    sp.add_argument("--every", type=float, default=0.25, help="thin range samples to one per N seconds (0 = all)")
    sp.add_argument("--crop", help="W:H:X:Y: give positions in this crop's pixels, as frames/sheet --crop")
    sp.set_defaults(fn=cmd_mouse)

    sp = sub.add_parser("input", help="keyboard and gamepad presses, releases and holds on the recording timeline")
    sp.add_argument("session")
    sp.add_argument("-t", action="append", help="time on the file timeline (repeatable)")
    sp.add_argument("--window", type=float, default=3.0, help="seconds on each side of -t (default 3)")
    sp.add_argument("--from", dest="start", help="range start on the file timeline")
    sp.add_argument("--to", dest="end", help="range end on the file timeline")
    sp.add_argument("--device", choices=("keyboard", "gamepad"), help="filter the controls by device type")
    sp.set_defaults(fn=cmd_input)

    sp = sub.add_parser("glitches", help="find one-frame flicker or popping in a range; saves before/glitch/after strips")
    sp.add_argument("session")
    sp.add_argument("--from", dest="start", required=True)
    sp.add_argument("--to", dest="end", required=True)
    sp.add_argument("--crop", help="ffmpeg W:H:X:Y region to scan (recommended: just the game area)")
    sp.add_argument("--top", type=int, default=6)
    sp.add_argument("--threshold", type=int, default=40, help="grey-level jump that counts as a change")
    sp.set_defaults(fn=cmd_glitches)

    sp = sub.add_parser("clip", help="short re-encoded clip (max 2 min)")
    sp.add_argument("session")
    sp.add_argument("--from", dest="start", required=True)
    sp.add_argument("--to", dest="end", required=True)
    sp.add_argument("--no-audio", action="store_true")
    sp.add_argument("--width", type=int)
    sp.set_defaults(fn=cmd_clip)

    sp = sub.add_parser("review", help="start an interactive agent review of a session in this console")
    sp.add_argument("session", nargs="?", default="latest")
    sp.add_argument("--project")
    sp.add_argument("--pause", action="store_true", help="wait for Enter before closing when the review fails")
    sp.set_defaults(fn=cmd_review)

    sp = sub.add_parser("thumb", help="zoomed issue thumbnail and full frame for a finding on the Triage Board")
    sp.add_argument("session")
    sp.add_argument("--id", required=True, help="finding id; files are triage/<id>_issue.jpg and triage/<id>_full.jpg")
    sp.add_argument("-t", help="time in seconds or mm:ss.s (frames the narrator's red-marker drawing at or just "
                                "before it, else centres on the logged cursor)")
    sp.add_argument("--image", help="zoom an existing image instead (path relative to the session, or absolute)")
    sp.add_argument("--center", help="X:Y to centre on, in frame (or --crop, or --image) pixels; overrides both")
    sp.add_argument("--crop", help="ffmpeg W:H:X:Y region of the frame to use, as frames --crop")
    sp.add_argument("--zoom", type=float, default=3.0, help="the thumbnail shows 1/ZOOM of the width (default 3)")
    sp.add_argument("--width", type=int, default=480, help="maximum thumbnail width in pixels (default 480)")
    sp.set_defaults(fn=cmd_thumb)

    sp = sub.add_parser("mockup", help="photograph an HTML mockup of a proposed fix for the Triage Board, as a picture "
                                       "or a looping GIF")
    sp.add_argument("session")
    sp.add_argument("html", type=Path, help="the page to photograph; its links are relative to its own folder")
    sp.add_argument("--id", required=True, help="finding id")
    sp.add_argument("--option", help="option id; the file is triage/<id>_<option>, or triage/<id>_fix without one")
    sp.add_argument("--width", type=int, default=800)
    sp.add_argument("--height", type=int, default=500)
    sp.add_argument("--seconds", type=float, default=0, help="make a looping GIF this long of the page's CSS or SVG "
                                                             "animations (default: a still picture)")
    sp.add_argument("--fps", type=int, default=10)
    sp.set_defaults(fn=cmd_mockup)

    sp = sub.add_parser("triage-page", help="build the Triage Board (triage.html) from a session's findings.json "
                                            "and open it in the browser")
    sp.add_argument("session", nargs="?", default="latest")
    sp.add_argument("--project")
    sp.add_argument("--no-open", action="store_true", help="write the page without opening a browser")
    sp.add_argument("--page", "--phone", nargs="?", const=True, metavar="FOLDER",
                    help="write the board as one index.html for an agent to publish as a private page, for an owner in "
                         "the Claude desktop app or on another device (default folder: triage-page/ in the session)")
    sp.set_defaults(fn=cmd_triage_page)

    sp = sub.add_parser("file-issue", help="file an approved private GitHub issue with verified native attachments")
    sp.add_argument("--repo", required=True, help="owner/name of the private GitHub repository")
    sp.add_argument("--title", required=True)
    sp.add_argument("--body-file", type=Path, required=True, help="draft with local links under ## Reference images")
    sp.add_argument("--attach", type=Path, action="append", required=True, help="selected file, relative to the draft or absolute")
    sp.add_argument("--label", action="append", default=[], help="optional label; apply agent:ready separately")
    sp.add_argument("--state", type=Path, required=True, help="durable per-issue JSON path in an existing local directory")
    sp.add_argument("--retry-missing", action="store_true", help="retry missing files after reconciling the remote issue")
    sp.set_defaults(fn=cmd_file_issue)

    sp = sub.add_parser("migrate-evidence", help="inventory or resume migration of legacy qa-evidence links")
    sp.add_argument("--repo", required=True)
    sp.add_argument("--checkout", type=Path, default=Path.cwd(), help="project checkout for the tracked reference inventory")
    sp.add_argument("--state", required=True, type=Path, help="durable local inventory and mapping JSON path")
    sp.add_argument("--apply", type=int, metavar="STAGING_ISSUE", help="apply a reviewed dry run using a dedicated issue")
    sp.add_argument("--retry-missing", action="store_true", help="retry missing files after reconciling the staging issue")
    sp.set_defaults(fn=cmd_migrate_evidence)

    sub.add_parser("devices", help="audio and video capture devices").set_defaults(fn=cmd_devices)
    sub.add_parser("doctor", help="check dependencies and configuration").set_defaults(fn=cmd_doctor)
    sp = sub.add_parser("fetch-model", help="download the transcription model for offline use")
    sp.add_argument("--model")
    sp.set_defaults(fn=cmd_fetch_model)

    sp = sub.add_parser("hotkeys", help="run the hotkey listener (`setup` starts it at sign-in)")
    sp.add_argument("--hotkey", help="main hotkey (default: talk.hotkey)")
    sp.add_argument("--stop", action="store_true", help="stop the running listener")
    sp.add_argument("--status", action="store_true", help="report whether the listener is running")
    sp.add_argument("--list", action="store_true", help="print the configured hotkeys and exit")
    sp.set_defaults(fn=cmd_hotkeys)

    sp = sub.add_parser("setup", help="create Start-menu toggles and start the hotkey listener at sign-in")
    sp.add_argument("--remove", action="store_true", help="delete the shortcuts this tool created (names starting "
                                                          "with 'Point and Talk') and stop the listener")
    sp.add_argument("--dry-run", action="store_true", help="list what would be created or removed")
    sp.add_argument("--no-start", action="store_true", help="do not (re)start the listener now")
    sp.set_defaults(fn=cmd_setup)

    sp = sub.add_parser("web-recorder", help="where the browser recorder for web playtests is, its version and hashes")
    sp.add_argument("--copy-to", help="copy point-and-talk-recorder.js into this folder (your game's web files)")
    sp.set_defaults(fn=cmd_web_recorder)

    deck = sub.add_parser("deck", help="Point and Talk in a Godot game on a Steam Deck: send the build, fetch recordings"
                          ).add_subparsers(dest="deck_cmd", required=True, metavar="COMMAND")
    sp = deck.add_parser("recorder", help="where the game's part of the recorder is (point_and_talk.gd)")
    sp.add_argument("--copy-to", help="copy it into this folder of your game")
    sp.set_defaults(fn=cmd_deck_recorder)
    to_deck = deck.add_parser("send", help="copy a Windows build to the paired Deck, ready to record")
    to_deck.add_argument("folder", help="folder holding the exported build; the Deck's copy is made identical to it")
    to_deck.add_argument("--exe", required=True, help="the program in that folder, such as my-game.exe")
    to_deck.add_argument("--build", default="", help="commit the build was made from, kept with its recordings "
                                                     "(add +changes when the tree had uncommitted changes)")
    to_deck.add_argument("--game-args", default="", help="more arguments for the game, after its `--`, as one string")
    to_deck.set_defaults(fn=cmd_deck_send)
    back = deck.add_parser("fetch", help="import and transcribe the recordings that are not sessions yet")
    back.add_argument("--project", help="project the recordings belong to (default: talk.default_project)")
    back.add_argument("--note", default="Steam Deck")
    back.add_argument("--latest", action="store_true", help="only the newest recording, not the older ones")
    back.add_argument("--steam", action="store_true", help="take the newest recording made by Steam itself instead "
                                                           "(no presses, pointer or game events)")
    back.set_defaults(fn=cmd_deck_fetch)
    shell = deck.add_parser("shell", help="run the bash script given on standard input on the Deck")
    shell.set_defaults(fn=cmd_deck_shell)
    for sp in (to_deck, back):
        sp.add_argument("--id", required=True, help="the game's name on the Deck: Library > Non-Steam > Devkit Game: ID")
    for sp in (to_deck, back, shell):
        sp.add_argument("--host", default="steamdeck.local", help="name or IP address of the Deck")

    sub.add_parser("skill-path", help="print the folder of the review skill, to link into an agent's skills folder"
                   ).set_defaults(fn=cmd_skill_path)

    for hidden in ("_host", "_overlay"):
        sp = sub.add_parser(hidden, help=argparse.SUPPRESS)
        sp.add_argument("session")
        sp.set_defaults(fn=None)


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="afkmode-talk", description="Point and Talk: record, transcribe, extract evidence.")
    add_commands(p.add_subparsers(dest="cmd", required=True, metavar="COMMAND"))
    return p


def register(sub) -> None:
    """Entry point for the ``afkmode.commands`` group: adds ``afkmode talk``."""
    p = sub.add_parser("talk", help="Point and Talk: record the screen while you talk, then review it")
    p.set_defaults(func=_run_namespace)
    add_commands(p.add_subparsers(dest="cmd", required=True, metavar="COMMAND"))


def _run_namespace(args) -> int:
    return run(args)


def run(args) -> int:
    if args.cmd == "_host":
        return recorder.host(Path(args.session))
    if args.cmd == "_overlay":
        cfg = cfgmod.load()
        return plat.get_backend().overlay.run(Path(args.session), cfg.get("overlay_position", "top-right"))
    background = _background()
    cfg = cfgmod.load(getattr(args, "project", None))
    if background:
        root = _root(cfg)
        root.mkdir(parents=True, exist_ok=True)
        log = open(root / "point-and-talk.log", "a", encoding="utf-8", buffering=1)  # line-buffered: visible at once
        sys.stdout = sys.stderr = log
        print(f"--- {datetime.now().isoformat(timespec='seconds')} {' '.join(sys.argv[1:])}")
    try:
        return args.fn(cfg, args) or 0
    except (ConfigError, plat.NotSupported) as exc:
        if background:
            traceback.print_exc()
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except Exception as exc:
        if background:
            traceback.print_exc()
            notify.sound("error", cfg.get("sounds", True))
            notify.message("Point and Talk", str(exc), error=True, wait=True)
        else:
            print(f"error: {exc}", file=sys.stderr)
            if os.environ.get("AFKMODE_TALK_DEBUG"):
                traceback.print_exc()
        return 1


def main(argv=None) -> int:
    args = build_parser().parse_args(argv)
    return run(args)


def gui_main() -> int:
    """``afkmode-talk-hotkeys``: no console window. Without arguments it runs the hotkey listener; with arguments
    (the Start-menu toggles pass ``toggle --project NAME``) it behaves like ``afkmode-talk``."""
    argv = sys.argv[1:] or ["hotkeys"]
    return main(argv)
