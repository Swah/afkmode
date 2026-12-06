# Contributing

Thanks for helping. A few ground rules keep the repo clean and safe to publish.

## Workflow

- Open a pull request into `main`. `main` is protected: the `ci` check must pass before merging.
- Once there are two maintainers, a pull request needs a review from a maintainer other than its author.
- Contributions are licensed under the Apache License 2.0, as described in section 5 of [LICENSE](LICENSE). There is no CLA.

## Set up

1. Clone the repo.
2. Run `python tools/install_hooks.py` once. It points `core.hooksPath` at `tools/hooks` so the pre-commit privacy hook runs on every commit.
3. Run the tests with `python -m pytest tools -q`.

## Privacy

- Commit with a GitHub noreply email (`<id>+<username>@users.noreply.github.com`). CI rejects other author or committer emails.
- Keep personal settings (names, accounts, paths, private word lists) in your own profile file, never in the repo. See [the architecture](docs/architecture.md#configuration).
- Use generic examples such as `my-game` and `example-project`.
- `tools/privacy_scan.py` checks for secrets, absolute personal paths and emails. A line containing `privacy-scan: allow` is skipped; use that sparingly.

## Platform and languages

Windows first. Queue code is PowerShell 7. Tools and components are Python 3.10+.
