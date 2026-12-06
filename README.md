# afkmode

afkmode is an open-source toolkit that lets coding agents (Claude Code, Codex) keep working while you are away from the keyboard: a GitHub-issue agent queue, session hooks, changed-code checks, narrated QA, and engine packs. It is not related to other "AFK" tools or apps that share the name.

## Components

| Component | What it does | Status |
|---|---|---|
| `core/` | Config resolver, project registry, plugins, the `afkmode` command | in development |
| `check/` | Changed-code check runner with debt tracking and cache | in development |
| `hooks/` | One hook dispatcher for Claude Code and Codex | in development |
| `qa/` | Narrated QA recorder, transcriber and review procedure | in development |
| `queue/` | GitHub-issue agent queue engine (PowerShell 7) | in development |
| `packs/godot/` | Godot checks and launcher helpers | in development |
| `skills/` | Generic agent procedures | in development |
| `examples/` | Sample profile, project config and plugin | in development |

## Install (sketch)

```
uv tool install "afkmode-core @ git+https://github.com/Swah/afkmode#subdirectory=core"
```

Windows first; Python 3.10+ for the tools and PowerShell 7 for the queue.

## Learn more

- [Architecture](docs/architecture.md)
- [Contributing](CONTRIBUTING.md)
- [Security policy](SECURITY.md)
- [License](LICENSE) (Apache-2.0)
