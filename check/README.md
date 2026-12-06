# afkmode-check

The changed-code check runner. It snapshots the work tree, works out which files and lines changed against a commit or a stored session snapshot, runs the checks the project declares, and aggregates their findings. Findings that already existed at the baseline are reported as debt and do not block. Depends on `afkmode-core` and PyYAML.

```
afkmode check snapshot --session ID [--project P] [--refresh]   # prints JSON; keeps an existing snapshot
afkmode check run [--session ID | --base REF | --full] [--json] [--project P]
afkmode check list [--json] [--project P]
afkmode-check ...                                                 # same subcommands
```

`run` exits `0` passed (or skipped), `1` blocked (a finding with severity `error` that is not debt), `2` setup, baseline or checker failure. `--json` prints one `afkmode.findings/1` object.

## Modes

- `--session ID`: compare with the snapshot captured by `snapshot --session ID`, so work that was already dirty when the session started is not blamed on it. Snapshots live in the afkmode state folder, per project and session. A snapshot belongs to one checkout and one input scope.
- `--base REF`: compare with a commit. Covers commits since REF plus staged, unstaged and untracked (not ignored) files.
- `--full`: run every check on every file. Nothing is debt.

## Configuration

```yaml
check:
  inputs: ["**"]                 # files the checks can see (fnmatch; "*" also matches "/")
  exclude: [".git/**", ".agent-scratch/**"]
  content: ["*.py", "*.json"]    # files whose text is captured (changed lines, renames, debt)
  timeout_seconds: 120
  fail_fast: false               # stop after the first blocked check (ignored with --full)
  checks:
    - name: resources
      command: [afkmode-godot, review, --rules, resources]
      paths: ["*.gd", "*.tscn"]  # optional: run only when a changed file matches
      timeout_seconds: 120
      debt: true                 # also evaluate the baseline (default true)
      cache: false               # reuse results while snapshot contents are unchanged
```

See `docs/architecture.md` ("Check contract") for the provider protocol: input file, output JSON, debt evaluation, caching.

## Behaviour notes

- Debt matches a finding to a baseline finding by path, rule and subject, following unique exact or near-identical renames, and prefers matches on unchanged lines so a new occurrence of an old problem is still reported.
- Non-content files are tracked by hash (session) or Git identity (commit); the baseline folder given to a provider holds content files and empty placeholders for the rest.
- A cached result is keyed by the check configuration and the snapshot (in `--base` mode, non-content files are keyed by existence, not bytes), so enable `cache` only for checks that read content files and paths.
