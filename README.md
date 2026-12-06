# afkmode

**Take yourself out of the loop.** Many projects can run with only light human guidance, yet agents keep stopping to wait for a person. afkmode removes that bottleneck. You queue work as GitHub issues and set the rules once. Claude Code and Codex then work through the queue while you're away. When you return, you review finished, checked work.

## What it fixes

- 🛑 **Agents stop to ask.** On routine, reversible choices the agent records the question, makes the reasonable call and keeps going. Risky ones (spending, credentials, anything irreversible) wait for your verdict.
- 🧱 **One failure halts the batch.** Each task runs in its own worktree. A failed task gets a fix round, then is parked with its work and logs while the other tasks keep running.
- ✅ **Broken work reaches main.** Your project's checks run when an agent stops and again before anything is published, fast-forwards included.
- 🔐 **Permission prompts stall the agent.** Permission recovery steers it toward a simpler command instead of waiting for you.
- 🔀 **Juggling several accounts.** The queue tracks each account's usage and picks the one with capacity to spare.
- 🎙️ **Feedback is slow to write up.** With Point and Talk, you point at the screen and talk. afkmode turns the recording into separate findings, each with its own frames.

## Components

Each component installs on its own and depends only on `core`. All are in development.

| Component | What it does |
|---|---|
| `core/` | Config, project registry, plugins, the `afkmode` command |
| `check/` | Changed-code checks with debt tracking and a cache |
| `hooks/` | One hook dispatcher for Claude Code and Codex |
| `point-and-talk/` | Screen recording with narration, turned into findings |
| `queue/` | The GitHub-issue task queue (Windows PowerShell 5.1+) |
| `packs/godot/` | Godot checks and launcher helpers |
| `skills/` | Generic agent procedures |
| `examples/` | Sample profile, project config and plugin |

## Install (sketch)

```
uv tool install "afkmode-core @ git+https://github.com/Swah/afkmode#subdirectory=core"
afkmode install hooks check
```

Windows first: Python 3.10+ for the tools; the queue and recording are Windows only.

## Learn more

- [Architecture](docs/architecture.md)
- [Contributing](CONTRIBUTING.md)
- [Security policy](SECURITY.md)
- [License](LICENSE) (Apache-2.0)
