"""Starts the interactive agent review of a session (the point-and-talk-review skill) on the first account with
capacity. The command, the accounts and the project adapter all come from the ``talk.review`` settings."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import traceback
from pathlib import Path

from . import config as cfgmod
from . import platform as plat
from .platform import NotSupported  # noqa: F401
from . import sessions

PROBE_TIMEOUT_S = 60
LIMIT = re.compile(r"(hit|reached|exceeded) your .*limit|usage limit|limit reached|out of (extra )?usage", re.I)
AUTH = re.compile(r"not logged in|please run /login|invalid api key|oauth token|authentication", re.I)
DEFAULT_ACCOUNT = {"name": "default", "config_dir": None}
DEFAULT_PROMPT = ("/point-and-talk-review {session_id} Review this session, then propose a task breakdown: each issue "
                  "with its title, labels, size, dependencies and the images it would use, noting existing issues to "
                  "update instead. Do not create issues or publish anything: wait for my answer.")


def open_window(session: Path) -> None:
    """Run `afkmode talk review` in its own console. The recorder host that calls this has no console."""
    if os.name != "nt":
        raise NotSupported("Opening the review window", sys.platform)
    from .recorder import python_with_console
    subprocess.Popen([python_with_console(), "-m", "afkmode_talk", "review", str(session), "--pause"],
                     creationflags=subprocess.CREATE_NEW_CONSOLE, close_fds=True)


def adapter_path(cfg: dict, project_root: Path | None) -> Path | None:
    value = (cfg.get("review") or {}).get("adapter")
    if not value:
        return None
    text = str(value)
    if "{project_root}" in text:
        if project_root is None:
            return None
        text = text.replace("{project_root}", str(project_root))
    path = Path(os.path.expandvars(text)).expanduser()
    if not path.is_absolute() and project_root is not None:
        path = Path(project_root) / path
    return path


def _fill(text: str, values: dict[str, str]) -> str:
    for key, value in values.items():
        text = text.replace("{" + key + "}", value)
    return text


def prompt(cfg: dict, session_id: str, session_dir: Path | None = None, project_root: Path | None = None) -> str:
    settings = cfg.get("review") or {}
    adapter = adapter_path(cfg, project_root)
    text = _fill(str(settings.get("prompt") or DEFAULT_PROMPT),
                 {"session_id": session_id, "session_dir": str(session_dir or ""),
                  "project_root": str(project_root or ""), "adapter": str(adapter or "")})
    if adapter is not None:
        text += f" Project-specific review instructions are in {adapter}: read them first."
    return text


def command(cfg: dict, session_id: str, session_dir: Path | None = None, project_root: Path | None = None) -> list[str]:
    """The review argv with placeholders filled; empty items are dropped."""
    settings = cfg.get("review") or {}
    template = settings.get("command")
    if not isinstance(template, list) or not template:
        raise ValueError("talk.review.command must be a non-empty list (argv)")
    adapter = adapter_path(cfg, project_root)
    values = {"prompt": prompt(cfg, session_id, session_dir, project_root), "session_id": session_id,
              "session_dir": str(session_dir or ""), "project_root": str(project_root or ""),
              "model": str(settings.get("model") or ""), "adapter": str(adapter or "")}
    # {prompt} first, so its own text is not scanned for placeholders a second time.
    out = []
    for item in template:
        item = str(item)
        out.append(values["prompt"] if item == "{prompt}" else _fill(item, {k: v for k, v in values.items() if k != "prompt"}))
    return [a for a in out if a != ""]


def accounts(cfg: dict) -> list[dict]:
    configured = [a for a in ((cfg.get("review") or {}).get("accounts") or []) if isinstance(a, dict)]
    return configured or [dict(DEFAULT_ACCOUNT)]


def account_env(account: dict) -> dict:
    """The account's own profile. No inherited agent session or API key can redirect or bill the review."""
    env = {k: v for k, v in os.environ.items() if not k.upper().startswith(("CLAUDE", "ANTHROPIC"))}
    if account.get("config_dir"):
        env["CLAUDE_CONFIG_DIR"] = str(Path(os.path.expandvars(str(account["config_dir"]))).expanduser())
    return env


def verdict(code: int, stdout: str, stderr: str) -> str:
    """"ok", "limit", "signed-out" or "unknown" from a `claude -p --output-format json` probe."""
    try:
        res = json.loads(stdout)
    except ValueError:
        res = {}
    if not isinstance(res, dict):
        res = {}
    if code == 0 and res and not res.get("is_error"):
        return "ok"
    text = f"{res.get('result') or stdout}\n{stderr}"
    status = res.get("api_error_status")
    if status == 429 or LIMIT.search(text):
        return "limit"
    if status == 401 or AUTH.search(text):
        return "signed-out"
    return "unknown"


def probe(claude: str, account: dict, model: str | None, cwd: Path | None = None) -> str:
    """One tiny request on the review's own model, so a per-model limit counts too."""
    args = [claude, "-p", "Reply OK", "--output-format", "json", "--no-session-persistence",
            "--tools", "", "--strict-mcp-config", "--disable-slash-commands", "--setting-sources", ""]
    if model:
        args += ["--model", model]
    try:
        r = subprocess.run(args, capture_output=True, timeout=PROBE_TIMEOUT_S, env=account_env(account),
                           stdin=subprocess.DEVNULL, cwd=str(cwd) if cwd else None)
    except (subprocess.TimeoutExpired, OSError):
        return "unknown"
    return verdict(r.returncode, r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace"))


def choose(accounts_: list[dict], check, echo=print) -> dict:
    """The first account that is not at its limit or signed out. If every one is, the first: its session shows why,
    and stays open to continue after the reset."""
    for account in accounts_:
        state = check(account)
        echo(f"{account['name']}: {state}")
        if state in ("ok", "unknown"):
            return account
    echo(f"No account has capacity; opening {accounts_[0]['name']} anyway.")
    return accounts_[0]


def project_dir(session: Path, cfg: dict) -> Path:
    project = (sessions.read_json(session / "session.json", {}).get("project") or {})
    _, configured = cfgmod.resolve_project(cfg, project.get("name"))
    for candidate in (project.get("path"), configured):
        if candidate and Path(candidate).is_dir():
            return Path(candidate)
    raise FileNotFoundError(f"No checkout found for project {project.get('name')!r}")


def run(session: Path, cfg: dict, pause: bool = False) -> int:
    try:
        if sessions.status(session).get("state") != "done":
            raise RuntimeError(f"{session.name} has no finished transcript; run: afkmode talk process {session.name}")
        cwd = project_dir(session, cfg)
        args = command(cfg, session.name, session, cwd)
        exe = shutil.which(args[0])
        if not exe:
            raise FileNotFoundError(f"{args[0]} is not on PATH (talk.review.command)")
        args[0] = exe
        pool = accounts(cfg)
        account = pool[0]
        if len(pool) > 1:
            print(f"Review of {session.name}: checking accounts...")
            model = (cfg.get("review") or {}).get("model")
            account = choose(pool, lambda acc: probe(exe, acc, model, cwd))
        print(f"Opening the review ({account['name']}) in {cwd}")
        code = subprocess.run(args, cwd=cwd, env=account_env(account)).returncode
    except Exception:
        traceback.print_exc()
        code = 1
    if code and pause:
        input(f"\nThe review ended with an error. Reopen it with: afkmode talk review {session.name}\n"
              "Press Enter to close.")
    return code
