import json
import subprocess
import sys

import pytest

from afkmode_hooks import handlers

FINDING = {"path": "src/a.py", "line": 12, "rule": "bad-thing", "severity": "error",
           "subject": "x", "message": "Something is wrong.", "fix": "Do the right thing."}
WARNING = {"path": "src/b.py", "line": 3, "rule": "meh", "severity": "warning", "message": "Minor."}


def payload(client, event, project, session="s1", **extra):
    base = {"session_id": session, "cwd": str(project), "hook_event_name": event,
            "transcript_path": "transcript.jsonl"}
    if client == "codex":
        base.update({"turn_id": "t1", "model": "m"})
    else:
        base["permission_mode"] = "default"
    base.update(extra)
    return json.dumps(base)


def run(event, client, project, **extra):
    return handlers.dispatch(event, client, payload(client, event, project, **extra))


@pytest.mark.parametrize("client", ["claude", "codex"])
def test_stop_blocks_once_then_reports(client, project, configure, checker):
    configure({"stop": {"commands": [checker("c", 1, [FINDING])], "timeout_seconds": 30}})
    first = run("Stop", client, project)
    assert first["decision"] == "block"
    assert "src/a.py:12" in first["reason"] and "bad-thing" in first["reason"]
    assert "Something is wrong." in first["reason"] and "Do the right thing." in first["reason"]
    second = run("Stop", client, project)
    assert "decision" not in second
    assert "still unresolved" in second["systemMessage"] and "src/a.py:12" in second["systemMessage"]
    # other sessions are tracked separately
    assert run("Stop", client, project, session="s2")["decision"] == "block"


def test_stop_hook_active_never_blocks(project, configure, checker):
    configure({"stop": {"commands": [checker("c", 1, [FINDING])]}})
    answer = run("Stop", "claude", project, stop_hook_active=True)
    assert "decision" not in answer and "src/a.py:12" in answer["systemMessage"]


def test_block_once_false_blocks_until_active(project, configure, checker):
    configure({"stop": {"commands": [checker("c", 1, [FINDING])], "block_once": False}})
    assert run("Stop", "claude", project)["decision"] == "block"
    assert run("Stop", "claude", project)["decision"] == "block"
    assert "decision" not in run("Stop", "claude", project, stop_hook_active=True)


@pytest.mark.parametrize("client", ["claude", "codex"])
def test_clean_pass_is_silent(client, project, configure, checker):
    configure({"stop": {"commands": [checker("c", 0)]}})
    assert run("Stop", client, project) == {}


def test_warnings_are_reported_not_blocking(project, configure, checker):
    configure({"stop": {"commands": [checker("c", 0, [WARNING])]}})
    answer = run("Stop", "claude", project)
    assert "decision" not in answer and "src/b.py:3" in answer["systemMessage"]


def test_debt_is_ignored(project, configure, checker):
    configure({"stop": {"commands": [checker("c", 1, [dict(FINDING, debt=True)])]}})
    assert run("Stop", "claude", project) == {}


def test_no_commands_is_silent(project, configure):
    configure({})
    assert run("Stop", "claude", project) == {}
    assert run("SessionStart", "codex", project) == {}


@pytest.mark.parametrize("client", ["claude", "codex"])
@pytest.mark.parametrize("code", [2, 5, 99])
def test_checker_failure_is_non_blocking(client, code, project, configure, checker):
    configure({"stop": {"commands": [checker("c", code)]}})
    answer = run("Stop", client, project)
    assert "decision" not in answer and "did not complete" in answer["systemMessage"]


def test_missing_executable_and_timeout_are_non_blocking(project, configure, tmp_path):
    configure({"stop": {"commands": [["definitely-not-a-command-xyz"]]}})
    assert "could not start" in run("Stop", "claude", project)["systemMessage"]
    slow = tmp_path / "slow.py"
    slow.write_text("import time\ntime.sleep(30)\n", encoding="utf-8")
    configure({"stop": {"commands": [[sys.executable, str(slow)]], "timeout_seconds": 1}})
    answer = run("Stop", "codex", project)
    assert "timed out" in answer["systemMessage"] and "decision" not in answer


def test_blocking_plus_failure_still_blocks_and_mentions_failure(project, configure, checker):
    configure({"stop": {"commands": [checker("a", 1, [FINDING]), checker("b", 2)]}})
    answer = run("Stop", "claude", project)
    assert answer["decision"] == "block" and "did not complete" in answer["reason"]


def test_placeholders_and_cwd(project, configure, checker):
    command = checker("c", 0, extra=("{session_id}", "{project_root}", "{client}", "{transcript_path}"))
    configure({"session_start": {"commands": [command]}})
    assert run("SessionStart", "codex", project, session="abc") == {}
    log = json.loads((project.parent / "c.json.log").read_text(encoding="utf-8").splitlines()[0])
    assert log["argv"] == ["abc", str(project), "codex", "transcript.jsonl"]
    assert log["client"] == "codex"
    import os
    assert os.path.samefile(log["cwd"], project)


def test_session_start_never_blocks(project, configure, checker):
    configure({"session_start": {"commands": [checker("c", 1, [FINDING])]}})
    answer = run("SessionStart", "claude", project)
    assert "decision" not in answer
    configure({"session_start": {"commands": [checker("c", 2)]}})
    assert "did not complete" in run("SessionStart", "claude", project)["systemMessage"]


def test_opt_out_env(project, configure, checker, monkeypatch):
    configure({"opt_out_env": ["AFKMODE_TEST_OPT_OUT"], "stop": {"commands": [checker("c", 1, [FINDING])]}})
    env = {"AFKMODE_TEST_OPT_OUT": "1"}
    assert handlers.dispatch("Stop", "claude", payload("claude", "Stop", project), env=env) == {}
    for value in ("", "0"):
        env = {"AFKMODE_TEST_OPT_OUT": value}
        assert handlers.dispatch("Stop", "claude", payload("claude", "Stop", project), env=env)["decision"] == "block"
        for f in (project.parent / "state" / "hooks" / "sessions").glob("*.json"):
            f.unlink()


def test_bad_payloads_do_not_crash(project, configure, checker):
    configure({"stop": {"commands": [checker("c", 1, [FINDING])]}})
    assert "not a JSON object" in handlers.dispatch("Stop", "claude", "{broken")["systemMessage"]
    assert handlers.dispatch("PermissionRequest", "claude", "{broken") == {}
    assert handlers.dispatch("Nonsense", "claude", "{}") == {}


def test_unexpected_error_is_reported(project, configure, checker, monkeypatch):
    configure({"stop": {"commands": [checker("c", 1, [FINDING])]}})
    monkeypatch.setattr(handlers, "handle_stop", lambda *a: 1 / 0)
    answer = handlers.dispatch("Stop", "claude", payload("claude", "Stop", project))
    assert "failed" in answer["systemMessage"] and "decision" not in answer


def test_unknown_project_is_silent(tmp_path):
    plain = tmp_path / "plain"
    plain.mkdir()
    assert handlers.dispatch("Stop", "claude", json.dumps({"session_id": "s", "cwd": str(plain)})) == {}


def test_project_from_claude_project_dir(project, configure, checker):
    configure({"stop": {"commands": [checker("c", 1, [FINDING])]}})
    env = {"CLAUDE_PROJECT_DIR": str(project)}
    answer = handlers.dispatch("Stop", None, json.dumps({"session_id": "s9"}), env=env)
    assert answer["decision"] == "block"


def test_detect_client():
    assert handlers.detect_client({"turn_id": "x"}, {}) == "codex"
    assert handlers.detect_client({}, {"CLAUDE_PROJECT_DIR": "x"}) == "claude"
    assert handlers.detect_client({}, {"CODEX_HOME": "x"}) == "codex"
    assert handlers.detect_client({}, {}) == "claude"


def test_standalone_script_and_afkmode_hook_command(project, configure, checker, tmp_path):
    configure({"stop": {"commands": [checker("c", 1, [FINDING])]}})
    data = payload("codex", "Stop", project)
    out = subprocess.run([sys.executable, "-m", "afkmode_hooks.cli", "Stop", "--client", "codex"], input=data,
                         capture_output=True, text=True, cwd=project)
    assert out.returncode == 0 and json.loads(out.stdout)["decision"] == "block"
    # bad usage is a non-blocking report, exit 0
    bad = subprocess.run([sys.executable, "-m", "afkmode_hooks.cli", "--client", "nope"], input="{}",
                         capture_output=True, text=True, cwd=project)
    assert bad.returncode == 0 and "systemMessage" in json.loads(bad.stdout)


def test_registered_under_afkmode_command(project, configure, checker, monkeypatch, capsys):
    import io

    from afkmode_core import cli
    configure({"stop": {"commands": [checker("c", 1, [FINDING])]}})
    monkeypatch.setattr(sys, "stdin", io.TextIOWrapper(io.BytesIO(payload("claude", "Stop", project).encode())))
    assert cli.main(["hook", "Stop", "--client", "claude"]) == 0
    assert json.loads(capsys.readouterr().out)["decision"] == "block"


OTHER = dict(FINDING, rule="other-thing", path="src/c.py")


def test_later_turn_with_changed_findings_blocks_again(project, configure, checker):
    configure({"stop": {"commands": [checker("c", 1, [FINDING])]}})
    assert run("Stop", "codex", project, turn_id="t1")["decision"] == "block"
    assert "decision" not in run("Stop", "codex", project, turn_id="t1")  # same turn: continuation
    configure({"stop": {"commands": [checker("d", 1, [OTHER])]}})
    assert run("Stop", "codex", project, turn_id="t2")["decision"] == "block"  # changed set, later turn


def test_identical_set_never_blocks_twice_in_a_row_but_clean_resets(project, configure, checker):
    configure({"stop": {"commands": [checker("c", 1, [FINDING])]}})
    assert run("Stop", "codex", project, turn_id="t1")["decision"] == "block"
    assert "decision" not in run("Stop", "codex", project, turn_id="t2")  # no turn change in the set
    configure({"stop": {"commands": [checker("ok", 0)]}})
    assert run("Stop", "codex", project, turn_id="t3") == {}
    configure({"stop": {"commands": [checker("c", 1, [FINDING])]}})
    assert run("Stop", "codex", project, turn_id="t4")["decision"] == "block"


def test_claude_continuation_uses_stop_hook_active_each_turn(project, configure, checker):
    configure({"stop": {"commands": [checker("c", 1, [FINDING])]}})
    assert run("Stop", "claude", project)["decision"] == "block"
    assert "decision" not in run("Stop", "claude", project, stop_hook_active=True)
    configure({"stop": {"commands": [checker("d", 1, [OTHER])]}})
    assert run("Stop", "claude", project)["decision"] == "block"  # next turn, new findings


def test_listing_caps(project, configure, checker):
    many = [dict(FINDING, path=f"f{i}.py") for i in range(12)]
    warns = [dict(WARNING, path=f"w{i}.py") for i in range(6)]
    configure({"stop": {"commands": [checker("c", 1, many + warns)]}})
    reason = run("Stop", "claude", project)["reason"]
    assert "f7.py" in reason and "f8.py" not in reason and "and 4 more" in reason
    assert "w3.py" in reason and "w4.py" not in reason


def test_session_start_accepts_any_output_on_success(project, configure, tmp_path):
    script = tmp_path / "snap.py"
    script.write_text('print(\'{"schema": "afkmode.snapshot/1", "id": "x"}\')\n', encoding="utf-8")
    configure({"session_start": {"commands": [[sys.executable, str(script)]]}})
    assert run("SessionStart", "claude", project) == {}
