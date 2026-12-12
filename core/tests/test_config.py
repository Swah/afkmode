import pytest
import yaml

from afkmode_core import config, paths


def write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data if isinstance(data, str) else yaml.safe_dump(data), encoding="utf-8")


def test_defaults_only():
    cfg = config.load()
    assert cfg.data["privacy"]["denylist"] == []
    assert cfg.sources[0].layer == "defaults"
    assert cfg.section("missing") == {}
    assert cfg.section("missing", {"a": 1}) == {"a": 1}


def test_merge_semantics():
    base = {"a": {"x": 1, "y": [1, 2]}, "s": 1}
    over = {"a": {"y": [3], "z": 2}, "s": 2}
    assert config.deep_merge(base, over) == {"a": {"x": 1, "y": [3], "z": 2}, "s": 2}
    assert base["a"]["y"] == [1, 2]


def test_layer_order(tmp_path, cfgdir):
    root = tmp_path / "proj"
    write(cfgdir / "profile.yml", {"v": "profile", "p": 1})
    write(root / ".afkmode" / "config.yml", {"v": "project", "q": 1})
    write(cfgdir / "machine.yml", {"v": "machine", "m": 1})
    cfg = config.load(root)
    assert cfg.data["v"] == "machine" and cfg.data["p"] == cfg.data["q"] == cfg.data["m"] == 1
    write(root / ".afkmode" / "local.yml", {"v": "local"})
    cfg = config.load(root)
    assert cfg.data["v"] == "local"
    assert [s.layer for s in cfg.sources] == ["defaults", "profile", "project", "machine", "project-local"]


def test_env_and_tilde_expansion(tmp_path, cfgdir, monkeypatch):
    monkeypatch.setenv("AFK_TEST_VAR", "val")
    write(cfgdir / "profile.yml", {"a": "x-${AFK_TEST_VAR}", "b": "${AFK_NOPE}", "c": "~/thing", "d": ["${AFK_TEST_VAR}"]})
    d = config.load().data
    assert d["a"] == "x-val"
    assert d["b"] == "${AFK_NOPE}"
    assert d["c"].startswith(str(tmp_path / "home"))
    assert d["d"] == ["val"]


def test_relative_paths_resolve_in_project_layers_only(tmp_path, cfgdir):
    root = tmp_path / "proj"
    write(cfgdir / "profile.yml", {"prof": "./stay"})
    write(root / ".afkmode" / "config.yml", {"a": "./sub/x", "b": "../up", "c": "plain/rel"})
    write(root / ".afkmode" / "local.yml", {"d": ["./l"]})
    d = config.load(root).data
    assert d["prof"] == "./stay"
    assert d["a"] == str((root / "sub" / "x").resolve())
    assert d["b"] == str(root.resolve().parent / "up")
    assert d["c"] == "plain/rel"
    assert d["d"] == [str((root / "l").resolve())]


def test_invalid_yaml_names_file(tmp_path):
    root = tmp_path / "proj"
    write(root / ".afkmode" / "config.yml", "a: [unclosed\n")
    with pytest.raises(config.ConfigError) as ei:
        config.load(root)
    assert "config.yml" in str(ei.value)


def test_non_mapping_rejected(tmp_path):
    root = tmp_path / "proj"
    write(root / ".afkmode" / "config.yml", "- a\n- b\n")
    with pytest.raises(config.ConfigError):
        config.load(root)


def test_profile_from_env_and_config_dir(tmp_path, cfgdir, monkeypatch):
    write(cfgdir / "profile.yml", {"who": "configdir"})
    assert config.load().data["who"] == "configdir"
    other = tmp_path / "other.yml"
    write(other, {"who": "env"})
    monkeypatch.setenv("AFKMODE_PROFILE", str(other))
    assert config.load().data["who"] == "env"
    assert config.load(profile=cfgdir / "profile.yml").data["who"] == "configdir"


def test_paths_overrides(tmp_path, monkeypatch):
    assert paths.config_dir() == tmp_path / "cfg"
    monkeypatch.setenv("AFKMODE_STATE_DIR", str(tmp_path / "st"))
    monkeypatch.setenv("AFKMODE_CACHE_DIR", str(tmp_path / "ca"))
    assert paths.state_dir() == tmp_path / "st"
    assert paths.cache_dir() == tmp_path / "ca"
    monkeypatch.delenv("AFKMODE_CONFIG_DIR")
    assert paths.config_dir().name == "afkmode"


def test_ignore_project_local_switch(tmp_path, cfgdir, monkeypatch):
    root = tmp_path / "proj"
    write(root / ".afkmode" / "config.yml", {"v": "project"})
    write(cfgdir / "machine.yml", {"m": "machine"})
    write(root / ".afkmode" / "local.yml", {"v": "local"})
    monkeypatch.setenv("AFKMODE_IGNORE_PROJECT_LOCAL", "1")
    cfg = config.load(root)
    assert cfg.data["v"] == "project" and cfg.data["m"] == "machine"
    assert "project-local" not in [s.layer for s in cfg.sources]
    monkeypatch.delenv("AFKMODE_IGNORE_PROJECT_LOCAL")
    assert config.load(root).data["v"] == "local"
