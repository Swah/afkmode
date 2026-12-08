# Agent instructions

Follow [CONTRIBUTING.md](CONTRIBUTING.md). In particular:

## Commits: straight to `main`

When asked to commit or push, commit on `main` and push `main`. Do not create a branch or open a pull request unless asked. `main` has no branch protection; `ci` runs on every push.

## Tests: keep them few

Tests are a long-term maintenance cost; an accumulation of narrow tests makes the code harder to change. Add as few as the risk warrants:

- Default to no new test for a trivial or mechanical change.
- Add a test only for a consequential behavior, a real bug that could recur, privacy, security or publication integrity: one representative test of observable behavior per risk, not one per helper, branch or wording.
- Do not test private helpers, log text, exact wording or combinations of inputs unless a real bug or boundary requires it.
- Prefer extending an existing test over adding a new one, and remove tests a change makes obsolete or redundant.
- Say in your report which tests you added and why each is worth keeping.
