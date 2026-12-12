# Godot rules

The pack adds only what the engine does not already enforce at the moment code is edited. Godot owns syntax and semantic analysis, so the pack runs the engine headless for those and adds one static rule that needs project-wide context.

## Setup and cost

- Use the console build of the engine and pin it with `godot.engine_version` (the exact `--version` text). Different engine versions produce different warnings and different parse behaviour, so a baseline is only meaningful for one engine version and one warning configuration. Rebaseline after upgrades by reviewing the new findings.
- Import the checkout first. The parser needs the import cache (`godot.import_marker`) to resolve global classes. Keep imports and checks serial within one checkout.
- Every Godot launch passes `--headless` (with the dummy audio driver) and never reads from the console, so no window opens and nothing waits for input. Each script costs one engine start, typically one to two seconds, so a full audit of a large project takes minutes: raise the check timeout or `godot.parser_jobs`, and prefer changed-code runs for routine use.

## `resources`: missing resource paths (error, `missing-resource`)

Scripts and scenes name other files by literal path. Moving or deleting a file breaks the reference silently until the script or scene loads at runtime, often on a rarely taken code path.

- A literal `preload("res://...")` (and `load` if listed in `godot.resource_calls`) must name an existing file. Computed paths, variables and `ResourceLoader.exists` guards are not checked, which is why `load` is off by default: optional loads are common and legitimate.
- `[ext_resource path="res://..."]` entries in scenes and resources must exist unless the entry carries a `uid` the engine can still resolve. The engine falls back to the UID when a path is stale, so such an entry is not broken. Known UIDs come from `.uid` sidecar files of existing scripts, from the header of scene and resource files, and from `.import` files of existing assets. A sidecar whose script is gone does not count.
- `preload("uid://...")` must name a known UID.
- Comments and string literals are masked first, so example text in a comment or docstring does not trigger the rule. Raw strings, triple-quoted strings and unusual escapes are skipped rather than guessed at.

Because the rule reads the whole project, removing a file can produce a finding in an unchanged referrer. The check runner therefore evaluates the baseline as well, so references that were already broken before the change are debt and only newly broken ones block.

## `parser`: script errors and warnings (`parser-error`, `parser-warning`)

Each changed script is loaded with `--check-only --debug`. `--debug` is required: without it the engine prints no script warnings. Two further flags (`--ignore-error-breaks`, `--skip-breakpoints`) keep the debugger from waiting for input when a script has an error.

- **Known limit: autoloads.** Each script is checked on its own with `--check-only`, which does not register the project's autoload singletons. A script that refers to an autoload by name gets a false `Identifier not found` error, and scripts that depend on it fail to compile in turn. In a project that uses autoloads, leave this rule off and run the project's own compile preflight (a scene or script that loads the game) as a check instead; the `resources` rule is unaffected.
- Parse errors are blocking findings (`parser-error`), wherever they occur. A failed load with no recognisable diagnostic is reported at line 1 with the engine's last output lines.
- Warnings are advisory (`parser-warning`, severity `warning`) and are kept only when they point at a new or edited line. Warnings on untouched lines are legacy, not the change's fault, so a project with a large warning backlog can still adopt the check without suppressing existing files wholesale. The engine's output carries the warning text but not its identifier, so the message is the subject.
- Warnings never block. A benchmark of the engine's default warnings on a mid-sized project found the groups useful as review prompts but unreliable as gates:
  - Actionable: use of a variable before it is assigned (for example a closure that captures the initial value), redundant awaits, and narrowing conversions where behaviour may be wrong.
  - Accurate but usually intentional or low priority: integer division (often deliberate), shadowing of a base-class member or global name, static calls through an instance, ternaries mixing types.
  - Misleading as a policy: an unused-signal warning does not see emitters or connections in other files or created dynamically, so it cannot establish that a signal is dead.
- Stricter project warnings (for example untyped declarations) are set in the project's own warning settings; the pack reports whatever the engine reports. Keep `:=` inference and intentional Variant boundaries working, and use line-level `@warning_ignore` with a reason where the code establishes the type another way.

## `engine`: setup verification

The executable must exist, report the expected version, and the import cache must exist. Failures are setup errors (exit code 2), never findings, so a missing tool cannot be mistaken for a clean result. `afkmode-godot check-setup` runs the same verification by hand. The `parser` rule runs it first.

## What stays with the project

Computed resource keys, editorial quality of text, actual signal wiring, scene behaviour and architectural conventions need project rules or play testing. Add them as additional checks (any command following the check contract), or as a project plugin.

## Wiring

Declare the checks in `.afkmode/config.yml` (see the example project): a cheap `godot-resources` check first, then `godot-parser` with `debt: false`, and `fail_fast: true` so the engine only starts when the static check passes.
