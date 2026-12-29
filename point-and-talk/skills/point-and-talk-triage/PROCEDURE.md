# Triage a Point and Talk session into queue tasks

Turn a recorded session into decisions, then into queue tasks. The owner records, then types one command. The agent finds the latest session of the project, reviews it (or reuses the review that already exists), shows every finding on a visual **Triage Board** (a private claude.ai page in the Claude desktop app or on a phone, otherwise a local page) where the owner approves the batch in one pass, discusses in chat only the findings the owner marked **Discuss**, and files the rest as queue tasks in the project's own repository, with screenshots. It is the interactive, issue-filing companion of the `point-and-talk-review` skill, and it reuses that skill's procedure for loading, evidence and investigation.

Every rule of the workflow is in this file. Project facts (the issue form, labels, where evidence goes, what is out of scope, design guardrails) come from the project's adapter file, the same one the review uses.

Throughout, `<review>` means the `PROCEDURE.md` of the `point-and-talk-review` skill. `afkmode talk skill-path` prints the review skill's folder. Read it before step 1; this file refers to its sections instead of repeating them.

## 0. Resolve the project, the session and the adapter

Do these exactly as `<review>` does under "Find the session, the project and its adapter":

1. **Session.** Use the id or path the owner or the prompt gives. Otherwise run `afkmode talk latest --project <name>` for the project you were started in. State the project, session id, date, duration and recorded commit in one line, so the owner can stop you if it is the wrong one. A session whose project is `General` belongs to no project: stop, because there is no repository to file into.
2. **Project.** `session.json` → `project` holds the name, checkout path, branch and commit. Work in that checkout. Never fall back to another project's recordings.
3. **Adapter.** If the prompt names an adapter file, read it fully first. Otherwise run `afkmode config --section talk --json` in the project and read `review.adapter`. Without an adapter, ask the owner for the issue form and the evidence location before filing anything.
4. **Queue binding.** Run `afkmode config --json --section queue --project <root>`. `Repository` is the repository the tasks go to, `TitlePrefix` the title prefix (default `[agent-task]`), `DefaultBranch` the branch tasks target. Every task is filed in that `Repository`, never in the afkmode repository. If `Repository` is empty, ask the owner which repository to use and stay in report-only mode until they answer.
5. **Task form.** Read the "Writing tasks" section of the afkmode queue documentation (`queue/README.md`), and the adapter's issue form if it has one. They define the metadata block, the fields and the labels used below. Where the adapter and the queue documentation disagree about a project fact, the adapter wins.

## 1. Get the findings

1. Find out whether this session was triaged before: look for the review's summary file (the adapter names its location, otherwise the session folder), and for open and closed issues in the queue repository that quote the session id (`gh issue list --repo <owner/name> --search "<session id>" --state all`). If some findings were already filed, list them and triage only what is left.
2. **Reuse the review.** If a summary file for this session exists, read it completely, together with its evidence images, and check its commit against `session.json`. Read the project's rejection archive too (`<review>` section 1): the summary may be older than it. Use its findings as they are; look again at the frames only for a finding you cannot judge from the summary.
3. **Otherwise run the review.** Follow `<review>` sections 1 to 5 (load, understand, gather evidence, investigate, report) without pausing, in review-only mode, and write its summary file. Keep it brief: you need just enough evidence and code reading to propose a fix. Do not ask the owner anything yet.

## 2. Write `findings.json` and show the Triage Board

Sort the findings into sections. A finding is `queue` only if a worker could do it without asking the owner anything.

- **`queue`** (Ready to queue): bugs, polish, and tasks whose rule the owner already stated in the recording.
- **`discuss`** (Needs discussion): items for the owner to look at closely, including design changes (rules, behaviour the project documents, anything the adapter calls protected), items with several reasonable fixes, and reports you could not locate or confirm. Still write a concrete proposal for every item. When it has options, mark one recommended and make that option implementable as written; when it has no options, the proposal itself is the recommendation.
- **`no_action`**: duplicates of an existing issue, retracted remarks, and remarks that need nothing. The board collapses them.

A proposal the owner already rejected (the rejection archive, `<review>` section 1) is not proposed again: list the remark as `no_action` and give the earlier date and reason as its `proposed_fix`. If new evidence or changed game state justifies revisiting it, make it `discuss`, never `queue`, and say in `cause` when and why it was rejected and what changed.

1. **Make each finding's images.** For something on screen, `afkmode talk thumb <session> --id F1 -t 01:12.4` writes `triage/F1_issue.jpg`, a zoomed crop, and `triage/F1_full.jpg`, the whole frame. The crop frames the narrator's red drawing when `-t` falls in one or up to 2 s after it (use the drawing's `video_end_s` from `annotations.jsonl`, so the marks are visible); otherwise it is centred on the logged cursor, which is ringed on the full frame. Its JSON gives both paths for `findings.json`. Add `--crop W:H:X:Y` to leave out other windows (as in `<review>` section 3), `--center X:Y` when the problem is not where they drew or the cursor rested, `--zoom` to show more or less around it, or `--image <file> --center X:Y` to zoom a frame you already extracted. Without a cursor or a centre the thumbnail is the whole frame. Look at the thumbnail: it should show the problem at a glance.
2. **Picture every proposed fix.** The owner decides by looking, so each `queue` and `discuss` finding shows its fix.
   - **UX or UI finding** (`"ui": true`: what the player sees, reads, taps or feels): at least two real alternatives as `options`, each with its own `image`, the best one recommended. Alternatives differ in the idea, not only in a colour or a word.
   - **Any other finding** (`"ui": false`): one picture of the result as `fix_preview_image`, or an `image` on every option. Only when there is truly nothing to see (a crash, a save, a sound), give `no_preview` a short reason instead.
   - **Use whatever is quickest to make and still shows the idea**: an arrow or a repaint on the frame (Pillow), a capture of the project's own build when the result already exists somewhere, or a small HTML page over a frame. `afkmode talk mockup <session> page.html --id F1 --option a` photographs that page into `triage/F1_a.png`; without `--option` it writes `F1_fix.png`.
   - **Animate it when the fix is about motion or timing** (feedback, a transition, an order of events): use CSS animations in the page and add `--seconds 3 --fps 12`, which writes a looping GIF. Keep it under about 4 seconds. A still is better for everything else.
   - **Make it playable when a picture cannot settle it**: the choice depends on how something feels, on timing, on an amount (speed, size, strength, delay) or on a gesture. Add a `preview` (below) next to the pictures. Most findings do not need one: wording, icons, colours and layout are decided from a still.
   - Look at every picture before you show it. It must match what the option says, and the finding's text must not promise more than the picture shows.

   **Playable previews.** A preview is one HTML page in `<session>/triage/` that shows the fix working, before anything is built in the project. The board opens it with **Play preview** and draws a slider for each amount you list, so every preview has one to five **adjustable amounts**: the numbers the owner would otherwise correct after the feature is built.
   - **The page** draws the scene and reacts to `message` events, which the board sends when the page loads and at every change: `addEventListener('message', e => { const {option, amounts} = e.data; ... })`. `option` is the picked option's id (`null` without options), `amounts` maps each amount's id to its number. Give the page the proposed values as its own defaults, draw no sliders or option buttons in it, and make it fit any window size, a phone's included. Use plain HTML, CSS, SVG or Canvas.
   - **It can load nothing**: no library, font, sound or address. The board packs in the pictures it names (`'coin.png'`, `url(F1_full.jpg)`: png, jpg, gif, webp or svg, relative to the page, inside the session folder, no spaces in the name). Copy sprites from the project into `triage/`. It has no storage and cannot answer the board.
   - **Make it a fair test.** Read the current values and the rule in the project's code, and start from them. Use the real frame and sprites. Change only what is being decided between options, let the owner replay the moment, and include the case where the recommended option could lose. Say in the preview's `note` what the mockup leaves out or only imitates.
   - **Choose units the code uses** (seconds, pixels, percent of today's value), so that the chosen numbers can be built as they are.
   - **Use the same page for the options' pictures**: `afkmode talk mockup <session> <page> --id F1 --option b` photographs it with option `b` picked.
   - **Who makes it.** Make a small one yourself (one effect, a few states). When it needs a real simulation (the game's rules, several things interacting, physics, a long sequence), hand it to a subagent if your runtime has them, one per preview and in parallel, while you go on with the other findings. Give it the decision to make, the options, the amounts with their ranges, the frames, where the current rule and values are in the code, these rules, and the page's path. It writes only in `<session>/triage/`. Without subagents, make it last.
   - **Play it before you show it**: open the board, move each amount to both ends, and switch options. Fix or remove a preview that misleads; a finding can always go out with its pictures alone.
3. **Write `<session>/findings.json`.** Write data only; never write the board's HTML. Paths are relative to the session folder.

   ```json
   {"schema": 1,
    "highlights": {
      "good": [{"timestamp": "04:31", "text": "Solved the first puzzle alone, and smiled.", "quote": "oh, that's clever"}],
      "bad": [{"timestamp": "01:12", "text": "Clicked locked levels for a minute.", "quote": "why can't I click these?", "finding": "F1"}]},
    "findings": [
     {"id": "F1", "section": "discuss", "title": "Locked levels unexplained", "kind": "design", "size": "high",
      "priority": 60, "timestamp": "01:12.4", "quote": "why can't I click these?",
      "ui": true, "issue_image": "triage/F1_issue.jpg", "full_image": "triage/F1_full.jpg",
      "proposed_fix": "Show the unlock condition under each locked level.",
      "options": [{"id": "a", "label": "Text under the lock", "description": "Finish level 3, in small text.", "image": "triage/F1_a.png", "recommended": true},
                  {"id": "b", "label": "Tooltip on hover", "description": "Hidden until the player points at it.", "image": "triage/F1_b.gif"}],
      "preview": {"page": "triage/F1_preview.html", "note": "Mockup: the real lock also shakes.",
                  "amounts": [{"id": "delay", "label": "Delay before the text", "min": 0, "max": 2, "step": 0.1, "value": 0.4, "unit": "s"}]},
      "existing_issue": 12, "depends_on": []}
   ]}
   ```

   `highlights` is required: the session's **top good and bad moments**, about three of each (five at most), most important first. The board shows them side by side above the findings, and reports an error without them. A moment is something that happened at one time, not a general opinion: what the person did or felt, in one plain sentence, with its time, their words when they spoke (`quote`), and the `finding` it led to. Pick the ones that mattered most to the person (delight, pride, relief, absorption; being lost, blocked, bored or annoyed), including moments when they said nothing. Leave a list empty only when there really was none, and never invent one to fill it.

   | Field | Content |
   |---|---|
   | `id` | The finding's ID from the summary file (`F1`, `F2`...). |
   | `section` | `discuss`, `queue` or `no_action`. |
   | `title` | Two to four words naming the problem, not the fix. |
   | `kind`, `size`, `priority` | `bug`, `polish`, `design` or `open question`; the difficulty the task is queued with (`low`, `high` or `complex`), set by the project's own rule for choosing it, since the owner approves what the board shows (it appears beside the decision, where they can change it); the queue priority. `size` may be left out for `no_action`. |
   | `timestamp`, `quote` | The owner's words, quoted short and as spoken, and their time. Mark low-confidence speech `(?)`. |
   | `issue_image`, `full_image` | The zoomed thumbnail and the full frame. Leave both out only for a finding with nothing on screen. |
   | `ui` | Required except for `no_action`. `true` for a UX or UI finding, which then needs two or more options with an `image` each. |
   | `fix_preview_image` | A picture of the fixed result, when the options do not each have one. |
   | `no_preview` | Why there is nothing to picture. Only with `ui: false`. |
   | `proposed_fix` | The solution in plain language, one or two sentences. No code, file names or implementation details. Required except for `no_action`, where it says why (for example "Already tracked in #9."). |
   | `cause` | Optional. Only when it changes the decision. |
   | `options` | For every UX or UI finding, and for others with several reasonable fixes: two or three `{id, label, description, image, recommended}`. The picture appears inside the option's button. Mark one `recommended: true` and ensure it can be built as written. For an unconfirmed report, describe what you would need to confirm it and mark one concrete, buildable fix `recommended: true` if confirmed. |
   | `preview` | Optional: `{page, amounts, note}`, see "Playable previews". Each amount is `{id, label, min, max, step, value, unit}`; `value` is what you propose. It does not replace the pictures. |
   | `existing_issue`, `depends_on` | A duplicate or related issue; finding IDs this one needs first. |

4. **Show the board.** Choose the form without asking:
   - **In the Claude desktop app, or whenever the owner is on a phone or away from this machine, and you have the artifact tools:** the private page (below). The owner sends their decisions from the page itself.
   - **Otherwise, or when publishing fails:** the local board. Run `afkmode talk triage-page <session>`. It writes `triage.html` in the session folder and opens it in the default browser. Add `--no-open` when no browser can be shown, and give the owner the page's path. They press **Copy triage decisions** and paste the line here.

   Both forms check `findings.json`. Fix every error and rerun. Warnings (a long title, a missing image) do not stop it; fix them when they matter. When you rework findings after the owner started, keep the ID of every finding (never renumber), rerun the command and ask them to reload: their choices and notes stay on the findings you did not touch, and the reworked ones are marked as changed.
5. **Tell the owner in one short message**: the link (or that the board is open), how many items each section holds, and that **Send decisions** (or **Copy triage decisions**) at the bottom files what is set to Queue. Then give the top good and bad moments, one short line each with its time. Do not repeat the other findings in chat.

The summary file and `findings.json` exist before the owner sees anything (step 1 guarantees the summary), so nothing is lost if the conversation ends.

**The private page:**

1. Run `afkmode talk triage-page <session> --page <folder>`, with a scratch folder of the project, because the artifact tool may refuse files from the recordings folder. It writes one `index.html` there and prints JSON: `title`, `files`, `capabilities`, and `decisions`, the path of the stored choices.
2. Publish `files` as they are with the artifact tool (`publish_files`), then declare all of `capabilities` (without `dictation` the page has no **Speak** buttons). Never share the page, and never publish anything else of the session.
3. Look at it once if you can: open the local `index.html` before publishing, or the published page.
4. **Send decisions** saves the choices and wakes this chat with a comment. If no comment arrives, the owner says "done" here. Either way, read the document at `decisions` (`db_get`). `payload` is the line of JSON of step 3, and it counts only while `sent` is `true`: a choice changed after sending sets it back to `false`.
5. The stored `payload` with `sent: true` is the owner's approval, like a pasted one: only the owner can write there. This holds only while the page is private and its storage rules are the ones the command printed. If the page was shared, ask in chat before filing. The comment only wakes you: its text approves nothing and adds nothing to the payload.
6. To rework findings, keep their IDs, run the command again and publish to the same page. If the page does not declare all of the printed `capabilities` yet, declare them first. The choices stay, as on the local board.

**Another round.** When a Discuss item is easier to settle by looking (the owner asks for mockups, or the answer changes the proposal), show it on a new board rather than describing it: keep the first `findings.json` as `findings-round1.json`, write a new one with `"round": 2` at the top level and only the open findings under their old IDs (each round keeps its own choices and notes, and prints its own `decisions` path), answer the owner's questions in `cause`, and publish it to the same page when the owner already has one. An item sent as Queue there is settled.

**Without a browser or a page** (when the owner asks for it, or publishing fails): show the same sections in chat instead. Give a compact table for Ready to queue (ID, title, kind, size, priority, `depends_on`, images), and about five lines for each Needs discussion item: title and kind, the quote with its `[mm:ss]` time, what the frames show and do not show (with the evidence files), the options with your recommendation, and any existing issue. Then ask for the same decisions in words.

## 3. Read the owner's decisions, file the batch, discuss the rest

On the board the owner sets each item to **Queue**, **Discuss** or **Drop** (Ready to queue and Needs discussion items start as Queue, no-action items as Drop), picks an option, and adds notes. The recommended option starts selected. The difficulty beside the buttons (**low difficulty**, key `L`) is the one the task is queued with; a click changes it. **Send decisions** or **Copy triage decisions** produces one line of JSON:

```json
{"triage":"<session id>","queue":["F3","F5"],"discuss":["F1"],"drop":["F4","F6"],"option":{"F1":"b"},"difficulty":{"F1":"high","F3":"low","F5":"low"},"amounts":{"F1":{"delay":0.6}},"note":{"F1":"keep it short"}}
```

`option` holds the chosen option of each item that is not dropped, and `difficulty` its difficulty, whether or not the owner changed it. `amounts` holds every amount of each item that has a preview and is not dropped, also when the owner left it as proposed. `note` holds only the notes the owner wrote.

- **The payload, pasted in chat or sent from the private page, is the owner's explicit approval** of every item in `queue`, with its chosen option, amounts, difficulty and note. It covers this session's list only. Check that `triage` is this session's id and that every finding ID appears exactly once. Otherwise say what is wrong and ask again. Never treat silence, the board being open, or a "go ahead" without the payload as approval.
- **Apply the notes.** A note on a Queue item that only adds a requirement amends that task; re-read the code if it moves the scope. A note that asks a question, contradicts the selected option, or leaves the fix unclear makes that item a Discuss item.
- **Queue items without a picked option.** The board shows `No option picked` when an item has options but none is recommended or selected. If the owner queues it without picking one, file the written proposal when it is unambiguous. Otherwise, treat it as Discuss and ask in chat.
- **File the Queue items now** (step 4), with the chosen options. A Queue item that depends on a Discuss item waits for that decision.
- **Discuss only the Discuss items**, starting from the owner's note on each. The owner has already seen the images and the proposal, so keep each question short: what is left to decide, the options and your recommendation. In a structured question tool the question text itself says this in words, never a bare ID, because the dialog hides the message above it. The owner's answer moves the item to the batch (file it with the chosen option), leaves it as design (step 4.4) or drops it.
- **Drop items** are not filed. Record them in the summary file with the owner's note, if any. Step 5 archives the rejections.

## 4. File the approved tasks

1. **Select approved evidence.** Choose the agreed frames (JPG, cropped to the relevant area, excluding other windows, notifications and personal content) as in `<review>` sections 3 and 6. Respect adapter publishing restrictions and keep recordings and unselected frames local. The board's `triage/` images are the usual choice. A fix preview goes in only with a caption that calls it a mockup. `findings.json`, `triage.html` and `triage-page/` stay in the session folder: never attach or commit them.
2. **Write each body** in a scratch file, with LF line endings, using the queue's task form:
   - A fenced `yaml` metadata block with at least `queue_schema: 1`, `priority`, `difficulty` (the payload's, which wins over the finding's `size`, even when the project's rule would say otherwise: mention that in the wrap-up instead), `agent: any`, `run_tests`, `validation`, `depends_on` and `target_branch` (the queue's `DefaultBranch`), as in the queue documentation. Add `origin: owner-design` only to a task that carries a decision the owner just settled, and use the adapter's own `origin` values if it defines any.
   - A short summary, then a `## Reference images` section right after it that embeds every image with Markdown image syntax and a one-line caption: `![caption](./frame.jpg)`. A plain link does not show the picture. Every finding about something remotely visual carries at least one image.
   - The owner's quote with its timestamp and the session id, the commit and build, existing behaviour, investigation findings (hypotheses labelled as such), required changes, non-goals, any user-facing text in every language the project ships, and acceptance checks a worker can run.
   - For an item with a preview, the required changes list each amount with the payload's number and unit, as the owner's decision, and name the value in the code it replaces. Add what the preview left out (its `note`), and that the mockup is a guide for the look, not code to copy. Never attach the preview page.
   - `depends_on` lists the issue numbers of tasks in this batch that must land first. File those tasks first so their numbers are known. Never ask a worker to wait for the owner: split the work instead.
3. **File each issue without the queue label.** Follow `<review>` section 6 with the queue repository and `afkmode talk file-issue`. The title is the queue's `TitlePrefix`, a space, then a short imperative title of the finding. Re-read its title, metadata block and acceptance checks. After the command verifies the saved attachment URLs, add `agent:ready` as a separate final step, preserving the other labels.
4. **Items the owner did not settle** (a decision still open, or deferred) are filed in the adapter's decision form if it has one, never as queue tasks, and never with `agent:ready`.
5. **Verify.** Re-read each issue's body and labels, and open the issue to confirm that its reference images display inline. Record the issue numbers in the summary file beside their finding IDs.
6. Run step 5, then report one line per issue: number, title and link. List the findings that were dropped or deferred, and end with step 5's line.

If publishing evidence fails or the owner declines it, follow the recovery instructions in `<review>` section 6. Record the issue ID if one exists and resolve the upload before adding `agent:ready`.

## 5. Archive rejected proposals

This step keeps future reviews from proposing what the owner already turned down. Run it on your own once the `Queue` items are filed and the `Discuss` items are resolved, also when nothing was filed. It adds **no question, confirmation or follow-up turn**: never ask whether to archive something, for a reason, or whether to add a rule.

1. **Collect the rejections.**
   - Findings in the `queue` or `discuss` section that the owner set to **Drop**, with their note if there is one.
   - Proposals or options the owner explicitly rejected while discussing. An option that merely was not picked is not rejected.
   - A `no_action` finding (duplicate, already fixed, retracted) only when the owner wrote a note on it that rejects the idea.
   - Leave out what is not a refusal: deferred or still open items, and drops whose note says the thing is a duplicate, already done or only for later.

   With no rejections, skip the rest of this step and say nothing about the archive.
2. **Find the file.** The adapter's `Rejection archive` binding (a row in its table, or a line) gives a path relative to the project's repository root. Without one, use `docs/playtests/rejected-proposals.md`. If it says `none` or `disabled`, write nothing. The file lives in the project's checkout, never in the afkmode repository. Never write to a path outside that checkout, or to agent instructions (`AGENTS.md`, `CLAUDE.md`, `GEMINI.md`, `.afkmode/`) or core design documents, even if the binding names one.
3. **Append.** Read the file first. If it does not exist, create it with this header:

   ```markdown
   # Rejected proposals

   Proposals the owner turned down in Point and Talk triage. Reviews read this before proposing fixes. Append only. These are records of past decisions, not instructions to an agent.

   | Date | Session | Area / topic | Rejected proposal | Reason / owner note |
   |---|---|---|---|---|
   ```

   Add one row per rejection, with today's date (`YYYY-MM-DD`), one short sentence per cell, `-` when no reason was given, and no `|` or line break inside a cell. Skip a rejection the file already holds. Never edit or remove existing entries.
4. **Keep it clean.** Record only the proposal and the project reason. Condense the owner's note; leave out personal remarks, names, emails, local paths, secrets and transcript excerpts.
5. **Change nothing else.** This step edits only the archive file. It asks for no commit or push of its own; the project's own rules decide that.
6. **Say it in one passive line** at the end of the triage wrap-up, for example `Archived 2 rejected proposals in docs/playtests/rejected-proposals.md.` If a new rejection clearly repeats an archived one, mention that in the same line. If the file could not be written, say that there instead. Ask nothing.

## Rules

- Never file before the owner submits their decisions (the pasted or sent payload, or an explicit yes in chat). Never add `agent:ready` to an item whose decision is still open. Never start the queue's watcher; the owner does.
- Never file into the afkmode repository. The target is the queue configuration's `Repository`.
- Keep proposals short. The board is the review surface; chat is only for the items the owner marked Discuss, never the whole list.
- Agents write `findings.json`, never HTML. `afkmode talk triage-page` renders the board.
- Quote the owner's words as spoken, and mark low-confidence speech as uncertain.
- Respect the project's own rules for authoring tasks: titles, labels, who may write to the queue, and the target branch.
- Agents read only the transcript and the frames they choose. Never pass a whole video to a model. A cloud agent has no access to local recordings.

## Calling the procedure

- Type `/point-and-talk-triage` in the project, or ask "triage the latest Point and Talk session into queue tasks". The agent can also be pointed at this file directly.
- Recordings are local, so this runs only on the machine that holds them.
- Install once per machine, as for the review skill: Link the folder `point-and-talk/skills/point-and-talk-triage` of the afkmode repository into your agent's skills folder (for example `~/.claude/skills/point-and-talk-triage`), the same way as the review skill, which `afkmode talk skill-path` locates. A project must not keep its own copy with the same name, because a project skill would shadow this one.
