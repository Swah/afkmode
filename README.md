# afkmode

afkmode lets coding agents such as Claude Code and Codex keep working while you are away from the keyboard. You queue work as GitHub issues; afkmode runs each task in its own worktree, checks the result against your project's rules, publishes it, and moves on to the next one. When you come back, you review finished work instead of answering a question an agent asked an hour ago.

## Problems it solves

- **An agent stops a three-hour task after five minutes because it has a question for you.** Queued tasks carry their own decision policy, so an agent records the question, makes the reasonable call and keeps going; you review the decision later.
- **An orchestrator working through twenty tasks stops because task 3 hit a problem.** The queue isolates each task: a failure is parked with its logs, a repair task is filed, and the other tasks continue.
- **Typing a long page of small fixes, with a screenshot for each, and making sure the prompt ties every screenshot to the right issue.** With Point and Talk you point at things on screen while you talk; afkmode records, transcribes and turns the session into separate findings, each with its own frames, ready to queue.
- **Juggling usage across several accounts by hand, and timing when to spend a reset.** The queue tracks each account's usage and limits, falls back to the next account in your order, and saves capacity for the work that needs it.
- **An agent ends its turn with code that breaks your project's rules, and you find out later.** Session hooks run your project's checks when the agent stops, block once for a repair pass, and never loop.
- **An agent gives up because a shell command needed permission.** Permission recovery nudges it toward a simpler command instead of waiting for you.
- **A finished task lands on main and breaks it.** The same project checks run as publication gates, including on fast-forwards, and tasks that fail them are refused.
- **Personal settings leak into shared repositories.** Accounts, folders, hotkeys and repository names live in your own profile, outside the project, so a team can share one configuration.

## Components

Each component installs on its own and depends only on `core`.

| Component | What it does | Status |
|---|---|---|
| `core/` | Config resolver, project registry, plugins, the `afkmode` command | in development |
| `check/` | Changed-code check runner with debt tracking and cache | in development |
| `hooks/` | One hook dispatcher for Claude Code and Codex | in development |
| `point-and-talk/` | Point and Talk: record your screen while you point and talk, then get a transcript and findings with frames | in development |
| `queue/` | GitHub-issue agent queue engine (PowerShell 7) | in development |
| `packs/godot/` | Godot checks and launcher helpers | in development |
| `skills/` | Generic agent procedures | in development |
| `examples/` | Sample profile, project config and plugin | in development |

## Install (sketch)

```
uv tool install "afkmode-core @ git+https://github.com/Swah/afkmode#subdirectory=core"
afkmode install hooks check
```

Windows first; Python 3.10+ for the tools and PowerShell for the queue.

## Learn more

- [Architecture](docs/architecture.md)
- [Contributing](CONTRIBUTING.md)
- [Security policy](SECURITY.md)
- [License](LICENSE) (Apache-2.0)
