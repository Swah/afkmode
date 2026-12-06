"""Plugin loading: ``path/to/file.py:callable`` (relative to the project root) or ``module:callable``."""
from __future__ import annotations

import hashlib
import importlib
import importlib.util
import os
import sys
from pathlib import Path
from typing import Any, Callable

from .config import ConfigError, ResolvedConfig


def _split(spec: str) -> tuple[str, str]:
    # rsplit: a Windows drive letter in the path part also contains a colon.
    target, sep, attr = spec.rpartition(":")
    if not sep or not target or not attr:
        raise ConfigError(f"invalid plugin entry '{spec}': expected 'path/to/file.py:callable' or 'module:callable'")
    return target, attr


def load_entry(spec: str, project_root: str | os.PathLike | None) -> Callable[..., Any]:
    target, attr = _split(spec)
    if target.endswith(".py") or "/" in target or "\\" in target:
        path = Path(target)
        if not path.is_absolute():
            if project_root is None:
                raise ConfigError(f"plugin '{spec}' is a relative path but there is no project root")
            path = Path(project_root) / path
        path = path.resolve()
        if not path.is_file():
            raise ConfigError(f"plugin file not found: {path}")
        digest = hashlib.sha1(str(path).encode("utf-8")).hexdigest()[:12]
        module_name = f"afkmode_plugin_{digest}_{path.stem}"
        spec_obj = importlib.util.spec_from_file_location(module_name, path)
        if spec_obj is None or spec_obj.loader is None:
            raise ConfigError(f"cannot import plugin file: {path}")
        module = importlib.util.module_from_spec(spec_obj)
        sys.modules[module_name] = module
        try:
            spec_obj.loader.exec_module(module)
        except Exception as exc:
            sys.modules.pop(module_name, None)
            raise ConfigError(f"plugin '{spec}' failed to import: {exc}") from exc
    else:
        try:
            module = importlib.import_module(target)
        except ImportError as exc:
            raise ConfigError(f"plugin module '{target}' cannot be imported: {exc}") from exc
    try:
        return getattr(module, attr)
    except AttributeError as exc:
        raise ConfigError(f"plugin '{spec}': no attribute '{attr}'") from exc


def load(config: ResolvedConfig, group: str | None = None) -> list[Callable[..., Any]]:
    """Load ``plugins:`` entries. An entry is a string, or a mapping ``{entry: ..., group: ...}``.

    Entries without a group load for every group; entries with one load only when it matches.
    """
    out = []
    for item in config.data.get("plugins") or []:
        if isinstance(item, str):
            spec, item_group = item, None
        elif isinstance(item, dict) and isinstance(item.get("entry"), str):
            spec, item_group = item["entry"], item.get("group")
        else:
            raise ConfigError(f"invalid plugins entry: {item!r}")
        if group is not None and item_group is not None and item_group != group:
            continue
        out.append(load_entry(spec, config.project_root))
    return out


def tool_available(name: str) -> bool:
    try:
        return importlib.util.find_spec(f"afkmode_{name}") is not None
    except (ImportError, ValueError):
        return False
