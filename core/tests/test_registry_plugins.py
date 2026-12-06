import subprocess
import sys

import pytest
import yaml

from afkmode_core import config, plugins, registry


def make_repo(path, with_config=False):
    path.mkdir(parents=True)
    subprocess.run(["git", "init", "-q", str(path)], check=True)
    if with_config:
        (path / ".afkmode").mkdir()
        (path / ".afkmode" / "config.yml").write_text("a: 1\n")
    return path


def set_profile(cfgdir, projects):
    (cfgdir / "profile.yml").write_text(yaml.safe_dump({"projects": {k: str(v) for k, v in projects.items()}}))


def test_find_by_name_and_path(tmp_path, cfgdir):
    repo = make_repo(tmp_path / "alpha")
    set_profile(cfgdir, {"alpha": repo})
    p = registry.find_project("alpha")
    assert (p.name, p.registered) == ("alpha", True)
    p = registry.find_project(str(repo))
    assert (p.name, p.registered) == ("alpha", True)
    with pytest.raises(config.ConfigError):
        registry.find_project("nope")


def test_find_by_env(tmp_path, cfgdir, monkeypatch):
    repo = make_repo(tmp_path / "beta")
    set_profile(cfgdir, {"beta": repo})
    monkeypatch.setenv("AFKMODE_PROJECT", "beta")
    assert registry.find_project().name == "beta"


def test_find_by_cwd(tmp_path, cfgdir):
    repo = make_repo(tmp_path / "gamma")
    sub = repo / "deep" / "er"
    sub.mkdir(parents=True)
    set_profile(cfgdir, {"gamma": repo})
    p = registry.find_project(cwd=sub)
    assert p.name == "gamma" and p.registered


def test_unregistered_needs_config(tmp_path):
    plain = make_repo(tmp_path / "plain")
    assert registry.find_project(cwd=plain) is None
    withcfg = make_repo(tmp_path / "withcfg", with_config=True)
    p = registry.find_project(cwd=withcfg)
    assert p.name == "withcfg" and not p.registered
    assert registry.find_project(cwd=tmp_path) is None


def test_load_entry_from_file(tmp_path):
    root = tmp_path / "proj"
    (root / "tools").mkdir(parents=True)
    (root / "tools" / "plug.py").write_text("def make(cfg=None):\n    return 'made'\n")
    fn = plugins.load_entry("tools/plug.py:make", root)
    assert fn() == "made"
    with pytest.raises(config.ConfigError):
        plugins.load_entry("tools/missing.py:make", root)
    with pytest.raises(config.ConfigError):
        plugins.load_entry("tools/plug.py:nothing", root)


def test_load_entry_from_module(tmp_path, monkeypatch):
    (tmp_path / "afk_testmod.py").write_text("def go():\n    return 7\n")
    monkeypatch.syspath_prepend(str(tmp_path))
    assert plugins.load_entry("afk_testmod:go", None)() == 7


def test_load_with_groups(tmp_path):
    root = tmp_path / "proj"
    root.mkdir()
    (root / "p.py").write_text("def a():\n    return 'a'\ndef b():\n    return 'b'\n")
    cfg = config.ResolvedConfig(
        data={"plugins": ["p.py:a", {"entry": "p.py:b", "group": "check"}]}, project_root=root)
    assert [f() for f in plugins.load(cfg, "check")] == ["a", "b"]
    assert [f() for f in plugins.load(cfg, "qa")] == ["a"]


def test_tool_available():
    assert plugins.tool_available("core")
    assert not plugins.tool_available("definitely_not_installed")


def test_machine_projects_extend_and_override_profile(tmp_path, cfgdir):
    a = tmp_path / "a"
    b = tmp_path / "b"
    a.mkdir()
    b.mkdir()
    (cfgdir / "profile.yml").write_text(f"projects:\n  one: '{a}'\n  two: '{a}'\n", encoding="utf-8")
    (cfgdir / "machine.yml").write_text(f"projects:\n  two: '{b}'\n", encoding="utf-8")
    reg = registry.registry()
    assert reg["one"] == a
    assert reg["two"] == b
    assert registry.find_project("two").root == b
