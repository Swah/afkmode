# 🧩 Core (`afkmode-core`)

The foundation behind every afkmode tool: the `afkmode` command, layered YAML config, the project registry and the plugin loader. Its only dependency is PyYAML.

## 📋 Commands

```
afkmode install TOOL...            # tools: queue, check, hooks, talk, godot
afkmode config [--section NAME]    # print the merged config (add --explain to see which files)
afkmode projects                   # list registered projects
afkmode version                    # print the installed version
```

`afkmode install` runs `uv tool install` for the Python tools. `queue` is a PowerShell folder, not a Python package, so uv doesn't install it: clone this repository and set `queue.Engine.Checkout` in `machine.yml`. `--dry-run` prints the command instead of running it.

## 🗂️ Config layers

Settings merge automatically, and **later layers win** (mappings merge; lists and values replace):

1. 📦 **Tool defaults:** built into each tool
2. 👤 **Profile:** `profile.yml` (or the file named by `AFKMODE_PROFILE`), for your projects and personal settings
3. 📁 **Project:** `<repo>/.afkmode/config.yml`, committed and shared
4. 💻 **Machine and local:** `machine.yml`, then `<repo>/.afkmode/local.yml` (git-ignored)

> 💡 Strings support `~`, `${ENV_VAR}` and, in the project layers, project-relative `./` paths.

## 📁 Where files live

- **Config:** `%APPDATA%\afkmode` on Windows, `~/.config/afkmode` elsewhere
- **State:** `%LOCALAPPDATA%\afkmode` on Windows, `~/.local/state/afkmode` elsewhere

Override them with `AFKMODE_CONFIG_DIR`, `AFKMODE_STATE_DIR` or `AFKMODE_CACHE_DIR`.

## 🔎 Finding your project

Commands look for the project in this order:

1. `--project <name-or-path>`
2. the `AFKMODE_PROJECT` environment variable
3. the git work tree of the current folder (if it is registered by path, or contains `.afkmode/config.yml`)

---

## Reference

Config resolver, project registry, plugin loading, platform helpers and the `afkmode` command. Depends only on PyYAML.

```
afkmode config [--project NAME|PATH] [--section NAME] [--json] [--explain]
afkmode projects [--json]
afkmode version
afkmode install TOOL... [--dry-run] [--source git|path:DIR]
```

Tools: `queue` (PowerShell module, not installed by uv), `check`, `hooks`, `talk` (Point and Talk), `godot`.

### Configuration layers (later wins)

1. Tool defaults: every `afkmode.defaults` entry point resolves to a YAML file path.
2. Profile: `AFKMODE_PROFILE`, else `profile.yml` in the config dir. Holds `projects:` (name to path).
3. Project: `<root>/.afkmode/config.yml`.
4. Machine: `machine.yml` in the config dir, then `<root>/.afkmode/local.yml`.

Mappings merge recursively; lists and scalars replace. Strings expand `~` and `${VAR}` (unknown variables stay as written). In the project and project-local layers, strings starting with `./` or `../` resolve against the project root. Missing files are skipped; invalid YAML raises `ConfigError` naming the file. `--explain` prints the contributing files on stderr.

### Folders

Config: `%APPDATA%\afkmode` on Windows, else `$XDG_CONFIG_HOME/afkmode` or `~/.config/afkmode`. State: `%LOCALAPPDATA%\afkmode` or `$XDG_STATE_HOME/afkmode` / `~/.local/state/afkmode`. Override with `AFKMODE_CONFIG_DIR`, `AFKMODE_STATE_DIR`, `AFKMODE_CACHE_DIR`.

### Project lookup

`--project` (name or path), then `AFKMODE_PROJECT`, then the git work tree of the current folder (registered by path, or unregistered if it has `.afkmode/config.yml`).

### Plugins

`plugins:` in project config: `path/to/file.py:callable` (relative to the project root) or `module:callable`, optionally as `{entry: ..., group: ...}`. Other tools add subcommands through the `afkmode.commands` entry point group: a callable `register(subparsers)` that adds a subparser and sets `func`.

### Tests

`pip install -e .[test] && python -m pytest tests -q`
