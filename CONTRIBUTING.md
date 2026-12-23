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
3. Run the few tests (see "Testing") with `python -m pytest tools -q`, `python tools/run_component_tests.py` (needs [uv](https://docs.astral.sh/uv/)) and `queue\tools\queue\Test-AgentQueue.ps1`.

## Queue tasks

afkmode runs its own task queue: `[agent-task]` issues in this repository become commits on `main`. The settings are in [`.afkmode/config.yml`](.afkmode/config.yml) and the launchers in `tools/queue/` (see [queue/README.md](queue/README.md)). Its gates mirror CI: the privacy scan and tool tests on every change, component tests unless only the engine or docs changed, and the engine's checks when `queue/` changed.

## Testing

The repo keeps almost no tests, on purpose: they cost more to maintain than they caught, and agents treat every test as an invitation to add more. Check a change by running it.

Tests are accepted for two domains only: **privacy** (private data leaving your machine or becoming public) and **security** (a leaked credential, or someone other than you steering an agent or running code). Even there, a test must guard a protection that would fail silently, against harm that is hard to undo, and run offline in seconds without depending on timing. [AGENTS.md](AGENTS.md) has the full rule.

The tests that meet this bar:

- `tools/test_privacy_scan.py`: the privacy scanner still flags a secret, a personal path, an email and a private word.
- `queue/tools/queue/Test-AgentQueue.ps1`: a stranger's issue or comment never reaches the agent, the queue's GitHub token never reaches an agent, a gate or a background job, and a task cannot publish a change to the queue's authorization settings or security code unless the owner's issue authorizes it.
- `point-and-talk/tests/test_evidence.py`: screenshots are filed only into a private repository.
- `triage-desk/tests/test_desk_guards.py`: the Triage Desk serves no file outside the set's frames or the desk's folder, a set cannot point outside its folder, and another origin or host cannot read or write through it.
- `point-and-talk/tests/test_bundle_import.py`: a tester's web recorder bundle cannot name files outside its own layout, and FFmpeg never guesses its media format.
- `point-and-talk/tests/test_companion_intake.py`: a companion application's manifest cannot make the recorder take files from outside its own folder (through `..`, an absolute path or a link), files that fail their hash, or more than the cap; a participant cannot stop or pause a recording unless the project allowed it; and the recorder never connects to a routable address.

## Privacy

- Commit with a GitHub noreply email (`<id>+<username>@users.noreply.github.com`). The commit hook and CI reject other author or committer emails.
- Keep personal settings (names, accounts, paths, private word lists) in your own profile file, never in the repo. See [the architecture](docs/architecture.md#configuration).
- Use generic examples such as `my-game` and `example-project`.
- `tools/privacy_scan.py` checks for secrets, absolute personal paths and emails. A line containing `privacy-scan: allow` is skipped; use that sparingly.

## Platform and languages

Windows first. Queue code is PowerShell 7. Tools and components are Python 3.10+.
