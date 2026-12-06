# afkmode architecture

afkmode is a set of separately installable tools that let coding agents keep working while you are away from the keyboard: a GitHub-issue agent queue, session hooks for Claude Code and Codex, a changed-code check runner, narrated QA recording and review, and engine packs. This page is the contract every component follows.

## Components

| Folder | Distribution | Python package | What it is |
|---|---|---|---|
| `core/` | `afkmode-core` | `afkmode_core` | Config resolver, project registry, plugin loading, platform helpers, the `afkmode` command and its subcommand discovery. Depends only on PyYAML. |
| `check/` | `afkmode-check` | `afkmode_check` | Check runner: session snapshot and diff, finding schema, debt, cache. `afkmode check ...` |
| `hooks/` | `afkmode-hooks` | `afkmode_hooks` | One dispatcher for Claude Code and Codex hook events, session state, block-once loop control, permission recovery, `afkmode hooks install`. |
| `qa/` | `afkmode-qa` | `afkmode_qa` | Narrated QA: recorder, transcriber, evidence, review procedure. |
| `queue/` | PowerShell module folder | — | The agent queue engine (PowerShell 7). Reads its settings as JSON from `afkmode config --json`. |
| `packs/godot/` | `afkmode-godot` | `afkmode_godot` | Godot checks (resource paths, parser warnings, engine version, import cache), launcher helpers. |
| `skills/` | — | — | Generic agent procedures that projects adopt through thin adapters. |
| `examples/` | — | — | A sample profile, project config and plugin. |

Rules:

- Every Python component depends on `afkmode-core` and nothing else from afkmode. A feature that needs another tool checks whether it is installed (`afkmode_core.plugins.tool_available("check")`) and degrades without it.
- Each component has its own `pyproject.toml`, tests under `<component>/tests/`, and CI runs those tests in an environment with only `core` and that component installed.
- One version for the whole repo (`VERSION` at the root). Each component declares the `afkmode-core` range it supports.
- Nothing personal or project-specific in this repo: no people, accounts, emails, machine paths, repository names, or game rules. Those come from configuration.

## Configuration

YAML for every file a person edits. Layers, later wins (mappings merge recursively; lists and scalars replace):

1. **Tool defaults**, shipped inside each component (`<package>/defaults.yml`, registered through the `afkmode.defaults` entry point group).
2. **User profile**: the file named by `AFKMODE_PROFILE`, or `profile.yml` in the per-user config folder (`%APPDATA%\afkmode` on Windows, `$XDG_CONFIG_HOME/afkmode` or `~/.config/afkmode` elsewhere). Holds `projects` (name to path), hotkeys, agent account profiles in fallback order, the repair destination, the pinned engine commit and the privacy denylist.
3. **Project config**: `.afkmode/config.yml`, committed in the project.
4. **Machine overrides**, never committed: `machine.yml` in the per-user config folder, then `.afkmode/local.yml` in the project (gitignored).

`afkmode config [--project NAME|PATH] [--section NAME] [--json]` prints the merged result. Each tool reads only its own top-level section (`check`, `hooks`, `qa`, `queue`, `godot`, ...); a missing section is not an error. Relative paths in project config resolve against the project root. `~` and `${ENV}` expand.

### Project registry

`projects:` in the profile, or in the per-user `machine.yml` (checkout paths are usually machine-specific; machine entries win), maps names to checkout paths. A command finds its project from `--project`, then `AFKMODE_PROJECT`, then the git work tree that contains the current folder (matched against the registry, or used as an unregistered project if it has `.afkmode/config.yml`).

### Plugins

`plugins:` in a project config lists entry points as `path/to/file.py:callable` (relative to the project root) or `module:callable`. `afkmode_core.plugins.load(project, group)` imports them; a plugin receives the resolved config and returns the extension it provides (a check, a QA hook, ...).

## Check contract

A **check** is any command that follows this contract, declared once in project config and run by the Stop hook, by queue gates and by `afkmode check run`:

```yaml
checks:
  - name: godot-resources
    command: [afkmode-godot, review, --rules, resources]
    paths: ["**/*.gd", "**/*.tscn", "**/*.tres"]   # optional: run only when these change
    timeout_seconds: 120
```

Input: the runner writes a JSON file and passes its path in `AFKMODE_CHECK_INPUT`:

```json
{"schema": "afkmode.check-input/1", "project_root": "...", "base": "<commit or null>",
 "snapshot": "<id or null>", "changed": [{"path": "a.gd", "status": "M", "lines": [[10, 14]], "old_path": null}]}
```

Output: JSON on stdout:

```json
{"schema": "afkmode.findings/1", "check": "godot-resources", "status": "passed|blocked|error",
 "findings": [{"path": "a.gd", "line": 12, "rule": "missing-resource", "severity": "error|warning",
               "subject": "res://x.tscn", "message": "...", "fix": "..."}]}
```

Exit codes: `0` passed, `1` blocked (at least one blocking finding), `2` setup or checker failure. The runner treats any other code, or unparsable output, as `2`.

Debt: findings that already existed at the base (matched by path, rule and subject, following renames) are reported as debt and do not block. Results are cached by a content key of the check's command, config and inputs.

## Hooks

`afkmode hook <event>` reads the client's JSON payload on stdin, detects the client (Claude Code or Codex) and answers in that client's format. Handlers:

- `SessionStart`: capture a snapshot of the work tree for the session.
- `Stop`: run the project's checks against the session snapshot. The first time it finds blocking problems it blocks once for a repair pass; after that it only reports what is still wrong, so it never loops.
- `PermissionRequest`: permission recovery (decline the first consecutive shell permission requests with a nudge toward a simpler command).

Unattended runs (queue workers) opt out through environment variables listed in `hooks.opt_out_env` in config. `afkmode hooks install [--client claude|codex|all]` merges the entries into `.claude/settings.json` and `.codex/hooks.json` without disturbing other entries, and is idempotent.

## Queue

The queue engine is a PowerShell 7 module folder. It finds its settings by running `afkmode config --json --section queue` for the project; the `queue` section mirrors the engine's settings keys. It finds itself through the profile (`queue.engine`), never through a sibling folder. Self-repair issues go to `queue.repair.repository` from the profile, never to this repository by default. Only trusted authors' issues are admitted.

Project checks also run as queue gates (`queue.gates` entries of `kind: check`), including on fast-forward publications.

## Platform

Windows first. Platform-specific code (screen capture, hotkeys, overlay, notifications, process-tree cleanup, per-user folders) sits behind small interfaces in `afkmode_core.platform` and per-tool backends. Use `afkmode_core.paths` for per-user folders; never hard-code drive letters or `%LOCALAPPDATA%`.

## Privacy

CI runs a secret scan and an absolute-path scan (`tools/privacy_scan.py`) on every pull request. The pre-commit hook (`tools/hooks/pre-commit`) runs the same scan plus the private denylist from the user profile (`privacy.denylist`), so the denylist itself is never published.
