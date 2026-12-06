# afkmode-core

Config resolver, project registry, plugin loading, platform helpers and the `afkmode` command. Depends only on PyYAML.

```
afkmode config [--project NAME|PATH] [--section NAME] [--json] [--explain]
afkmode projects [--json]
afkmode version
afkmode install TOOL... [--dry-run] [--source git|path:DIR]
```

Tools: `queue` (PowerShell module, not installed by uv), `check`, `hooks`, `talk` (Point and Talk), `godot`.

## Configuration layers (later wins)

1. Tool defaults: every `afkmode.defaults` entry point resolves to a YAML file path.
2. Profile: `AFKMODE_PROFILE`, else `profile.yml` in the config dir. Holds `projects:` (name to path).
3. Project: `<root>/.afkmode/config.yml`.
4. Machine: `machine.yml` in the config dir, then `<root>/.afkmode/local.yml`.

Mappings merge recursively; lists and scalars replace. Strings expand `~` and `${VAR}` (unknown variables stay as written). In the project and project-local layers, strings starting with `./` or `../` resolve against the project root. Missing files are skipped; invalid YAML raises `ConfigError` naming the file. `--explain` prints the contributing files on stderr.

## Folders

Config: `%APPDATA%\afkmode` on Windows, else `$XDG_CONFIG_HOME/afkmode` or `~/.config/afkmode`. State: `%LOCALAPPDATA%\afkmode` or `$XDG_STATE_HOME/afkmode` / `~/.local/state/afkmode`. Override with `AFKMODE_CONFIG_DIR`, `AFKMODE_STATE_DIR`, `AFKMODE_CACHE_DIR`.

## Project lookup

`--project` (name or path), then `AFKMODE_PROJECT`, then the git work tree of the current folder (registered by path, or unregistered if it has `.afkmode/config.yml`).

## Plugins

`plugins:` in project config: `path/to/file.py:callable` (relative to the project root) or `module:callable`, optionally as `{entry: ..., group: ...}`. Other tools add subcommands through the `afkmode.commands` entry point group: a callable `register(subparsers)` that adds a subparser and sets `func`.

## Tests

`pip install -e .[test] && python -m pytest tests -q`
