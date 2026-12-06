import json

import pytest
import yaml

from afkmode_core import cli


def test_config_json_section(tmp_path, cfgdir, capsys):
    root = tmp_path / "proj"
    (root / ".afkmode").mkdir(parents=True)
    (root / ".afkmode" / "config.yml").write_text(yaml.safe_dump({"check": {"timeout": 5, "dir": "./out"}}))
    (cfgdir / "profile.yml").write_text(yaml.safe_dump({"projects": {"p": str(root)}}))
    assert cli.main(["config", "--project", "p", "--section", "check", "--json"]) == 0
    data = json.loads(capsys.readouterr().out)
    assert data["timeout"] == 5 and data["dir"].endswith("out")


def test_config_yaml_explain(capsys):
    assert cli.main(["config", "--explain"]) == 0
    cap = capsys.readouterr()
    assert "privacy" in cap.out
    assert "source [defaults]" in cap.err


def test_config_bad_project_exit_2(capsys):
    assert cli.main(["config", "--project", "nonexistent-xyz"]) == 2
    assert "unknown project" in capsys.readouterr().err


def test_version_and_no_command(capsys):
    assert cli.main(["version"]) == 0
    assert capsys.readouterr().out.strip() == "0.1.0"
    assert cli.main([]) == 2


def test_projects_json(tmp_path, cfgdir, capsys):
    (cfgdir / "profile.yml").write_text(yaml.safe_dump({"projects": {"one": str(tmp_path / "one")}}))
    assert cli.main(["projects", "--json"]) == 0
    assert list(json.loads(capsys.readouterr().out)) == ["one"]


def test_install_dry_run(capsys):
    assert cli.main(["install", "check", "godot", "--dry-run"]) == 0
    out = capsys.readouterr().out.strip()
    assert out.startswith("uv tool install --reinstall")
    assert '"afkmode-core @ git+https://github.com/Swah/afkmode#subdirectory=core"' in out
    assert '--with "afkmode-check @ git+https://github.com/Swah/afkmode#subdirectory=check"' in out
    assert "#subdirectory=packs/godot" in out


def test_install_queue_and_errors(capsys, tmp_path):
    assert cli.main(["install", "queue", "--dry-run"]) == 0
    assert "PowerShell" in capsys.readouterr().out
    assert cli.main(["install", "bogus", "--dry-run"]) == 2
    assert cli.main(["install", "hooks", "--dry-run", "--source", f"path:{tmp_path}"]) == 0
    out = capsys.readouterr().out
    assert f"{tmp_path}/hooks" in out


def test_subcommand_discovery(monkeypatch, capsys):
    def register(sub):
        p = sub.add_parser("hello")
        p.set_defaults(func=lambda args: print("hi") or 0)

    class EP:
        name = "hello"
        def load(self):
            return register

    monkeypatch.setattr(cli, "_command_entry_points", lambda: [EP()])
    assert cli.main(["hello"]) == 0
    assert capsys.readouterr().out.strip() == "hi"


def test_install_dry_run_point_and_talk(capsys):
    from afkmode_core import cli
    assert cli.main(["install", "talk", "--dry-run"]) == 0
    out = capsys.readouterr().out
    assert "afkmode-point-and-talk @ git+https://github.com/Swah/afkmode#subdirectory=point-and-talk" in out
