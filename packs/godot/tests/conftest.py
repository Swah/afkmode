"""Generic fixtures: a throwaway Godot-shaped project tree and a fake engine script."""
import json
import sys
import textwrap
from pathlib import Path

import pytest
import yaml

FAKE_ENGINE = textwrap.dedent('''
    import os, sys, time
    argv = sys.argv[1:]
    log = os.environ.get("FAKE_ENGINE_LOG")
    if log:
        with open(log, "a", encoding="utf-8") as out:
            out.write(" ".join(argv) + "\\n")
    if "--version" in argv:
        print(os.environ.get("FAKE_ENGINE_VERSION", "4.9.stable.fake"))
        sys.exit(0)
    script = argv[argv.index("--script") + 1]
    path = script[len("res://"):]
    root = argv[argv.index("--path") + 1]
    print("Fake Engine v4.9")
    print()
    code = 0
    with open(os.path.join(root, path), encoding="utf-8") as handle:
        for number, line in enumerate(handle.read().splitlines(), 1):
            if "HANG" in line:
                time.sleep(30)
            if "WARN:" in line:
                print("WARNING: " + line.split("WARN:", 1)[1].strip())
                print("     at: GDScript::reload (res://%s:%d)" % (path, number))
            if "ERR:" in line:
                print("SCRIPT ERROR: Parse Error: " + line.split("ERR:", 1)[1].strip())
                print("   at: GDScript::reload (res://%s:%d)" % (path, number))
                code = 1
    sys.exit(code)
''')


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    for var in ("AFKMODE_PROFILE", "AFKMODE_PROJECT", "XDG_CONFIG_HOME"):
        monkeypatch.delenv(var, raising=False)
    monkeypatch.setenv("AFKMODE_CONFIG_DIR", str(tmp_path / "cfg"))
    return tmp_path


class Tree:
    def __init__(self, root: Path, engine: Path):
        self.root, self.engine = root, engine

    def write(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(text.encode("utf-8"))

    def remove(self, path):
        (self.root / path).unlink()

    def configure(self, **godot):
        godot.setdefault("engine", [sys.executable, str(self.engine)])
        godot.setdefault("import_marker", "project.godot")
        self.write(".afkmode/config.yml", yaml.safe_dump({"godot": godot}))

    def files(self):
        return sorted(p.relative_to(self.root).as_posix() for p in self.root.rglob("*")
                      if p.is_file() and ".afkmode" not in p.relative_to(self.root).parts)

    def input(self, changed=None, role="current", full=False, tree=None):
        data = {"schema": "afkmode.check-input/1", "check": "godot-test", "role": role,
                "project_root": str(self.root), "tree": str(tree or self.root), "base": None, "snapshot": None,
                "full": full, "files": self.files(), "changed": changed or []}
        path = self.root.parent / "input.json"
        path.write_text(json.dumps(data), encoding="utf-8")
        return path

    def provider(self, rules, **kwargs):
        from afkmode_godot import provider
        return provider.run_provider(tuple(rules), self.input(**kwargs))


@pytest.fixture
def tree(tmp_path):
    engine = tmp_path / "fake_engine.py"
    engine.write_text(FAKE_ENGINE, encoding="utf-8")
    root = tmp_path / "game"
    root.mkdir()
    t = Tree(root, engine)
    t.write("project.godot", "config_version=5\n")
    t.configure()
    return t


def change(path, status="M", lines=None, old_path=None):
    return {"path": path, "status": status, "lines": lines, "old_path": old_path}
