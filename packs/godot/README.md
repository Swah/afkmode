# 🎮 Godot pack (`afkmode-godot`)

Ready-made Godot checks for [afkmode](../../README.md). They catch broken resource paths and script errors, and every Godot launch passes `--headless`.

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
