# afkmode

**Take yourself out of the loop.** Many projects can run with only light human guidance, yet agents keep stopping to wait for a person. afkmode removes that bottleneck. You queue work as GitHub issues and set the rules once. Claude Code and Codex then work through the queue while you're away. When you return, you review finished, checked work.

## What it fixes

- 🛑 **Agents stop to ask.** On routine, reversible choices the agent records the question, makes the reasonable call and keeps going. Risky ones (spending, credentials, anything irreversible) wait for your verdict.
- 🧱 **One failure halts the batch.** Each task runs in its own worktree. A failed task gets a fix round, then is parked with its work and logs while the other tasks keep running.
- ✅ **Broken work reaches main.** Your project's checks run when an agent stops and again before anything is published, fast-forwards included.
- 🔐 **Permission prompts stall the agent.** Permission recovery steers it toward a simpler command instead of waiting for you.
- 🔀 **Juggling several accounts.** The queue tracks each account's usage and picks the one with capacity to spare.
- 🎙️ **Feedback is slow to write up.** With Point and Talk, you point at the screen and talk. afkmode turns the recording into separate findings, each with its own frames.

## Features

Use any of them on their own. All are in development.

- **[Task queue](queue/README.md):** turns `[agent-task]` issues into checked commits on your branch, one worktree per task, with account selection, fix rounds and crash recovery.
- **[Project checks](check/README.md):** runs your project's rules on what an agent changed. Problems that were already there are reported as debt and don't block.
- **[Session hooks](hooks/README.md):** runs those checks when an agent stops, and steers it past permission prompts. Works in Claude Code and Codex.
- **[Point and Talk](point-and-talk/README.md):** record your screen while you point and talk, then review the session as findings and turn the ones you approve into tasks.
- **[Godot support](packs/godot/README.md):** ready-made checks for Godot projects, such as missing resources and script parse errors.

## Install

```
uv tool install "afkmode-core @ git+https://github.com/Swah/afkmode#subdirectory=core"
afkmode install hooks check
```

Windows first: Python 3.10+ for the tools; the queue and recording are Windows only.

## What to configure

Settings come in layers, and later layers win: the tools' defaults, then your profile, then the project, then this machine. Run `afkmode config --explain` to see which files were read.

| File | Where | What goes in it |
|---|---|---|
| Profile (`profile.yml`) | `%APPDATA%\afkmode\`, or the path in `AFKMODE_PROFILE` (a private repo works well) | Your personal settings: `projects:` (name to folder), the queue's accounts, `GitHubUser` and `Engine.Pin`, and Point and Talk hotkeys and default project. |
| Machine (`machine.yml`) | `%APPDATA%\afkmode\` | This computer only: `queue.Engine.Checkout` (your clone of this repository), and Point and Talk's microphone, monitor and folders. |
| Project (`.afkmode/config.yml`) | Committed in each project | Shared by everyone on the project: `check:` rules, `hooks:`, the `queue:` section (`Repository`, `DefaultBranch`, `Project`, `Gates`, `TrustedAuthors`), `talk.review.adapter` and `plugins:`. See [`examples/`](examples/). |
| Project-local (`.afkmode/local.yml`) | In the project, git-ignored | This machine's overrides for one project, such as a local engine path. |

Some files are generated or copied rather than written by hand:

- **Hooks:** `afkmode hooks install --project <path>` adds afkmode's entries to the project's `.claude/settings.json` and `.codex/hooks.json`, and leaves your other hooks alone.
- **Queue launchers:** copy `START_AGENT_QUEUE.cmd`, `STOP_AGENT_QUEUE.cmd` and `Use-QueueEngine.ps1` from [`queue/templates/`](queue/templates/) into the project's `tools/queue/`. Optionally add `tools/queue/queue.hooks.ps1` (project hooks) and a task prompt file named by `Project.PromptFile`.
- **Point and Talk:** `afkmode talk setup` creates the hotkey listener and Start-menu entries, and `afkmode talk doctor` checks your setup.

## Learn more

- [Architecture](docs/architecture.md)
- [Contributing](CONTRIBUTING.md)
- [Security policy](SECURITY.md)
- [License](LICENSE) (Apache-2.0)
