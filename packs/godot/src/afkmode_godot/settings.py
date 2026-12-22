"""The ``godot:`` config section with packaged defaults applied."""
from __future__ import annotations

import os
import shutil
from dataclasses import dataclass
from fnmatch import fnmatchcase
from pathlib import Path

from afkmode_core.config import ConfigError, deep_merge, read_yaml

from . import DEFAULTS_FILE


@dataclass(frozen=True)
class GodotSettings:
    engine: tuple[str, ...] | None
    engine_version: str | None
    import_marker: str
    inputs: tuple[str, ...]
    exclude: tuple[str, ...]
    source_extensions: tuple[str, ...]
    script_dirs: tuple[str, ...]
    resource_calls: tuple[str, ...]
    parser_timeout_seconds: float
    parser_jobs: int
    root: Path
    index_path: str
    portable_path: str | None

    def selected(self, path: str) -> bool:
        if any(fnmatchcase(path, p) for p in self.exclude):
            return False
        return any(fnmatchcase(path, p) for p in self.inputs)

    def in_script_dirs(self, path: str) -> bool:
        return not self.script_dirs or any(path.startswith(d) for d in self.script_dirs)


def _list(section: dict, key: str) -> tuple[str, ...]:
    value = section.get(key)
    if not isinstance(value, list) or any(not isinstance(v, str) or not v for v in value):
        raise ConfigError(f"godot.{key} must be a list of non-empty strings")
    return tuple(value)


def _engine(value, root: Path) -> tuple[str, ...] | None:
    if value in (None, ""):
        return None
    parts = [value] if isinstance(value, str) else value
    if not isinstance(parts, list) or not parts or any(not isinstance(p, str) or not p for p in parts):
        raise ConfigError("godot.engine must be a path or a command list")
    first = Path(os.path.expanduser(parts[0]))
    if not first.is_absolute():
        local = root / first
        found = shutil.which(parts[0])
        first = local if local.exists() or not found else Path(found)
    return (str(first), *parts[1:])


def parse(section: dict | None, root) -> GodotSettings:
    defaults = (read_yaml(DEFAULTS_FILE) or {}).get("godot", {})
    merged = deep_merge(defaults, section or {})
    root = Path(root)
    marker = merged.get("import_marker")
    if not isinstance(marker, str) or not marker:
        raise ConfigError("godot.import_marker must be a non-empty path")
    index_path = merged.get("index_path")
    if not isinstance(index_path, str) or not index_path:
        raise ConfigError("godot.index_path must be a non-empty path")
    portable_path = merged.get("portable_path")
    if portable_path is not None and (not isinstance(portable_path, str) or not portable_path):
        raise ConfigError("godot.portable_path must be a path or null")
    version = merged.get("engine_version")
    return GodotSettings(
        engine=_engine(merged.get("engine"), root), engine_version=None if version in (None, "") else str(version),
        import_marker=marker, inputs=_list(merged, "inputs"), exclude=_list(merged, "exclude"),
        source_extensions=_list(merged, "source_extensions"), script_dirs=_list(merged, "script_dirs"),
        resource_calls=_list(merged, "resource_calls"),
        parser_timeout_seconds=float(merged.get("parser_timeout_seconds", 60)),
        parser_jobs=max(1, int(merged.get("parser_jobs", 1))), root=root, index_path=index_path,
        portable_path=portable_path)
