"""The ``afkmode talk`` subcommand and the standalone script."""

from __future__ import annotations

import json

import pytest

from afkmode_core import cli as core_cli
from afkmode_talk import cli
from afkmode_talk import config as cfgmod

SUBCOMMANDS = ["start", "stop", "toggle", "process", "review", "import", "file-issue", "migrate-evidence", "doctor", "hotkeys",
               "setup", "list", "skill-path"]


COMMAND_ARGS = {
    "import": ["video.mp4"],
    "file-issue": ["--repo", "o/n", "--title", "A title", "--body-file", "body.md", "--attach", "f.png",
                   "--state", "issue.json"],
    "migrate-evidence": ["--repo", "o/n", "--state", "migration.json"],
}


def entry_point_installed():
    from importlib import metadata
    return any(ep.name == "talk" for ep in metadata.entry_points(group="afkmode.commands"))


def test_commands_are_registered_with_afkmode():
    if not entry_point_installed():
        pytest.skip("afkmode-point-and-talk is not installed with its entry points")
    parser = core_cli.build_parser()
    for sub in SUBCOMMANDS:
        args = parser.parse_args(["talk", sub, *COMMAND_ARGS.get(sub, [])])
        assert args.cmd == sub


def test_standalone_parser_has_the_same_commands():
    parser = cli.build_parser()
    for sub in SUBCOMMANDS:
        assert parser.parse_args([sub, *COMMAND_ARGS.get(sub, [])]).cmd == sub


def test_skill_path_points_at_the_skill(capsys):
    assert cli.main(["skill-path"]) == 0
    folder = capsys.readouterr().out.strip()
    assert (cli.Path(folder) / "SKILL.md").is_file() and (cli.Path(folder) / "PROCEDURE.md").is_file()
    assert str(cli.skill_path()) == folder


def test_list_reads_the_sessions_folder(sessions_dir, capsys):
    for name, project in (("2026-01-01_100000_my-game", "my-game"), ("2026-01-02_100000_other", "other")):
        d = sessions_dir / name
        d.mkdir(parents=True)
        (d / "session.json").write_text(json.dumps({"project": {"name": project}}), encoding="utf-8")
    assert cli.main(["list"]) == 0
    rows = json.loads(capsys.readouterr().out)
    assert [r["id"] for r in rows] == ["2026-01-02_100000_other", "2026-01-01_100000_my-game"]
    assert cli.main(["list", "--project", "my-game"]) == 0
    assert [r["project"] for r in json.loads(capsys.readouterr().out)] == ["my-game"]


def test_hotkeys_list_prints_the_bindings(profile, capsys):
    profile({"projects": {}, "talk": {"default_project": "my-game", "general_hotkey": "Ctrl+Alt+Shift+G",
                                      "hotkeys": {"other-app": "Ctrl+Alt+Shift+O"}}})
    assert cli.main(["hotkeys", "--list"]) == 0
    assert capsys.readouterr().out.splitlines() == ["Ctrl+Alt+Shift+R\tmy-game", "Ctrl+Alt+Shift+G\tGeneral",
                                                    "Ctrl+Alt+Shift+O\tother-app", "Ctrl+Shift+Alt+S\tpause/resume"]


def test_import_makes_a_session_without_recording_hardware(sessions_dir, tmp_path, profile, monkeypatch):
    from conftest import require_ffmpeg
    require_ffmpeg()
    import subprocess
    video = tmp_path / "clip.mkv"
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i",
                    "testsrc2=size=320x180:rate=10:duration=1", "-f", "lavfi", "-i", "anullsrc=r=16000:cl=mono",
                    "-t", "1", "-c:v", "libx264", "-c:a", "flac", str(video)], check=True)
    root = tmp_path / "checkout"
    root.mkdir()
    profile({"projects": {"my-game": str(root)}})
    assert cli.main(["import", str(video), "--project", "my-game", "--no-process", "--note", "imported"]) == 0
    assert video.exists()                                # the original is copied, not moved
    session = next(sessions_dir.iterdir())
    meta = json.loads((session / "session.json").read_text(encoding="utf-8"))
    assert meta["project"]["name"] == "my-game" and "at import" in meta["project"]["identity_captured"]
    assert (session / "recording.mkv").is_file()
    assert cfgmod.load()["sessions_dir"] == str(sessions_dir.resolve())
