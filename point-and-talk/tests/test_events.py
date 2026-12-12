"""Game events aligned with the recording, and the plugin hooks around a session."""

from __future__ import annotations

import json
import time
from pathlib import Path

import pytest

from afkmode_talk import config as cfgmod
from afkmode_talk import extensions, recorder, sessions

from conftest import write_project_config

PLUGIN = '''
import json
from pathlib import Path

LOG = Path(__file__).with_name("calls.log")


def _note(name, context):
    with open(LOG, "a", encoding="utf-8") as fh:
        fh.write(json.dumps({"hook": name, "session_id": context["session_id"], "project": context["project"],
                             "has_end": "ended_at_unix" in context}) + "\\n")


def make(config):
    class Plugin:
        def session_start(self, context):
            _note("session_start", context)
            return {"build": "1.4.2", "scene": "level_3", "seed": 1234}

        def collect_events(self, context):
            _note("collect_events", context)
            t = context["started_at_unix"]
            return [{"t": t + 2.0, "event": "from_plugin"}]

        def session_end(self, context):
            _note("session_end", context)
            return [context["project_root"] / "game.log", context["project_root"] / "missing.log"]
    return Plugin()


def broken(config):
    class Plugin:
        def session_start(self, context):
            raise RuntimeError("boom")
    return Plugin()
'''


# --- alignment --------------------------------------------------------------------------------------------

def test_window_filter_and_offsets():
    events = [{"t": 99.0, "event": "before"}, {"t": 101.5, "event": "in"}, {"t": 105.0, "event": "in2"},
              {"t": 110.0, "event": "edge"}, {"t": 110.5, "event": "after"}, {"event": "no time"}]
    aligned, untimed = extensions.align_events(events, 100.0, 110.0, file_start=0.4)
    assert [e["event"] for e in aligned] == ["in", "in2", "edge"]
    assert untimed == 1
    assert [e["offset_s"] for e in aligned] == [1.5, 5.0, 10.0]
    assert [e["video_s"] for e in aligned] == [1.1, 4.6, 9.6]
    assert aligned[0]["t"] == 101.5                      # the original fields are kept


def test_no_video_offset_without_a_known_file_start():
    aligned, _ = extensions.align_events([{"t": 5.0}], 0.0, 10.0, file_start=None)
    assert aligned == [{"t": 5.0, "offset_s": 5.0}]


def test_events_are_sorted_and_accept_other_time_formats():
    events = [{"timestamp": "2026-01-01T00:00:03+00:00"}, {"ts": "2026-01-01T00:00:01Z"}, {"time": "2026-01-01T00:00:02+00:00"}]
    start = extensions.parse_time("2026-01-01T00:00:00+00:00")
    aligned, _ = extensions.align_events(events, start, start + 10)
    assert [e["offset_s"] for e in aligned] == [1.0, 2.0, 3.0]
    assert extensions.parse_time("12.5") == 12.5
    assert extensions.parse_time(True) is None and extensions.parse_time("later") is None


def test_read_event_lines_skips_garbage(tmp_path):
    f = tmp_path / "events.jsonl"
    f.write_text('{"t": 1}\n\nnot json\n[1, 2]\n{"t": 2}\n', encoding="utf-8")
    events, skipped = extensions.read_event_lines(f)
    assert [e["t"] for e in events] == [1, 2]
    assert skipped == 2


def test_events_file_path_uses_the_project_root(tmp_path):
    cfg = {"events": {"file": "{project_root}/logs/events.jsonl"}}
    assert extensions.events_file_path(cfg, tmp_path) == tmp_path / "logs" / "events.jsonl"
    assert extensions.events_file_path(cfg, None) is None
    assert extensions.events_file_path({"events": {"file": None}}, tmp_path) is None
    assert extensions.events_file_path({"events": {"file": "rel/e.jsonl"}}, tmp_path) == tmp_path / "rel" / "e.jsonl"


# --- the end-of-recording hooks ------------------------------------------------------------------------------

@pytest.fixture
def configured(profile, project, tmp_path):
    (project / ".afkmode" / "talk_plugin.py").write_text(PLUGIN, encoding="utf-8")
    (project / "game.log").write_text("log line\n", encoding="utf-8")
    profile({"projects": {"my-game": str(project)}})
    write_project_config(project, {
        "plugins": [{"entry": ".afkmode/talk_plugin.py:make", "group": "talk"}],
        "talk": {"events": {"file": "{project_root}/events.jsonl"}}})
    return project


def _session(tmp_path, project):
    session = tmp_path / "sessions" / "2026-01-01_000000_my-game"
    session.mkdir(parents=True)
    sessions.write_json(session / "session.json", {
        "project": {"name": "my-game", "path": str(project)},
        "recording": {"timeline": {"file_start": 0.4}}})
    return session


def test_end_hooks_filter_events_copy_artifacts_and_record_errors(configured, tmp_path):
    start = 1_000_000.0
    lines = [{"t": start - 5, "event": "before"}, {"t": start + 1.5, "event": "level_start"},
             {"t": start + 8, "event": "level_end"}, {"t": start + 99, "event": "after"}]
    (configured / "events.jsonl").write_text("\n".join(json.dumps(x) for x in lines) + "\n", encoding="utf-8")
    session = _session(tmp_path, configured)
    cfg = cfgmod.load("my-game")
    meta = sessions.read_json(session / "session.json")

    recorder._run_end_hooks(session, cfg, meta, start, start + 10)

    out = [json.loads(line) for line in (session / "events.jsonl").read_text(encoding="utf-8").splitlines()]
    assert [e["event"] for e in out] == ["level_start", "from_plugin", "level_end"]
    assert [e["offset_s"] for e in out] == [1.5, 2.0, 8.0]
    assert [e["video_s"] for e in out] == [1.1, 1.6, 7.6]
    assert (session / "artifacts" / "game.log").read_text(encoding="utf-8") == "log line\n"
    meta = sessions.read_json(session / "session.json")
    assert meta["events"]["count"] == 3 and meta["events"]["sources"] == ["file", "plugin"]
    assert meta["artifacts"] == ["artifacts/game.log"]
    calls = [json.loads(x) for x in (configured / ".afkmode" / "calls.log").read_text(encoding="utf-8").splitlines()]
    assert [c["hook"] for c in calls] == ["collect_events", "session_end"]
    assert all(c["project"] == "my-game" and c["has_end"] for c in calls)


def test_no_event_source_means_no_events_file(profile, project, tmp_path):
    profile({"projects": {"my-game": str(project)}})
    session = _session(tmp_path, project)
    recorder._run_end_hooks(session, cfgmod.load("my-game"), sessions.read_json(session / "session.json"), 1.0, 2.0)
    assert not (session / "events.jsonl").exists()
    assert "events" not in sessions.read_json(session / "session.json")


def test_a_missing_events_file_is_reported_not_fatal(profile, project, tmp_path):
    profile({"projects": {"my-game": str(project)}})
    write_project_config(project, {"talk": {"events": {"file": "{project_root}/nope.jsonl"}}})
    session = _session(tmp_path, project)
    recorder._run_end_hooks(session, cfgmod.load("my-game"), sessions.read_json(session / "session.json"), 1.0, 2.0)
    assert "events.file not found" in sessions.read_json(session / "session.json")["plugin_errors"][0]


def test_session_start_hook_adds_metadata_and_a_failing_plugin_is_contained(configured, tmp_path, monkeypatch, fake_backend):
    write_project_config(configured, {"plugins": [
        {"entry": ".afkmode/talk_plugin.py:make", "group": "talk"},
        {"entry": ".afkmode/talk_plugin.py:broken", "group": "talk"}]})
    from afkmode_talk import media

    class Proc:
        pid = 1

    spawned = []
    monkeypatch.setattr(media, "tool", lambda name: name)
    monkeypatch.setattr(recorder, "_spawn", lambda cmd, session: spawned.append(cmd) or Proc())
    cfg = cfgmod.load("my-game")
    cfg["overlay"] = False

    session = recorder.start(cfg, project="my-game", wait=0.1)

    meta = sessions.read_json(session / "session.json")
    assert meta["extra"] == {"build": "1.4.2", "scene": "level_3", "seed": 1234}
    assert meta["project"]["build"] == {"version": "1.4.2", "source": "reported by a project plugin"}
    assert any("boom" in e for e in meta["plugin_errors"])
    assert spawned == ["_host"]
    assert sessions.status(session)["state"] == "starting"


def test_the_default_project_gets_its_own_plugins_at_start(configured, profile, tmp_path, monkeypatch, fake_backend):
    # The main hotkey loads the settings with no project, then records talk.default_project.
    profile({"projects": {"my-game": str(configured)}, "talk": {"default_project": "my-game", "overlay": False}})
    from afkmode_talk import media

    class Proc:
        pid = 1

    monkeypatch.setattr(media, "tool", lambda name: name)
    monkeypatch.setattr(recorder, "_spawn", lambda cmd, session: Proc())
    cfg = cfgmod.load(None)
    assert cfg["_resolved"].project_root is None

    session = recorder.start(cfg, wait=0.1)

    meta = sessions.read_json(session / "session.json")
    assert meta["project"]["name"] == "my-game"
    assert meta["extra"] == {"build": "1.4.2", "scene": "level_3", "seed": 1234}


def test_plugin_entries_may_return_plain_dicts_of_hooks():
    ext = extensions.Extensions({}, plugins=[{"session_start": lambda ctx: {"a": ctx["session_id"]}}, object()])
    assert ext.session_start({"session_id": "s1"}) == {"a": "s1"}
    assert ext.collect_events({}) == [] and ext.session_end({}) == []


def test_extensions_without_a_plugin_group_entry_ignore_other_groups(profile, project):
    (project / ".afkmode" / "talk_plugin.py").write_text(PLUGIN, encoding="utf-8")
    profile({"projects": {"my-game": str(project)}})
    write_project_config(project, {"plugins": [{"entry": ".afkmode/talk_plugin.py:make", "group": "check"}]})
    ext = extensions.Extensions(cfgmod.load("my-game"))
    assert ext.plugins == [] and ext.errors == []
