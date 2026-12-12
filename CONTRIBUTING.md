# Contributing

Thanks for helping. A few ground rules keep the repo clean and safe to publish.

## Workflow

- Maintainers commit and push straight to `main`; the `ci` check runs on every push.
- Other contributors open a pull request into `main`; the `ci` check must pass before merging.
- Never rewrite Git history, pushed or not: no rebase (`git pull --rebase` included), `commit --amend`, squash, `reset` that drops commits, or force push. When `main` is behind `origin/main`, merge it (`git pull --no-rebase`), then push. Undo a commit with `git revert`.
- Contributions are licensed under the Apache License 2.0, as described in section 5 of [LICENSE](LICENSE). There is no CLA.

## Set up

1. Clone the repo.
2. Run `python tools/install_hooks.py` once. It points `core.hooksPath` at `tools/hooks` so the pre-commit privacy hook runs on every commit.
3. Run the tests with `python -m pytest tools -q`, and each component's tests with `python tools/run_component_tests.py` (needs [uv](https://docs.astral.sh/uv/)).

## Queue tasks

afkmode runs its own task queue: `[agent-task]` issues in this repository become commits on `main`. The settings are in [`.afkmode/config.yml`](.afkmode/config.yml) and the launchers in `tools/queue/` (see [queue/README.md](queue/README.md)). Its gates mirror CI: the privacy scan and tool tests on every change, component tests unless only the engine or docs changed, and the engine's own suites when `queue/` changed.

## Testing

Every test has a lifetime maintenance cost. Prefer one representative test of observable behavior per meaningful risk. Test semantics in the component that owns them and use consumer tests for integration risks.

Keep focused regressions for consequential bugs, privacy, security, and publication integrity. Test private helpers, logs, exact wording, or combinations only when a real bug or boundary warrants it. Remove obsolete or redundant tests as you make changes. Trivial changes do not need new tests by default.

## Privacy

- Commit with a GitHub noreply email (`<id>+<username>@users.noreply.github.com`). CI rejects other author or committer emails.
- Keep personal settings (names, accounts, paths, private word lists) in your own profile file, never in the repo. See [the architecture](docs/architecture.md#configuration).
- Use generic examples such as `my-game` and `example-project`.
- `tools/privacy_scan.py` checks for secrets, absolute personal paths and emails. A line containing `privacy-scan: allow` is skipped; use that sparingly.

## Platform and languages

Windows first. Queue code is PowerShell 7. Tools and components are Python 3.10+.
