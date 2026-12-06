"""Ported from the original permission-recovery script test."""
import concurrent.futures
import json
import uuid

import pytest

from afkmode_hooks import handlers, permission

SETTINGS = {"enabled": True, "declines": 2, "tools": ["Bash", "PowerShell"]}


@pytest.fixture
def run(project, configure):
    configure({"permission_recovery": SETTINGS})

    def call(event, session, command="", reason="", root=None, tool="PowerShell"):
        data = {"session_id": session, "hook_event_name": event, "tool_name": tool,
                "tool_input": {"command": command}, "reason": reason, "cwd": str(root or project)}
        return handlers.dispatch(event, "claude", json.dumps(data))

    return call


def denied(result):
    return result.get("hookSpecificOutput", {}).get("decision", {})


def test_scenario(run):
    session = str(uuid.uuid4())
    request = lambda command: run("PermissionRequest", session, command)
    assert denied(request("Get-Content file.txt"))  # any command is redirected, not only complicated reads
    decision = denied(request("Get-Content file.txt -Raw"))
    assert decision["behavior"] == "deny" and decision["interrupt"] is False and "simpler" in decision["message"]
    assert not request("Get-Content file.txt -Raw")  # identical request escalates
    assert not run("PostToolUse", session, "Get-Content file.txt")
    assert denied(request("Get-Content file.txt -Raw"))  # progress resets the episode
    assert denied(request("Get-ChildItem folder -Recurse"))
    assert not request("Get-Content other.txt -Raw")  # two alternatives are enough
    assert not request("Remove-Item -Recurse folder")  # over the consecutive cap, so it prompts
    assert denied(run("PermissionRequest", str(uuid.uuid4()), "python -I patch.py && npx tsc --noEmit | grep x"))


def test_permission_denied_retry(run):
    session = str(uuid.uuid4())
    assert not run("PermissionDenied", session, "x", reason="[Data Exfiltration]")
    assert not run("PermissionDenied", session, "x", reason="Auto mode could not evaluate this action and is blocking it for safety")
    retry = run("PermissionDenied", session, "x", reason="Classifier unavailable")
    assert retry["hookSpecificOutput"] == {"hookEventName": "PermissionDenied", "retry": True}
    assert not run("PermissionDenied", session, "x", reason="Classifier unavailable")


def test_session_cap_and_window(project, tmp_path):
    root = str(project)
    payload = lambda cmd, s: {"session_id": s, "hook_event_name": "PermissionRequest", "tool_input": {"command": cmd}}
    s = "cap"
    outs = []
    for i in range(10):
        outs.append(bool(permission.handle(payload(f"cmd {i}", s), root, SETTINGS, now=1000)))
        permission.handle({"session_id": s, "hook_event_name": "PostToolUse"}, root, SETTINGS, now=1000)
    assert sum(outs) == 6  # total cap is three times declines
    # a new window starts after ten minutes
    assert permission.handle(payload("cmd 0", s), root, SETTINGS, now=1000 + 601)


def test_ignored_tools_and_disabled(project, configure, run):
    assert not run("PermissionRequest", "t", "ls", tool="Read")
    configure({"permission_recovery": {"enabled": False}})
    assert not run("PermissionRequest", "t2", "ls")
    configure({"permission_recovery": SETTINGS})
    assert not run("PermissionRequest", "t3", "   ")  # blank commands are not redirected


def test_concurrency_and_projects_with_spaces(project, configure, tmp_path):
    import subprocess

    spaced = tmp_path / "a project path with spaces"
    (spaced / ".afkmode").mkdir(parents=True)
    subprocess.run(["git", "init", "-q"], cwd=spaced, check=True)
    (spaced / ".afkmode" / "config.yml").write_text("hooks:\n  permission_recovery:\n    enabled: true\n", encoding="utf-8")

    def call(session, command):
        data = {"session_id": session, "hook_event_name": "PermissionRequest", "tool_name": "Bash",
                "tool_input": {"command": command}, "cwd": str(spaced)}
        return handlers.dispatch("PermissionRequest", "claude", json.dumps(data))

    sessions = [str(uuid.uuid4()) for _ in range(4)]
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        assert all(denied(r) for r in pool.map(lambda s: call(s, "Get-Content x -Raw"), sessions))
    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(lambda n: call(sessions[0], f"Get-Content y{n} -Raw"), range(4)))
    assert sum(bool(denied(r)) for r in results) == 1  # the session already used one decline


def test_opt_out_applies_to_permission_recovery(project, configure):
    configure({"opt_out_env": ["AFKMODE_TEST_OPT_OUT"], "permission_recovery": SETTINGS})
    data = {"session_id": "z", "hook_event_name": "PermissionRequest", "tool_input": {"command": "ls"}, "cwd": str(project)}
    assert handlers.dispatch("PermissionRequest", "claude", json.dumps(data), env={"AFKMODE_TEST_OPT_OUT": "yes"}) == {}
    assert denied(handlers.dispatch("PermissionRequest", "claude", json.dumps(data), env={}))
