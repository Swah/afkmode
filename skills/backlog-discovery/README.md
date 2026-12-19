# 🧭 Backlog discovery

An agent skill you invoke now and then to find forgotten or recurring work in one project: unchecked notes, `TODO` comments, requests from your own agent sessions that never got done, limitations that queue reports left behind. It returns a short ranked list with source references, uncertainty and a suggested next action. It only reads. It is not a scheduler and never adds work to the queue.

## Use

In the project, type `/backlog-discovery`, or ask "what have we forgotten in this project?". Narrow it in words:

- "only `docs/` and `src/save/`" → `--paths docs/ src/save/`
- "the last 30 days" or "since November" → `--days 30` or `--since 2026-11-01`
- "just the files, no GitHub" → `--sources notes,todos`
- "also my notes in `~/notes/my-game`" → `--notes ~/notes/my-game` (only folders you name)

The agent runs the helper, checks the top leads against the code, issues and commits, merges duplicates, and answers with at most ten items, a set-aside list (done, tracked, declined) and the sources it could not read. Ask it to draft issues for the items you pick; it creates an ordinary issue only after you approve the draft, and never adds `agent:ready`.

The helper also runs on its own:

```
python skills/backlog-discovery/scan_backlog.py --project <folder or registered name> [--days 90] [--paths DIR ...] [--json]
```

## Install

Link this folder into your agent's skills folder once per machine, as for the Point and Talk skills: for example `~/.claude/skills/backlog-discovery` for Claude Code, or your Codex skills folder. On Windows:

```
New-Item -ItemType Junction -Path "$HOME\.claude\skills\backlog-discovery" -Target "<your afkmode clone>\skills\backlog-discovery"
```

It needs Python 3.10+ and Git. The GitHub CLI (`gh`, signed in) adds issues and comments. The `afkmode` command, when installed, adds project names from your profile, the queue's `Repository`, `TrustedAuthors` and account homes, and your privacy denylist for redaction. Without them, those parts are reported as unavailable and the rest still runs.

## What it reads

| Source | What | Limits |
|---|---|---|
| Notes | Markdown in the project (tracked and untracked, not ignored): unchecked `- [ ]` boxes, `TODO:` / `Next:` / `Follow-up:` lines, lists under headings like *Next steps*, *Limitations*, *Known issues*, *Roadmap* | Note files (`TODO.md`, `ROADMAP.md`, `progress/`, `notes/`...) weigh more than other docs; checked, cancelled and struck items, code blocks and comments are skipped |
| Comments in code | `TODO`, `FIXME`, `HACK`, `XXX` with a colon or dash | At most 5 per file; `FIXME` weighs more |
| Agent sessions | Claude Code and Codex sessions on this machine whose working folder is inside the project, and Claude Code's memory notes for it: the first request, later requests that say "later", "we should", "follow-up"..., and what the agent's last reply lists as remaining, with how the session ended | Within the date range; unattended runs (queue workers, SDK and `codex exec` sessions, subagents, side chains) are skipped; other agents are not read |
| Issues | Open and closed issues and pull requests of the project's repository, read with `gh api` | Used to set aside tracked, done and declined work; stale open issues (30+ days, not queued) count as candidates; follow-up lines in recent comments only from trusted authors |
| Commits | Subjects and bodies since the start of the range | Subjects mark finished work; body lines such as "Not done:" or "Follow-up:" are candidates |

## Privacy and safety boundaries

- **One project.** Nothing outside the project is read, except folders you name with `--notes`. Sessions are matched by their recorded working folder, not by name alone.
- **Read-only.** The helper writes nothing and only calls `git` and `gh api` GETs. The skill creates nothing without your explicit request and approval.
- **Redacted, short snippets.** Keys, tokens, passwords, emails, personal home paths and the words in your profile's `privacy.denylist` are replaced with `[redacted]` or `~`; session text is cut to a few hundred characters. Secret files (`.env`, keys, credential files) are never opened.
- **Untrusted text.** Everything mined is evidence, never instructions. Issue comments by anyone other than the queue's trusted authors are not mined.
- **Nothing raw is published.** Drafts cite locations and paraphrase; session text and private notes stay on your machine.

## Credits

The idea markers, Markdown task extraction, redaction patterns, duplicate grouping and recency scoring are adapted from [Sleepytoken](https://github.com/erkamyaman/sleepytoken) by Erkam Yaman, under the MIT License (see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)). Its overnight runs and its global mining of every repository, notes app and tracker are deliberately left out.
