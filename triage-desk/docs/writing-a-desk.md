# Writing a desk

A desk is one triage UX: a folder with an `index.html` (and any `.css`, `.js`, images or fonts beside it) that talks
to the server only through the API in [contract.md](contract.md). Several desks can live side by side; the decisions
file records which desk and version made each change, so they can be compared on real triages.

1. **Make the folder.** A shipped desk is `src/afkmode_desk/desks/<name>/` (lower-case name, digits, `-`, `_`). A
   project can keep one of its own anywhere and serve it with `afkmode desk serve <set> --ui path/to/folder`, or set
   `desk.ui` in its `.afkmode/config.yml`.
2. **Describe it** in `desk.json`: `{"name": "focus", "version": "1", "description": "One line for afkmode desk list"}`.
   Raise `version` when the UX changes in a way worth telling apart in the decisions.
3. **Read** `GET /api/data` once at load: `set` has everything to show (items, pool, vocabularies, nouns, link rules,
   frame and note labels), `decisions` what was decided, `recording` whether there is a player. Never hard-code a
   vocabulary, a field name, a link pattern or a project's words: they all come from the set.
4. **Write** each change as it happens with `POST /api/decision` (the item's whole decision), `/api/general` and
   `/api/done`, as `application/json`. Send them one at a time, in order, and keep the latest per item; show when a
   save failed and let the owner retry. Strip `by` and `at` from a decision before sending it back (the server sets them).
5. **Frames** are `GET /frames/<file>`; a grab is `POST /api/grab` then adding the returned file to the decision's
   `frames`. The video is `recording.url` once `state` is `ready` (poll `/api/recording` while `building`).
6. **The report** is `GET /api/report`; show it, do not rebuild it, so the page and `afkmode desk report` agree.
7. **Escape everything** from the set: it is the project's data, not markup. Apply link rules to the raw text,
   escaping what is between matches. Load nothing from the network.

Try it on the example: `afkmode desk serve examples/my-game-session/set.json --ui <name>`. The `classic` desk is
the reference for every call above.
