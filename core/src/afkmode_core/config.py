"""Layered configuration.

Layers, later wins (mappings merge recursively; lists and scalars replace):

1. tool defaults (``afkmode.defaults`` entry points; each resolves to a YAML file path)
2. user profile (``AFKMODE_PROFILE`` or ``profile.yml`` in the config dir)
3. project config (``<root>/.afkmode/config.yml``)
4. machine overrides (``machine.yml`` in the config dir, then ``<root>/.afkmode/local.yml``)

Strings get ``~`` and ``${VAR}`` expanded (unknown variables are left as written).
In the project and project-local layers, a string starting with ``./`` or ``../``
is resolved against the project root.
"""
from __future__ import annotations

import copy
import os
import re
from dataclasses import dataclass, field
from importlib import metadata
from pathlib import Path
from typing import Any, NamedTuple

import yaml

from . import paths


class ConfigError(Exception):
    """Invalid or unreadable configuration."""


class Source(NamedTuple):
    layer: str
    path: str


@dataclass
class ResolvedConfig:
    data: dict[str, Any]
    sources: list[Source] = field(default_factory=list)
    project_root: Path | None = None

    def section(self, name: str, default: Any = None) -> Any:
        if default is None:
            default = {}
        value = self.data.get(name)
        return copy.deepcopy(default if value is None else value)


_VAR = re.compile(r"\$\{([^}]+)\}")


def deep_merge(base: dict, override: dict) -> dict:
    out = copy.deepcopy(base)
    for key, value in override.items():
        if isinstance(value, dict) and isinstance(out.get(key), dict):
            out[key] = deep_merge(out[key], value)
        else:
            out[key] = copy.deepcopy(value)
    return out


def _expand_string(value: str, root: Path | None) -> str:
    value = _VAR.sub(lambda m: os.environ.get(m.group(1), m.group(0)), value)
    if value.startswith("~"):
        value = os.path.expanduser(value)
    elif root is not None and (value.startswith("./") or value.startswith("../")):
        value = os.path.normpath(os.path.join(str(root), value))
    return value


def _walk(value: Any, root: Path | None) -> Any:
    if isinstance(value, str):
        return _expand_string(value, root)
    if isinstance(value, list):
        return [_walk(v, root) for v in value]
    if isinstance(value, dict):
        return {k: _walk(v, root) for k, v in value.items()}
    return value


def read_yaml(path: Path) -> dict[str, Any] | None:
    """Read a mapping from a YAML file; None if the file does not exist."""
    if not path.is_file():
        return None
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = yaml.safe_load(fh)
    except yaml.YAMLError as exc:
        raise ConfigError(f"invalid YAML in {path}: {exc}") from exc
    except OSError as exc:
        raise ConfigError(f"cannot read {path}: {exc}") from exc
    if data is None:
        return {}
    if not isinstance(data, dict):
        raise ConfigError(f"{path}: top level must be a mapping")
    return data


def _defaults_entry_points():
    return metadata.entry_points(group="afkmode.defaults")


def default_files() -> list[Path]:
    """Defaults files from the ``afkmode.defaults`` entry points, core first."""
    found: list[tuple[str, Path]] = []
    for ep in _defaults_entry_points():
        try:
            found.append((ep.name, Path(ep.load())))
        except Exception as exc:  # a broken plugin must not hide the others
            raise ConfigError(f"cannot load defaults entry point '{ep.name}': {exc}") from exc
    found.sort(key=lambda item: (item[0] != "core", item[0]))
    return [p for _, p in found]


def profile_path(profile: str | os.PathLike | None = None) -> Path:
    if profile:
        return Path(os.path.expanduser(str(profile)))
    env = os.environ.get("AFKMODE_PROFILE")
    if env:
        return Path(os.path.expanduser(env))
    return paths.config_dir() / "profile.yml"


def load_profile(profile: str | os.PathLike | None = None) -> dict[str, Any]:
    """The expanded profile mapping alone ({} if absent)."""
    data = read_yaml(profile_path(profile))
    return _walk(data, None) if data else {}


def load_machine() -> dict[str, Any]:
    """The expanded per-user machine.yml alone ({} if absent)."""
    data = read_yaml(paths.config_dir() / "machine.yml")
    return _walk(data, None) if data else {}


def load(project_root: str | os.PathLike | None = None, *, profile: str | os.PathLike | None = None) -> ResolvedConfig:
    root = Path(project_root).resolve() if project_root else None
    data: dict[str, Any] = {}
    sources: list[Source] = []

    def apply(layer: str, path: Path, relative_root: Path | None) -> None:
        nonlocal data
        content = read_yaml(path)
        if content is None:
            return
        data = deep_merge(data, _walk(content, relative_root))
        sources.append(Source(layer, str(path)))

    for p in default_files():
        apply("defaults", p, None)
    apply("profile", profile_path(profile), None)
    if root is not None:
        apply("project", root / ".afkmode" / "config.yml", root)
    apply("machine", paths.config_dir() / "machine.yml", None)
    # AFKMODE_IGNORE_PROJECT_LOCAL=1 skips the git-ignored project layer: a host that must not take a worktree's
    # own settings (the queue's check gates) sets it, and machine.yml still applies.
    if root is not None and os.environ.get("AFKMODE_IGNORE_PROJECT_LOCAL", "").strip() not in ("1", "true", "yes"):
        apply("project-local", root / ".afkmode" / "local.yml", root)
    return ResolvedConfig(data=data, sources=sources, project_root=root)
