# afkmode architecture

afkmode is a set of separately installable tools that let coding agents keep working while you are away from the keyboard: a GitHub-issue agent queue, session hooks for Claude Code and Codex, a changed-code check runner, Point and Talk recording and review, and engine packs. This page is the contract every component follows.

## Components

| Folder | Distribution | Python package | What it is |
|---|---|---|---|
| `core/` | `afkmode-core` | `afkmode_core` | Config resolver, project registry, plugin loading, platform helpers, the `afkmode` command and its subcommand discovery. Depends only on PyYAML. |
| `check/` | `afkmode-check` | `afkmode_check` | Check runner: session snapshot and diff, finding schema, debt, cache. `afkmode check ...` |
| `hooks/` | `afkmode-hooks` | `afkmode_hooks` | One dispatcher for Claude Code and Codex hook events, session state, block-once loop control, permission recovery, `afkmode hooks install`. |
| `point-and-talk/` | `afkmode-point-and-talk` | `afkmode_talk` | Point and Talk: record the screen while you point and talk, transcribe, extract frames, turn the session into findings. Command `afkmode talk`. Its `web/` folder is a browser recorder for playtests of web games (no install for testers), imported with `afkmode talk import-bundle`. Its `deck/` folder records Godot games played on a Steam Deck (`afkmode talk deck`). |
| `triage-desk/` | `afkmode-triage-desk` | `afkmode_desk` | Triage Desk: one local server, a versioned contract (a project's triage set in, a decisions file out) and several desks (page UX variants) to decide items one at a time with their frames and recording. Command `afkmode desk`. Uses afkmode-point-and-talk, when installed, only to find a session's video. Its skill is `triage-desk/skills/triage-desk`. |
| `queue/` | PowerShell module folder | — | The agent queue engine (Windows PowerShell 5.1 compatible; new code also runs on PowerShell 7). Reads its settings as JSON from `afkmode config --json --section queue`. |
| `packs/godot/` | `afkmode-godot` | `afkmode_godot` | Godot checks (resource paths, parser warnings, engine version, import cache), code map and symbol index, launcher helpers. |
| `point-and-talk/skills/` | — | — | Agent skills that review Point and Talk recordings (`point-and-talk-review`) and triage the findings into issues (`point-and-talk-triage`). |
| `skills/backlog-discovery/` | — | — | An on-demand agent skill, with a read-only standard-library helper (`scan_backlog.py`), that suggests forgotten work in one project from its notes, TODO comments, agent sessions, issues and commits. It never files or queues anything by itself. The queue's night shift can run the helper too, and keeps the list on the computer. |
| `skills/start-issue/` | — | — | A skill for Claude Code and Antigravity that files an issue (or takes an existing one) and works on it in the current thread. Its helper (`attach.js`) puts that thread on the issue's card through the dashboard's `attach` action. `wait.js` waits for queue issues and keeps the card in Working meanwhile. |
| `examples/` | — | — | A sample profile, project config and plugin. |

Rules:

- Every Python component depends on `afkmode-core` and nothing else from afkmode. A feature that needs another tool checks whether it is installed (`afkmode_core.plugins.tool_available("check")`) and degrades without it.
- Each component has its own `pyproject.toml`, and CI installs it in an environment with only `core` and that component (and runs its tests, if it has any).
- One version for the whole repo (`VERSION` at the root). Each component declares the `afkmode-core` range it supports.
- Nothing personal or project-specific in this repo: no people, accounts, emails, machine paths, repository names, or game rules. Those come from configuration.

## Configuration

YAML for every file a person edits. Layers, later wins (mappings merge recursively; lists and scalars replace):

1. **Tool defaults**, shipped inside each component (`<package>/defaults.yml`, registered through the `afkmode.defaults` entry point group).
2. **User profile**: the file named by `AFKMODE_PROFILE`, or `profile.yml` in the per-user config folder (`%APPDATA%\afkmode` on Windows, `$XDG_CONFIG_HOME/afkmode` or `~/.config/afkmode` elsewhere). Holds `projects` (name to path), hotkeys, agent account profiles in fallback order, the repair destination, an optional engine pin override and the privacy denylist.
3. **Project config**: `.afkmode/config.yml`, committed in the project.
4. **Machine overrides**, never committed: `machine.yml` in the per-user config folder, then `.afkmode/local.yml` in the project (gitignored).

`afkmode config [--project NAME|PATH] [--section NAME] [--json]` prints the merged result. Each tool reads only its own top-level section (`check`, `hooks`, `talk`, `queue`, `godot`, ...); a missing section is not an error. Relative paths in project config resolve against the project root. `~` and `${ENV}` expand.

### Project registry

`projects:` in the profile, or in the per-user `machine.yml` (checkout paths are usually machine-specific; machine entries win), maps names to checkout paths. A command finds its project from `--project`, then `AFKMODE_PROJECT`, then the git work tree that contains the current folder (matched against the registry, or used as an unregistered project if it has `.afkmode/config.yml`).

### Plugins

`plugins:` in a project config lists entry points as `path/to/file.py:callable` (relative to the project root) or `module:callable`. `afkmode_core.plugins.load(project, group)` imports them; a plugin receives the resolved config and returns the extension it provides (a check, a QA hook, ...).

**Point and Talk (`talk` group).** A talk plugin is a callable that receives the resolved config and returns an object (or a dict) with any of three optional hooks, each taking a `context` dict (`session_id`, `session_dir`, `project`, `project_root`, `config`, `started_at_unix`, and `ended_at_unix` and `active_intervals_unix` at the end): `session_start(context) -> dict` adds metadata to `session.json` (build, scene, save slot, seed); `collect_events(context) -> iterable of dict` supplies timestamped game events; `session_end(context) -> list of paths` collects artifacts into the session folder. The recorder stores the session's start and end wall-clock times; events from `talk.events.file` (JSON lines, `t` in unix seconds or ISO 8601) and from `collect_events` are filtered to that window, minus any paused intervals, and written to `events.jsonl` with `offset_s` (from the recording start) and `video_s` (on the video's timeline). `talk.review.adapter` names a project file of extra review instructions. A failing plugin never fails a recording. See [point-and-talk/README.md](../point-and-talk/README.md).

**Point and Talk companions (out of process).** An application that records its own state beside a recording takes part over a loopback socket instead of a plugin: it listens on a port named in `talk.companions.endpoints`, the recording host (`companions.py`, a small thread, only when endpoints are configured) connects and tells it each state, and at the stop takes in its manifest (`participants.py`) into `<session>/participants/<folder>/`, its context lines into `events.jsonl`, its list into `session.json` → `participants`. `afkmode talk attach` takes one in afterwards. The protocol is [point-and-talk/docs/companion-protocol.md](../point-and-talk/docs/companion-protocol.md).

## Check contract

A **check** is any command that follows this contract, declared once in project config and run by the Stop hook, by queue gates and by `afkmode check run`:

```yaml
check:
  inputs: ["**"]                    # files the checks can see (fnmatch; "*" also matches "/")
  exclude: [".git/**", ".agent-scratch/**"]
  content: ["*.py", "*.gd"]         # files whose text is captured (changed lines, renames, debt)
  timeout_seconds: 120
  fail_fast: false                  # skip later checks once one blocks (ignored with --full)
  checks:
    - name: godot-resources
      command: [afkmode-godot, review, --rules, resources]
      paths: ["**/*.gd", "**/*.tscn", "**/*.tres"]   # optional: run only when these change
      timeout_seconds: 120
      debt: true                    # default: also evaluate the baseline (below)
      cache: false                  # default: reuse results while snapshot contents are unchanged
```

**Runner.** `afkmode check snapshot --session ID` stores the work tree (staged, unstaged and untracked files included, within `inputs`/`exclude`) in the state folder, per project and session; an existing snapshot is kept. `afkmode check run` compares the work tree with `--session ID`, `--base REF` (a commit) or nothing (`--full`), derives the changed paths, changed line ranges and unique renames, and runs each check whose `paths` match. Content files (`content` globs) are captured as text; other files by hash or Git identity.

**Input.** The runner writes a JSON file and passes its path in `AFKMODE_CHECK_INPUT`:

```json
{"schema": "afkmode.check-input/1", "check": "godot-resources", "role": "current",
 "project_root": "...", "tree": "...", "base": "<commit or null>", "snapshot": "<session or null>",
 "full": false, "files": ["a.gd", "scenes/b.tscn"],
 "changed": [{"path": "a.gd", "status": "M", "lines": [[10, 14]], "old_path": null}]}
```

- `project_root` is the real checkout, where the project's config lives; the command runs there. `tree` is the folder holding the files to analyze: the checkout for `role: "current"`, a materialized baseline for `role: "baseline"`. Read files through `tree`, load configuration through `project_root`.
- `files` lists every in-scope file of that tree (existence checks need only this).
- `changed[].status` is `A`, `M`, `D` or `R` (renamed, with `old_path`); `lines` are inclusive 1-based ranges of new or edited lines, `[]` for deleted files and `null` when not captured (non-content files, `--full`). With `full: true` every file is listed as `M` with `lines: null`.

**Output.** JSON on stdout:

```json
{"schema": "afkmode.findings/1", "check": "godot-resources", "status": "passed|blocked|error",
 "findings": [{"path": "a.gd", "line": 12, "rule": "missing-resource", "severity": "error|warning",
               "subject": "x.tscn", "message": "...", "fix": "..."}]}
```

Severity `error` blocks; `warning` is reported only. (`advisory` is accepted as an alias of `warning`.) Exit codes: `0` passed, `1` blocked, `2` setup or checker failure (JSON `status: "error"` with `kind` and `message`). The runner treats any other code, or unparsable output, as `2`.

**Debt.** For a check with `debt: true` and findings on the current tree, the runner invokes the same command a second time with `role: "baseline"`, `changed: []`, and `tree` pointing at a folder materialized from the baseline (content files with their text, every other file as an empty placeholder), then removes the folder. A current finding is debt, and does not block, when the baseline had a finding with the same path (following unique renames), rule and subject; matches on unchanged lines are consumed first, and occurrence counts are preserved, so a new occurrence of an old problem is still reported. A provider therefore has no baseline logic: it reports what is wrong in `tree`, and may use `changed` to narrow a report to new or edited lines. A check that already filters by `changed` (an engine run, say) sets `debt: false` and is not run on the baseline. A provider must treat `role: "baseline"` like any run on a tree: it cannot assume non-content files have bytes.

**Cache.** With `cache: true`, a provider result is stored under a key of the tool version, the check definition, the role, the snapshot (file digests; in `--base` mode non-content files are keyed by existence only) and the changed list. Enable it only for checks that depend on paths and content files.

`afkmode check run --json` prints one aggregate object in the same schema with `check: "all"`, `status` `passed|blocked|error|skipped` (`skipped`: nothing to check), `checks` (name, status, seconds, cached, reason), `findings` (each with its `check`), `debt`, `changed_paths`, and for errors `kind` and `message`. Its exit code is `0` passed or skipped, `1` blocked, `2` error. `afkmode check run --session ID` also stores the report as `latest.json` in the session's state folder.

## Hooks

`afkmode hook <event>` reads the client's JSON payload on stdin, detects the client (Claude Code or Codex) and answers in that client's format. Handlers:

- `SessionStart`: capture a snapshot of the work tree for the session.
- `Stop`: run the project's checks against the session snapshot. The first time it finds blocking problems it blocks once for a repair pass; after that it only reports what is still wrong, so it never loops.
- `PermissionRequest`: permission recovery (decline the first consecutive shell permission requests with a nudge toward a simpler command).

Unattended runs (queue workers) opt out through environment variables listed in `hooks.opt_out_env` in config. `afkmode hooks install [--client claude|codex|all]` merges the entries into `.claude/settings.json` and `.codex/hooks.json` without disturbing other entries, and is idempotent.

## Queue

The queue engine is a PowerShell module folder (`queue/`, Windows PowerShell 5.1 compatible; new code also runs on PowerShell 7). It finds its settings by running `afkmode config --json --section queue --project <root>` once per process, merges them over its own `queue.defaults.psd1` with the rule afkmode uses (mappings merge key by key, lists and scalars replace, a null never overrides). A launcher writes the resolved settings to one file per watcher run, deleted when it exits, and passes it to the watcher's processes for that project root only; any other process resolves in memory and persists nothing. Keys keep their PascalCase under `queue:` (`Project`, `Accounts`, `Gates`, `Repair`, `Engine`, ...); `queue/README.md` lists them and `examples/queue-project/.afkmode/config.yml` is a complete project. Without the `afkmode` command the engine stops rather than guess.

It finds itself through configuration, never through a sibling folder: `queue.Engine.Checkout` (machine layer) is this machine's clone of the engine repository and each start runs the latest `origin/main` of it, fetched at launch (`queue.Engine.Pin`, a full sha in the profile, is a troubleshooting override). `Launch-AgentQueue.ps1` copies that commit with `git archive` into the project's `.agent-run/engine/<sha>`, so editing the checkout never changes a running watcher. Self-repair issues for engine faults go to `queue.Repair.EngineRepository` from the profile, never to this repository by default, carry no automatic-pickup label, and by default only structured fields (a signature, a failure class, an engine file and commit): the evidence stays on the machine. Only trusted authors' issues are admitted.

**Project checks run as queue gates, including on fast-forwards.** A `queue.Gates` entry with `Kind: check` makes the engine run `afkmode check` for the task: it takes `afkmode check snapshot --session queue-<issue>-<base>` in the task worktree before the worker starts, then runs `afkmode check run --session ...` (or `--base <commit>` when no snapshot exists, or once the worktree holds a merge with upstream) on every completion that can be published, whatever `run_tests` says, and `afkmode check run --base <upstream>` at publication, including on a plain fast-forward of the task's commits (verified before the publication lease is taken). The gates it `Requires` (an asset import, say) run first. Only what the task changed can block; findings that existed at the baseline are debt. The engine builds the command itself and its launch guard approves exactly that shape; the program is a host `afkmode.exe`/`afkmode.ps1` outside the worktree and the host checkout, started with `AFKMODE_IGNORE_PROJECT_LOCAL=1` (the git-ignored project layer never applies) in a folder outside the worktree; before any check starts the engine lists, from git, what the task changed and parks it for the owner (`policy-changed`) when that touches `.afkmode/`, the gate's `ProtectedPaths` or the folders of the programs the base check configuration runs; check processes also get `PYTHONDONTWRITEBYTECODE` and a host-only `PYTHONPYCACHEPREFIX`. A pass is reused for the same tree, baseline (mode, session, commit), afkmode version and resolved configuration, and the check may send a worker back at most the stricter of `MaxAttempts` and `MaxFixRounds` times (completion and publication share it); an exit code 2 is an infrastructure failure. Details: `queue/README.md`, "Project checks".

## Platform

Windows first. Platform-specific code (screen capture, hotkeys, overlay, notifications, process-tree cleanup, per-user folders) sits behind small interfaces in `afkmode_core.platform` and per-tool backends. Use `afkmode_core.paths` for per-user folders; never hard-code drive letters or `%LOCALAPPDATA%`.

## Privacy

CI runs a secret scan and an absolute-path scan (`tools/privacy_scan.py`) on every pull request. The pre-commit hook (`tools/hooks/pre-commit`) runs the same scan plus the private denylist from the user profile (`privacy.denylist`), so the denylist itself is never published.
