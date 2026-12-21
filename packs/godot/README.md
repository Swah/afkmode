# 🎮 Godot pack (`afkmode-godot`)

Ready-made Godot checks for [afkmode](../../README.md). They catch broken resource paths and script errors, and every Godot launch passes `--headless`. The pack also gives agents a [code map](#️-code-map) of the project, so they find classes, callers and signal wiring without grepping.

## ⚡ Install

```
afkmode install godot
```

## 🔍 Built-in rules

`afkmode check` runs the pack as a check provider: list it in your `check.checks` as `command: [afkmode-godot, review, --rules, resources,parser]`. Without `--rules` it runs `resources` and `parser`; `engine` is added by naming it.

| Rule | Severity | What it catches |
|---|---|---|
| 🖼️ **`resources`** | 🔴 Error | A `preload`, `load` or scene `ext_resource` path that doesn't exist. Fast, with no Godot launch; a `uid://` that still resolves passes. |
| 📜 **`parser`** | 🔴 Error, 🟡 Warning | GDScript parse errors, and warnings on new or edited lines (runs headless with `--debug`). |
| ⚙️ **`engine`** | 🔧 Setup | Your Godot executable exists, matches `engine_version`, and the project has its import cache. `parser` includes it. |

## 🛠️ Setup check

```
afkmode-godot check-setup [--project NAME|PATH]
```

## 🗺️ Code map

```
afkmode godot map
```

One line per script: its class, its base and what it is responsible for, taken from the script's leading `##` comment. Then drill down:

| Command | Shows |
|---|---|
| `map [--path DIR] [--hierarchy] [--compact]` | Autoloads, scenes with their scripts, and every script by folder (or by inheritance). |
| `symbol NAME` | Where a class, autoload, function, signal, constant or export is declared, with signature and doc. |
| `callers NAME` | Every use in scripts and scenes, with the enclosing function. |
| `signals [NAME]` | All signals with emitter/listener counts, or one signal's emitters, listeners and handlers. |
| `deps TARGET` | What a script or scene extends, loads and uses, and what uses it. |
| `index [--status] [--rebuild]` | Index statistics, or a clean rebuild. |

`NAME` can be `Class.member`. All take `--project NAME|PATH` and `--json`, and all but `index` take `--limit N`. `afkmode-godot map` works the same.

Paste this into your project's `AGENTS.md`:

```markdown
## Exploring the code

Before grepping or opening files, use the code index (always current, no Godot launch):
- You know a name: go straight to `afkmode godot symbol NAME`, `callers NAME`, `signals NAME` or `deps PATH_OR_CLASS` for exact `path:line` answers.
- You don't: `afkmode godot map` lists every script and what it owns. `--path scripts/ui` for one folder.
Start every new script with a one-sentence `##` comment saying what it is responsible for: the map shows it.
```

> 📚 See [docs/rules.md](docs/rules.md) for rule details such as the autoload caveat, and [docs/sample-config.yml](docs/sample-config.yml) for a copy-paste config.

---

## Reference

Godot checks for [afkmode](../../README.md): a check provider (`afkmode-godot review`) that follows the check contract, plus `afkmode-godot check-setup`. Depends on `afkmode-core` and PyYAML.

Rules (`--rules resources,parser,engine`):

| Rule | Finding rules | What it does |
|---|---|---|
| `resources` | `missing-resource` (error) | A literal `preload`/`load` argument or scene `ext_resource` path that does not exist. A `uid://` identifier or a `.uid` sidecar that still resolves excuses a stale path. No engine needed. |
| `parser` | `parser-error` (error), `parser-warning` (warning) | Loads each changed script headless with `--debug` and reports parse errors, and warnings on new or edited lines. Does not see autoloads: see [rules](docs/rules.md#parser-script-errors-and-warnings-parser-error-parser-warning). |
| `engine` | setup error (exit 2) | The configured executable exists, matches `engine_version`, and the project has its import cache. The `parser` rule implies it. |

Every Godot launch passes `--headless`. See [docs/rules.md](docs/rules.md) for the rationale and [docs/sample-config.yml](docs/sample-config.yml) for configuration.

### Code map

- **Always current.** Each command compares the modification time and size of the project's `.gd`, `.tscn`, `.tres` and `project.godot` files with the index and parses only what changed. There is no daemon, watcher, server or hook, and Godot is never started.
- **Which project.** `--project`, else the nearest `project.godot` at or above the current folder, without leaving the git work tree. `AFKMODE_PROJECT` is ignored, so a linked worktree is never answered from the main checkout. `.afkmode/config.yml` is optional.
- **Where the index lives.** `godot.index_path`, by default `.agent-scratch/godot-index.sqlite` in the project. It cannot be outside the project. A folder the command creates for it gets its own `.gitignore`, so the index never shows up in git or blocks `git worktree remove`.
- **Sandboxes.** Unreadable per-user configuration is ignored in favour of the project's own. When the index cannot be written, the command answers from memory. A damaged index is rebuilt.
- **Agents that cannot read your installation.** A sandbox may hide it, as Antigravity's does with an afkmode checkout in your user folder. Set `godot.portable_path: .agent-scratch/afkmode`, and every code-map command run outside the sandbox creates or updates a self-contained copy there; the sandboxed agent runs `.agent-scratch/afkmode/afkmode.cmd godot map` (`afkmode` without `.cmd` elsewhere). `afkmode godot portable FOLDER` writes one by hand. The queue gives its Antigravity workers their own.
- **What is skipped.** `godot.exclude`, links that leave the project, and what Godot's own scan skips: dot folders, and folders with a `.gdignore` or their own `project.godot`.
- **Limits.** The index is static text analysis. To tell apart members that share a name it uses the types declared in the same file (`var bag: BagDrawer`, `X.new()`, typed parameters); `callers Class.method` marks a use `(?)` when the receiver's type is still unknown. Names built at runtime are not seen.
