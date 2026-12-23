# Triage on the Desk

The owner decides a set of items one at a time on a local page; you prepare it, start it, and act on what they chose.
Everything project-specific (where items live, how decisions go back into its records, what gets filed) is the
project's: its own tool or adapter instructions say it. The Desk only serves the set and writes the decisions file.

## 0. Before

- To triage a Point and Talk recording, the default is the `point-and-talk-triage` skill and its Triage Board. Use the
  Desk for one only when the owner asked for the Desk.
- `afkmode desk list` must work. If `afkmode` has no `desk` command, tell the owner the one line to install it:
  `afkmode install <every afkmode tool they already use> desk` (install replaces the set of tools), and stop.
- Find the project's way in: its adapter or instructions may name a command that exports the set and wraps the Desk
  (a `triage` subcommand, say). Use it when there is one; it knows the records, the frames and the apply step.

## 1. Prepare the set

- With the project's command: run its export (an `--export-only` style flag when it has one) and note the set's path.
- Without one: write the set yourself as the contract describes (`afkmode desk contract` prints it), in a folder that is not committed (the items
  and frames are often private). Put the frames in its `frames/` folder, give each item its sections, frames,
  related items and your suggestion (a proposal, never a decision), and the vocabularies the project uses.
- Run `afkmode desk check <set.json>` and fix every problem it lists.

## 2. Start the Desk

- Start it **in the background** so you can keep talking: `afkmode desk serve <set.json> --port 0 --no-open` (or the
  project's wrapper with the same flags). `--port 0` picks a free port; a port in use is refused, so a server left
  from an earlier triage can never answer in its place.
- Read its first line: the address, the set's id, the desk and its **process id**. Note the task id and the pid.
- Give the owner the address and one line on what to decide. A recording's preview is made in the background the
  first time (about a minute for a few minutes of 4K): start the Desk as soon as the set is written.
- If you revise items while it runs (a rework), export the set again: the page shows it on reload.

## 3. When the owner says it is done

- Read the report: `afkmode desk report <set.json>` (or the project's `--report`). It lists the choices by verdict,
  with the overrides, notes, flags and chosen frames; "NOT marked done" means they have not finished.
- Do what it asks: notes to the agent, reworks (revise the item, export again, show the owner). A frame the owner
  chose or grabbed is the moment they mean: if it contradicts your reading, revise the reading first.
- **Hand the decisions to the project's own apply step** (its `--apply` dry run, then the real one on the owner's
  word). The Desk never writes the project's records and never files anything.

## 4. Stop the server

Stop the server you started when the triage ends, whatever its course (applied, the owner moving to chat, the set
put aside): stop its background task, then check its pid is gone (`Stop-Process -Id <pid>` on Windows, `kill <pid>`
elsewhere, only that pid). Keep it running only while a rework is out for the owner on the page. Say in your report
that it was stopped. Never stop a process you did not start.
