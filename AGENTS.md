# Agent instructions

Follow [CONTRIBUTING.md](CONTRIBUTING.md). In particular:

## Commits: straight to `main`

When asked to commit or push, commit on `main` and push `main`. Do not create a branch or open a pull request unless asked. `main` has no branch protection; `ci` runs on every push.

## Git history: never rewrite it

Never modify existing commits, pushed or not, and never propose it: no rebase (`git pull --rebase` included), `commit --amend`, squash, `reset` that drops commits, or force push.

- When local `main` is behind `origin/main`, merge it (`git pull --no-rebase`), then push.
- To undo a commit, add a new one with `git revert`.

## Tests: never, except for privacy and security

Tests here have cost far more to maintain than they caught, and every test invites the next agent to add more. Never add a test, test file, fixture or stub, or extend an existing test, unless it guards one of these two domains:

- **Privacy:** private data leaving the owner's machine or becoming public, such as personal paths, emails, private words, screenshots or recordings.
- **Security:** a credential (token, key, password) reaching something that should not have it, or someone other than the owner steering an agent or running code on this machine (a stranger's issue or comment, a file a worker planted).

Nothing else qualifies: not a feature, a bug fix, a regression, a refactor, performance, settings or wording. Even within those two domains, add a test only when all three hold:

1. The protection would fail silently: the feature keeps working while the protection is gone.
2. The harm would be hard to undo: once data is public or a credential has leaked, deleting it does not take it back.
3. It is one small test that runs offline in seconds and never depends on timing.

When you add one, say in your report which domain it guards and how it meets all three. When unsure, do not add it: describe the risk in your report instead.

- Check a change by running the real thing (the command, the app, a dry run) and say in your report what you ran and what you saw.
- A missing test is never a bug, a missed requirement or a reason to send work back.
- When a change makes a test obsolete, delete it. When a test fails for a reason unrelated to what it guards (timing, a slow machine, wording), say so in your report instead of building more test code around it.
