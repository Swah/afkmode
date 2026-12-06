# afkmode-hooks

One hook dispatcher for Claude Code and Codex: session snapshot, a Stop check that blocks once per turn and then only reports, permission recovery, and an installer that registers it all without disturbing other hooks. Depends only on `afkmode-core`. It runs commands; it does not import `afkmode-check`.

```
afkmode hook <Event> [--client claude|codex]        # reads the client payload on stdin
afkmode-hook <Event> [--client claude|codex]        # standalone console script, same behaviour
afkmode hooks install   [--client claude|codex|all] [--project NAME|PATH] [--dry-run] [--all-events]
afkmode hooks uninstall [--client ...] [--project ...] [--dry-run]
afkmode hooks status    [--client ...] [--project ...] [--json]
```

Events: `SessionStart`, `Stop`, `PermissionRequest`, `PermissionDenied`, `PostToolUse` (the last two only feed permission recovery).

The client is auto-detected when `--client` is omitted (Codex payloads carry `turn_id`; `CLAUDE_PROJECT_DIR`/`CLAUDECODE` mean Claude Code), but the installer always writes `--client` explicitly. The project comes from `CLAUDE_PROJECT_DIR`, the payload `cwd`, or the git work tree (through the afkmode project registry); a folder that is neither registered nor has `.afkmode/config.yml` is left alone.

A hook never crashes the session: any unexpected error becomes a non-blocking `systemMessage` and exit code 0. Answers are `{}` (nothing to say), `{"systemMessage": ...}` (report), or `{"decision": "block", "reason": ...}` (Stop only), which both clients understand.

## Configuration

Section `hooks` (defaults in `afkmode_hooks/defaults.yml`):

```yaml
hooks:
  opt_out_env: []          # if any listed env var is set to a non-empty value other than "0", every handler does nothing
  session_start:
    commands: []           # e.g. [["afkmode","check","snapshot","--session","{session_id}"]]
    timeout_seconds: 45
  stop:
    commands: []           # each follows the afkmode finding contract
    timeout_seconds: 300
    block_once: true
  permission_recovery:
    enabled: false
    declines: 2
    tools: [Bash, PowerShell]
```

Placeholders in command arguments: `{session_id}`, `{project_root}`, `{client}`, `{transcript_path}`. Commands run with the project root as working directory and stdin closed. `timeout_seconds` is the budget for all commands of that event; a command that exceeds it is killed with its process tree. Commands also see `AFKMODE_CLIENT`, `AFKMODE_HOOK_EVENT` and `AFKMODE_SESSION_ID`.

## Handlers

**SessionStart** runs the `session_start` commands (for example a snapshot). It never blocks; a failing command is reported as a message.

**Stop** runs the `stop` commands and reads `afkmode.findings/1` JSON from stdout (exit `0` passed, `1` blocked, anything else or unparsable output is a checker failure).

- Blocking findings: each turn that ends with them may block once, answering `decision: block` with a repair message (`path:line [rule] message Fix: ...`, at most 8 findings plus up to 4 advisories). The continuation after a block only reports what is still wrong, as a non-blocking message, so it never loops. The continuation is recognised by `stop_hook_active`, or, for a client without that field, by the same `turn_id` or an identical finding set (path, rule, subject) already blocked with no clean or changed result in between. A later turn with a new or changed set blocks again once; a clean result resets the guard. State is only that guard (finding-set hash and turn id of the last block, keyed by client and session id). With `block_once: false` it blocks every time unless `stop_hook_active` is set.
- Only advisory (warning) findings: a non-blocking message. Findings marked `"debt": true` are ignored.
- Clean: silent `{}`.
- Checker failure (exit 2, other exit codes, bad JSON, timeout, cannot start): non-blocking message; it never blocks by itself.


**Permission recovery** (`permission_recovery.enabled`) declines the first `declines` consecutive permission requests for the listed tools with a nudge toward a simpler command, once each; a repeated command, the next request in a row, or more than three times `declines` per ten-minute window prompts normally. A successful tool call (`PostToolUse`) resets the consecutive count. In Claude Code auto mode, a `Classifier unavailable` denial gets one retry signal per window. It only declines; it never approves anything. State is counters and command hashes in the afkmode state folder.

## Installing the hooks into a project

```
afkmode hooks install --project <path>      # writes .claude/settings.json and .codex/hooks.json entries
```

Only events with configured work are installed (`stop.commands`, `session_start.commands`, and permission recovery when enabled) unless `--all-events`. Install is idempotent, replaces older entries it wrote itself (recognised by their `afkmode hook` command), removes its own entries for events that are no longer configured, and leaves every other entry and key alone. `uninstall` removes only its own entries. Commands are the bare `afkmode` command, so nothing machine-specific is written. Restart the session after changes; Codex asks you to trust changed hooks in `/hooks`.

Claude Code entry (`.claude/settings.json`):

```json
{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "afkmode", "args": ["hook", "Stop", "--client", "claude"], "timeout": 330}]}]}}
```

Codex entry (`.codex/hooks.json`):

```json
{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "afkmode hook Stop --client codex", "timeout": 330}]}]}}
```

Permission recovery adds `PermissionRequest` (and for Claude Code `PermissionDenied`) with a `matcher` of the configured tools, and `PostToolUse` with the tools plus `Read|Glob|Grep`.

## Tests

```
pip install -e ../core -e . pytest
python -m pytest tests -q
```

Tests use small fake checker scripts; `afkmode-check` is never required.
