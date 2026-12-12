import json
import sys

import pytest

from afkmode_check import cli, runner
from afkmode_check.model import CheckError


def findings(report):
    return [(f["path"], f["line"], f["rule"], f["subject"]) for f in report["findings"]]


def test_session_debt_ignores_line_shift_and_preserves_occurrence_count(project):
    project.configure([project.spec("tokens", "token")])
    project.write("old.txt", "keep\nBAD Legacy\n")
    project.snapshot()
    assert project.run(session="s1")["status"] == "skipped"
    # Insert an earlier occurrence: the old one shifts down and stays debt, the new one blocks.
    project.write("old.txt", "keep\nBAD Legacy\nBAD Legacy\nmore\n")
    report = project.run(session="s1")
    assert report["status"] == "blocked"
    assert [(f["subject"]) for f in report["findings"]] == ["Legacy"]
    assert len(report["debt"]) == 1
    project.write("old.txt", "BAD Legacy\nkeep\n")
    again = project.run(session="s1")
    assert again["status"] == "passed" and len(again["debt"]) == 1


def test_base_covers_committed_staged_unstaged_and_untracked_work(project):
    project.configure([project.spec("tokens", "token")])
    base = project.commit("configure")
    project.write("committed.txt", "BAD Committed\n")
    project.commit("add")
    project.write("staged.txt", "BAD Staged\n")
    project.git("add", "staged.txt")
    project.write("readme.txt", "hello\nBAD Unstaged\n")
    project.write("untracked.txt", "BAD Untracked\n")
    report = project.run(base=base)
    assert report["status"] == "blocked"
    assert sorted(f["subject"] for f in report["findings"]) == ["Committed", "Staged", "Unstaged", "Untracked"]
    assert report["changed_paths"] == ["committed.txt", "readme.txt", "staged.txt", "untracked.txt"]


def test_rename_and_deletion_recheck_unchanged_referrers(project):
    project.configure([project.spec("refs", "ref")])
    project.write("target.txt", "content\n")
    project.write("user.txt", "ref=target.txt\n")
    project.snapshot()
    (project.root / "target.txt").rename(project.root / "moved.txt")
    report = project.run(session="s1")
    assert report["status"] == "blocked"
    assert findings(report) == [("user.txt", 1, "missing-ref", "target.txt")]
    project.write("user.txt", "ref=moved.txt\n")
    assert project.run(session="s1")["status"] == "passed"


def test_rename_carries_debt_forward(project):
    project.configure([project.spec("tokens", "token")])
    project.write("a.txt", "x\nBAD Legacy\ny\n")
    project.snapshot()
    (project.root / "a.txt").rename(project.root / "b.txt")
    report = project.run(session="s1")
    assert report["status"] == "passed" and [d["path"] for d in report["debt"]] == ["b.txt"]
    # A modified copy that is no longer a near-identical rename is a new finding.
    project.write("b.txt", "BAD Legacy\n")
    assert project.run(session="s1")["status"] == "blocked"


def test_excluded_and_unmatched_changes_skip(project):
    project.configure([project.spec("tokens", "token", paths=["*.txt"])])
    project.snapshot()
    project.write("docs/example.txt", "BAD Ignored\n")
    assert project.run(session="s1")["status"] == "skipped"
    project.write("data/blob.bin", "binary")
    report = project.run(session="s1")
    assert report["status"] == "skipped" and report["checks"][0]["reason"] == "no matching changes"
    assert report["changed_paths"] == ["data/blob.bin"]


def test_warnings_never_block_and_are_normalized(project):
    project.configure([project.spec("tokens", "warn")])
    project.snapshot()
    project.write("a.txt", "BAD Soft\n")
    report = project.run(session="s1")
    assert report["status"] == "passed"
    assert [f["severity"] for f in report["findings"]] == ["warning"]


def test_fail_fast_stops_after_a_blocked_check_but_not_in_full_mode(project):
    project.configure([project.spec("first", "token"), project.spec("second", "ref")], fail_fast=True)
    project.snapshot()
    project.write("a.txt", "BAD One\nref=nope.txt\n")
    report = project.run(session="s1")
    assert [(c["name"], c["status"]) for c in report["checks"]] == [("first", "blocked"), ("second", "skipped")]
    full = project.run(full=True)
    assert [c["status"] for c in full["checks"]] == ["blocked", "blocked"]


def test_full_audit_has_no_debt(project):
    project.configure([project.spec("tokens", "token")])
    project.write("a.txt", "BAD Legacy\n")
    project.commit("legacy")
    report = project.run(full=True)
    assert report["status"] == "blocked" and report["debt"] == [] and report["scope"] == "full"
    assert "a.txt" in report["changed_paths"]


def test_provider_input_contract(project, tmp_path, monkeypatch):
    capture = tmp_path / "capture.jsonl"
    monkeypatch.setenv("FAKE_CAPTURE", str(capture))
    project.configure([project.spec("tokens", "token")])
    project.write("a.txt", "one\ntwo\nthree\nfour\n")
    project.write("b.txt", "x\n")
    project.write("gone.txt", "g\n")
    base = project.commit("start")
    project.write("a.txt", "one\nTWO\nthree\nfour\nfive\nBAD Added\n")
    (project.root / "gone.txt").unlink()
    project.write("c.txt", "new\n")
    project.write("data/blob.bin", "bin")
    report = project.run(base=base)
    assert report["status"] == "blocked"
    first = json.loads(capture.read_text().splitlines()[0])
    assert first["schema"] == "afkmode.check-input/1" and first["role"] == "current"
    assert first["base"] == base and first["check"] == "tokens" and first["tree"] == first["project_root"]
    by_path = {c["path"]: c for c in first["changed"]}
    assert by_path["a.txt"] == {"path": "a.txt", "status": "M", "lines": [[2, 2], [5, 6]], "old_path": None}
    assert by_path["c.txt"]["status"] == "A" and by_path["c.txt"]["lines"] == [[1, 1]]
    assert by_path["gone.txt"]["status"] == "D"
    assert by_path["data/blob.bin"]["lines"] is None
    assert "a.txt" in first["files"] and "gone.txt" not in first["files"]
    # The finding on a.txt:6 is new, so a baseline pass ran on a materialized tree with content files.
    roles = [json.loads(line)["role"] for line in capture.read_text().splitlines()]
    assert roles == ["current", "baseline"]
    baseline = json.loads(capture.read_text().splitlines()[1])
    assert baseline["tree"] != baseline["project_root"] and baseline["changed"] == []
    # Both roles run in the project root, so relative provider paths keep working.
    import os
    assert os.path.samefile(first["cwd"], first["project_root"])
    assert os.path.samefile(baseline["cwd"], baseline["project_root"])
    assert not (__import__("pathlib").Path(baseline["tree"])).exists()  # removed after the run


def test_baseline_not_evaluated_without_current_findings_or_when_debt_is_off(project, tmp_path, monkeypatch):
    capture = tmp_path / "capture.jsonl"
    monkeypatch.setenv("FAKE_CAPTURE", str(capture))
    project.configure([project.spec("tokens", "token"), project.spec("raw", "token", debt=False)])
    project.snapshot()
    project.write("a.txt", "fine\n")
    project.run(session="s1")
    assert [json.loads(l)["role"] for l in capture.read_text().splitlines()] == ["current", "current"]
    capture.unlink()
    project.write("a.txt", "BAD X\n")
    report = project.run(session="s1")
    roles = [(json.loads(l)["check"], json.loads(l)["role"]) for l in capture.read_text().splitlines()]
    assert roles == [("tokens", "current"), ("tokens", "baseline"), ("raw", "current")]
    assert len(report["findings"]) == 2


def test_cache_reuses_results_until_content_changes(project, tmp_path, monkeypatch):
    capture = tmp_path / "capture.jsonl"
    monkeypatch.setenv("FAKE_CAPTURE", str(capture))
    project.configure([project.spec("tokens", "token", cache=True)])
    project.snapshot()
    project.write("a.txt", "BAD One\n")
    first = project.run(session="s1")
    second = project.run(session="s1")
    assert first["checks"][0]["cached"] is False and second["checks"][0]["cached"] is True
    assert findings(first) == findings(second)
    calls = len(capture.read_text().splitlines())
    project.write("a.txt", "BAD One\nBAD Two\n")
    third = project.run(session="s1")
    assert third["checks"][0]["cached"] is False and len(third["findings"]) == 2
    assert len(capture.read_text().splitlines()) > calls


@pytest.mark.parametrize("mode,kind", [("garbage", "provider"), ("crash", "provider"), ("fail", "setup")])
def test_provider_failures_are_exit_2(project, mode, kind):
    project.configure([project.spec("broken", mode)])
    project.snapshot()
    project.write("a.txt", "x\n")
    report = project.run(session="s1")
    assert report["status"] == "error" and report["checks"][0]["kind"] == kind
    assert runner.exit_code(report) == 2


def test_missing_provider_and_timeout_are_explicit(project):
    project.configure([{"name": "absent", "command": ["afkmode-no-such-tool-xyz"]}])
    project.snapshot()
    project.write("a.txt", "x\n")
    report = project.run(session="s1")
    assert (report["status"], report["kind"]) == ("error", "launch")
    project.configure([project.spec("slow", "sleep", timeout_seconds=1)])
    report = project.run(session="s1")
    assert (report["status"], report["kind"]) == ("error", "timeout")


def test_session_snapshot_is_kept_and_cannot_cross_checkouts(project, tmp_path):
    from afkmode_check import state
    project.configure([project.spec("tokens", "token")])
    first = project.snapshot()
    assert first["created"] is True
    project.write("a.txt", "BAD Later\n")
    assert project.snapshot()["created"] is False  # a repeat start keeps the original baseline
    assert project.run(session="s1")["status"] == "blocked"
    assert project.snapshot(refresh=True)["created"] is True
    assert project.run(session="s1")["status"] == "skipped"
    from conftest import make_project
    other = make_project(tmp_path, "other")
    other.configure([other.spec("tokens", "token")])
    other.commit("init")
    target = state.session_snapshot_path(other.root, "s1")
    target.parent.mkdir(parents=True)
    target.write_bytes(state.session_snapshot_path(project.root, "s1").read_bytes())
    with pytest.raises(CheckError, match="checkout or project input scope"):
        other.run(session="s1")
    with pytest.raises(CheckError, match="No snapshot"):
        project.run(session="unknown")


def test_scope_choice_is_required(project):
    with pytest.raises(CheckError, match="exactly one"):
        project.run()


def test_cli_json_exit_codes_and_entry_point(project, capsys):
    project.configure([project.spec("tokens", "token")])
    root = str(project.root)
    assert cli.main(["snapshot", "--session", "s9", "--project", root]) == 0
    snap = json.loads(capsys.readouterr().out)
    assert snap["status"] == "captured" and snap["created"] is True and snap["session"] == "s9"
    assert cli.main(["run", "--session", "s9", "--json", "--project", root]) == 0
    assert json.loads(capsys.readouterr().out)["status"] == "skipped"
    project.write("a.txt", "BAD Cli\n")
    assert cli.main(["run", "--session", "s9", "--json", "--project", root]) == 1
    report = json.loads(capsys.readouterr().out)
    assert report["schema"] == "afkmode.findings/1" and report["findings"][0]["check"] == "tokens"
    assert cli.main(["run", "--session", "missing", "--json", "--project", root]) == 2
    assert json.loads(capsys.readouterr().out)["kind"] == "baseline"
    assert cli.main(["run", "--json", "--project", root]) == 2  # no scope given
    capsys.readouterr()
    assert cli.main(["run", "--base", "HEAD", "--project", root]) == 1
    assert "bad-token" in capsys.readouterr().out
    assert cli.main(["list", "--json", "--project", root]) == 0
    assert json.loads(capsys.readouterr().out)["checks"][0]["name"] == "tokens"
    # The latest report of a session run is stored for hooks.
    from afkmode_check import state
    assert (state.session_dir(project.root, "s9") / "latest.json").is_file()


def test_afkmode_command_discovers_check(project, capsys):
    from afkmode_core.cli import main
    project.configure([project.spec("tokens", "token")])
    assert main(["check", "list", "--project", str(project.root)]) == 0
    assert "tokens" in capsys.readouterr().out


def test_invalid_config_is_reported(project, capsys):
    project.configure([{"name": "x"}])
    assert cli.main(["list", "--project", str(project.root)]) == 2


def test_forget_deletes_one_session(project, capsys):
    project.configure([project.spec("tokens", "token")])
    root = str(project.root)
    from afkmode_check import state
    assert cli.main(["snapshot", "--session", "s7", "--project", root]) == 0
    assert cli.main(["snapshot", "--session", "s8", "--project", root]) == 0
    capsys.readouterr()
    assert cli.main(["forget", "--session", "s7", "--project", root]) == 0
    assert json.loads(capsys.readouterr().out)["existed"] is True
    assert not state.session_dir(project.root, "s7").exists() and state.session_dir(project.root, "s8").is_dir()
    assert cli.main(["forget", "--session", "s7", "--project", root]) == 0
    assert json.loads(capsys.readouterr().out)["existed"] is False
    assert cli.main(["run", "--session", "s7", "--json", "--project", root]) == 2
