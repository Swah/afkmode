"""The ``check:`` config section, validated."""
from __future__ import annotations

from dataclasses import dataclass, field

from afkmode_core.config import ConfigError

from .snapshot import Scope


@dataclass(frozen=True)
class CheckSpec:
    name: str
    command: tuple[str, ...]
    paths: tuple[str, ...] = ()
    timeout_seconds: int = 120
    debt: bool = True     # evaluate the baseline too and treat matching findings as debt
    cache: bool = False   # reuse results while the snapshot contents are unchanged


@dataclass(frozen=True)
class Settings:
    scope: Scope
    checks: tuple[CheckSpec, ...]
    fail_fast: bool = False
    timeout_seconds: int = 120
    raw: dict = field(default_factory=dict, compare=False)


def _strings(section: dict, key: str, where: str) -> tuple[str, ...]:
    value = section.get(key, [])
    if not isinstance(value, list) or any(not isinstance(v, str) or not v for v in value):
        raise ConfigError(f"{where}{key} must be a list of non-empty strings")
    return tuple(value)


def parse(section: dict) -> Settings:
    if not isinstance(section, dict):
        raise ConfigError("'check' must be a mapping")
    scope = Scope(_strings(section, "inputs", "check."), _strings(section, "exclude", "check."),
                  _strings(section, "content", "check."))
    timeout = section.get("timeout_seconds", 120)
    if not isinstance(timeout, (int, float)) or timeout <= 0:
        raise ConfigError("check.timeout_seconds must be a positive number")
    checks, seen = [], set()
    for index, item in enumerate(section.get("checks") or []):
        where = f"check.checks[{index}]."
        if not isinstance(item, dict) or not isinstance(item.get("name"), str) or not item["name"]:
            raise ConfigError(f"check.checks[{index}] needs a name")
        if item["name"] in seen:
            raise ConfigError(f"duplicate check name '{item['name']}'")
        seen.add(item["name"])
        command = _strings(item, "command", where)
        if not command:
            raise ConfigError(f"{where}command must be a non-empty list")
        limit = item.get("timeout_seconds", timeout)
        if not isinstance(limit, (int, float)) or limit <= 0:
            raise ConfigError(f"{where}timeout_seconds must be a positive number")
        checks.append(CheckSpec(item["name"], command, _strings(item, "paths", where), limit,
                                bool(item.get("debt", True)), bool(item.get("cache", False))))
    return Settings(scope, tuple(checks), bool(section.get("fail_fast", False)), timeout, section)
