# Agent instructions

Follow [CONTRIBUTING.md](CONTRIBUTING.md). In particular:

## First principle: autonomy and development speed

afkmode exists to take the owner out of the development loop. Its primary purpose is to help agents deliver useful, complete work as quickly and independently as possible. Prefer a system that keeps working without supervision over one that asks the owner to coordinate routine details.

- **Act by default.** Within the authorized project and task, make reasonable decisions, resolve ambiguity using available context, fix blockers, and finish the work. Do not ask for approval of ordinary implementation choices, reversible repository changes, or actions already authorized by the owner. Record consequential assumptions and decisions in the completion report rather than interrupting the work.
- **Keep moving.** If an approach fails, try a proportionate alternative. Reuse existing tools, preserve useful partial work, and continue independent work where possible. Prefer automatic recovery, retries, coordination and actionable diagnostics over manual steps, repeated confirmation or waiting for the owner.
- **Design for autonomy.** When changing the queue, hooks, tooling or policies, favor broad standing authorization within a project over per-task or per-branch approval. Give agents room to solve problems throughout their repository. Coordinate actual conflicting operations rather than prohibiting categories of work merely because they might conflict. Keep defaults simple and avoid speculative restrictions, unnecessary tests, or extra review stages that slow delivery without a concrete benefit.
- **Keep protections proportionate.** A small protection is worthwhile when it addresses a concrete failure mode with meaningful consequences, especially loss of work, privacy, credentials or interference with another active task. Prefer a transparent, automatic mechanism that keeps work moving. Ordinary recoverable mistakes are part of development; use Git history and recovery rather than treating every possible mistake as a reason to stop. Follow the existing project and permission boundaries, but do not invent additional ones.
- **Involve the owner only when it matters.** Use existing authorization, including approved budgets and scope, without asking again. Seek a decision when a consequential choice genuinely exceeds that authorization or cannot reasonably be resolved or recovered by the agent. Explain the specific consequence and recommended next step, not generic risk. Do not let a blocked decision stop unrelated work.
- **Ask at the end.** Don't stop mid-task to ask. Finish everything that doesn't depend on the answer, pick the reversible option where there is one, and ask all open questions together at the end. Stop right away only if the next step is irreversible, costly, or would waste the rest of the work.

When choosing between reasonable designs, favor the one that completes more useful work unattended with fewer manual steps. This is the project's guiding principle, including when authoring tasks and reviewing agent work.

## Commits: straight to `main`

**One closing question.** When the work is done and checked, say in a few lines what changed, then ask once whether to publish it. A yes covers commit, push to `main`, merge and closing the issue, so don't ask again for any of them. If the request already said to commit, don't ask. Never include review screenshots, videos or another thread's changes. Commit on `main` and push `main`. Do not create a branch or open a pull request unless asked. The ruleset on `main` (pull request, review, passing checks) applies to other contributors. The owner may push to `main` at any time: their account bypasses it by design, so GitHub's "Bypassed rule violations" or "required status checks are expected" message on their push is normal. Don't stop, ask or open a pull request because of it. `ci` runs on every push; if it fails, fix it in a new commit.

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
