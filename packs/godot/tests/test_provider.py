import json
import sys

import pytest

from afkmode_godot import cli, provider
from conftest import change


def rules_of(report):
    return [(f["path"], f["line"], f["rule"], f["severity"]) for f in report["findings"]]


def test_resources_rule_end_to_end_with_moved_script(tree):
    tree.write("scripts/old.gd", "extends Node\n")
    tree.write("scripts/old.gd.uid", "uid://example1\n")
    tree.write("scenes/screen.tscn", '[ext_resource type="Script" uid="uid://example1" path="res://scripts/old.gd" id="1"]\n')
    assert tree.provider(["resources"])[1] == 0
    for suffix in (".gd", ".gd.uid"):
        (tree.root / f"scripts/old{suffix}").rename(tree.root / f"scripts/new{suffix}")
    assert tree.provider(["resources"])[1] == 0
    tree.remove("scripts/new.gd.uid")
    report, code = tree.provider(["resources"])
    assert code == 1 and rules_of(report) == [("scenes/screen.tscn", 1, "missing-resource", "error")]
    assert report["check"] == "godot-test" and report["schema"] == "afkmode.findings/1"


def test_resources_rule_honors_inputs_and_excludes(tree):
    tree.write("docs/example.gd", 'var a = preload("res://nope.gd")\n')
    assert tree.provider(["resources"])[1] == 0
    tree.write("scripts/real.gd", 'var a = preload("res://nope.gd")\n')
    assert tree.provider(["resources"])[1] == 1
    tree.configure(inputs=["*.gd"], exclude=["scripts/**", "docs/**"])
    assert tree.provider(["resources"])[1] == 0


def test_baseline_role_runs_only_static_rules(tree):
    tree.write("a.gd", "var x = 1 # WARN: unused\n")
    report, code = tree.provider(["resources", "parser"], role="baseline", changed=[])
    assert (code, report["findings"]) == (0, [])


def test_missing_engine_version_and_import_are_setup_errors(tree):
    report, code = tree.provider(["engine"])
    assert code == 0
    tree.configure(engine_version="4.0.stable.other")
    report, code = tree.provider(["engine"])
    assert code == 2 and report["status"] == "error" and "Expected Godot 4.0.stable.other" in report["message"]
    tree.configure(engine_version="4.9.stable.fake")
    assert tree.provider(["engine"])[1] == 0
    tree.configure(engine=None)
    report, code = tree.provider(["parser"], changed=[])
    assert code == 2 and "godot.engine is not configured" in report["message"]
    tree.configure(import_marker=".godot/global_script_class_cache.cfg")
    report, code = tree.provider(["parser"], changed=[])
    assert code == 2 and "import" in report["message"].lower()
    tree.configure(engine=str(tree.root / "no-such-engine.exe"))
    assert tree.provider(["engine"])[0]["kind"] == "setup"


def test_parser_warnings_only_on_changed_lines_and_errors_always(tree, monkeypatch):
    log = tree.root.parent / "engine.log"
    monkeypatch.setenv("FAKE_ENGINE_LOG", str(log))
    tree.write("scripts/a.gd", "extends Node\nvar a # WARN: old warning\nvar b # WARN: new warning\nvar c # ERR: broken\n")
    tree.write("scripts/b.gd", "var d # WARN: elsewhere\n")
    changed = [change("scripts/a.gd", lines=[[3, 4]]), change("project.godot", lines=[[1, 1]])]
    report, code = tree.provider(["parser"], changed=changed)
    assert code == 1
    assert rules_of(report) == [("scripts/a.gd", 3, "parser-warning", "warning"),
                                ("scripts/a.gd", 4, "parser-error", "error")]
    assert report["findings"][0]["subject"] == "new warning"
    calls = log.read_text().splitlines()
    assert sum("--check-only" in c for c in calls) == 1  # only the changed script is loaded
    # Every launch is headless and never waits on the debugger console.
    assert all("--headless" in c for c in calls)
    assert all("--ignore-error-breaks" in c and "--skip-breakpoints" in c for c in calls if "--check-only" in c)


def test_parser_full_audit_reports_every_warning_and_skips_deleted(tree):
    tree.write("a.gd", "var a # WARN: one\nvar b # WARN: two\n")
    tree.write("addons/x/p.gd", "var a # WARN: ignored dir\n")
    tree.configure(script_dirs=["scripts/"])
    changed = [change("a.gd"), change("gone.gd", "D", [])]
    assert tree.provider(["parser"], changed=changed, full=True)[0]["findings"] == []
    tree.configure()
    report, code = tree.provider(["parser"], changed=changed, full=True)
    assert code == 0 and [f["line"] for f in report["findings"]] == [1, 2]


def test_warnings_in_unchanged_files_are_not_reported(tree):
    tree.write("a.gd", "var a # WARN: one\n")
    assert tree.provider(["parser"], changed=[change("project.godot")])[0]["findings"] == []


def test_parser_timeout_is_a_setup_failure(tree):
    tree.write("a.gd", "var a # HANG\n")
    tree.configure(parser_timeout_seconds=1)
    report, code = tree.provider(["parser"], changed=[change("a.gd", "A", [[1, 1]])])
    assert (code, report["kind"]) == (2, "timeout")


def test_parallel_parser_jobs(tree):
    for n in range(4):
        tree.write(f"s{n}.gd", f"var a # WARN: w{n}\n")
    tree.configure(parser_jobs=3)
    report, code = tree.provider(["parser"], changed=[change(f"s{n}.gd", "A", [[1, 1]]) for n in range(4)])
    assert code == 0 and len(report["findings"]) == 4


def test_missing_input_environment_is_a_setup_error(monkeypatch):
    monkeypatch.delenv("AFKMODE_CHECK_INPUT", raising=False)
    report, code = provider.run_provider(("resources",))
    assert code == 2 and "AFKMODE_CHECK_INPUT" in report["message"]


def test_cli_review_reads_the_environment_contract(tree, monkeypatch, capsys):
    tree.write("a.gd", 'var a = preload("res://gone.gd")\n')
    monkeypatch.setenv("AFKMODE_CHECK_INPUT", str(tree.input()))
    assert cli.main(["review", "--rules", "resources"]) == 1
    out = json.loads(capsys.readouterr().out)
    assert out["findings"][0]["rule"] == "missing-resource"
    with pytest.raises(SystemExit):
        cli.main(["review", "--rules", "bogus"])


def test_check_setup_command(tree, capsys):
    assert cli.main(["check-setup", "--project", str(tree.root)]) == 0
    assert "ready" in capsys.readouterr().out
    tree.configure(engine_version="nope")
    assert cli.main(["check-setup", "--project", str(tree.root)]) == 2


def test_afkmode_command_discovers_godot(tree, monkeypatch, capsys):
    from afkmode_core.cli import main
    monkeypatch.setenv("AFKMODE_CHECK_INPUT", str(tree.input()))
    assert main(["godot", "review", "--rules", "resources"]) == 0
    assert json.loads(capsys.readouterr().out)["status"] == "passed"


def test_settings_defaults_and_validation(tree):
    from afkmode_core.config import ConfigError
    from afkmode_godot.settings import parse
    s = parse({}, tree.root)
    assert s.engine is None and s.resource_calls == ("preload",) and s.selected("a/b.gd") and not s.selected("docs/a.gd")
    with pytest.raises(ConfigError):
        parse({"inputs": "x"}, tree.root)


@pytest.mark.skipif(not __import__("os").environ.get("AFKMODE_TEST_GODOT"), reason="set AFKMODE_TEST_GODOT to a Godot executable")
def test_real_engine_reports_warnings_and_errors(tree):
    import os
    tree.configure(engine=os.environ["AFKMODE_TEST_GODOT"])
    tree.write("a.gd", "extends Node\nfunc f():\n\tvar unused = 1\n\treturn 5 / 2\n")
    tree.write("b.gd", "extends Node\nfunc f(:\n")
    changed = [change("a.gd", "A", [[1, 4]]), change("b.gd", "A", [[1, 2]])]
    report, code = tree.provider(["engine", "parser"], changed=changed)
    assert code == 1
    kinds = {(f["path"], f["rule"]) for f in report["findings"]}
    assert ("a.gd", "parser-warning") in kinds and ("b.gd", "parser-error") in kinds
