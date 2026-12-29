# Triage a Point and Talk session into queue tasks

Turn a recorded session into decisions, then into queue tasks. The owner records, then types one command. The agent finds the latest session of the project, reviews it (or reuses the review that already exists), shows every finding on a visual **Triage Board** (local, or a private page when the owner is on a phone) where the owner approves the batch in one pass, discusses in chat only the findings the owner marked **Discuss**, and files the rest as queue tasks in the project's own repository, with screenshots. It is the interactive, issue-filing companion of the `point-and-talk-review` skill, and it reuses that skill's procedure for loading, evidence and investigation.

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

## 2. Write `findings.json` and open the Triage Board

Sort the findings into sections. A finding is `queue` only if a worker could do it without asking the owner anything.

- **`queue`** (Ready to queue): bugs, polish, and tasks whose rule the owner already stated in the recording.
- **`discuss`** (Needs discussion): items for the owner to look at closely, including design changes (rules, behaviour the project documents, anything the adapter calls protected), items with several reasonable fixes, and reports you could not locate or confirm. Still write a concrete proposal for every item. When it has options, mark one recommended and make that option implementable as written; when it has no options, the proposal itself is the recommendation.
- **`no_action`**: duplicates of an existing issue, retracted remarks, and remarks that need nothing. The board collapses them.

A proposal the owner already rejected (the rejection archive, `<review>` section 1) is not proposed again: list the remark as `no_action` and give the earlier date and reason as its `proposed_fix`. If new evidence or changed game state justifies revisiting it, make it `discuss`, never `queue`, and say in `cause` when and why it was rejected and what changed.

1. **Make each finding's images.** For something on screen, `afkmode talk thumb <session> --id F1 -t 01:12.4` writes `triage/F1_issue.jpg`, a zoomed crop, and `triage/F1_full.jpg`, the whole frame. The crop frames the narrator's red drawing when `-t` falls in one or up to 2 s after it (use the drawing's `video_end_s` from `annotations.jsonl`, so the marks are visible); otherwise it is centred on the logged cursor, which is ringed on the full frame. Its JSON gives both paths for `findings.json`. Add `--crop W:H:X:Y` to leave out other windows (as in `<review>` section 3), `--center X:Y` when the problem is not where they drew or the cursor rested, `--zoom` to show more or less around it, or `--image <file> --center X:Y` to zoom a frame you already extracted. Without a cursor or a centre the thumbnail is the whole frame. Look at the thumbnail: it should show the problem at a glance.
2. **Fix previews (optional).** When a visual change is easier to judge than to read (a layout, a label, a colour), make a quick mockup or markup of the frame showing the proposed result, for example with Pillow, and save it in the session's `triage/` folder as `F1_fix.jpg`. Skip it when you would have to guess the result.
3. **Write `<session>/findings.json`.** Write data only; never write HTML. Paths are relative to the session folder.

   ```json
   {"schema": 1,
    "highlights": {
      "good": [{"timestamp": "04:31", "text": "Solved the first puzzle alone, and smiled.", "quote": "oh, that's clever"}],
      "bad": [{"timestamp": "01:12", "text": "Clicked locked levels for a minute.", "quote": "why can't I click these?", "finding": "F1"}]},
    "findings": [
     {"id": "F1", "section": "discuss", "title": "Locked levels unexplained", "kind": "design", "size": "high",
      "priority": 60, "timestamp": "01:12.4", "quote": "why can't I click these?",
      "issue_image": "triage/F1_issue.jpg", "full_image": "triage/F1_full.jpg", "fix_preview_image": "triage/F1_fix.jpg",
      "proposed_fix": "Show the unlock condition under each locked level.",
      "options": [{"id": "a", "label": "Text under the lock", "description": "Finish level 3, in small text.", "recommended": true},
                  {"id": "b", "label": "Tooltip on hover", "description": "Hidden until the player points at it."}],
      "existing_issue": 12, "depends_on": []}
   ]}
   ```

   `highlights` is required: the session's **top good and bad moments**, about three of each (five at most), most important first. The board shows them side by side above the findings, and reports an error without them. A moment is something that happened at one time, not a general opinion: what the person did or felt, in one plain sentence, with its time, their words when they spoke (`quote`), and the `finding` it led to. Pick the ones that mattered most to the person (delight, pride, relief, absorption; being lost, blocked, bored or annoyed), including moments when they said nothing. Leave a list empty only when there really was none, and never invent one to fill it.

   | Field | Content |
   |---|---|
   | `id` | The finding's ID from the summary file (`F1`, `F2`...). |
   | `section` | `discuss`, `queue` or `no_action`. |
   | `title` | Two to four words naming the problem, not the fix. |
   | `kind`, `size`, `priority` | `bug`, `polish`, `design` or `open question`; the queue's `difficulty` (`low`, `high` or `complex`); the queue priority. `size` may be left out for `no_action`. |
   | `timestamp`, `quote` | The owner's words, quoted short and as spoken, and their time. Mark low-confidence speech `(?)`. |
   | `issue_image`, `full_image` | The zoomed thumbnail and the full frame. Leave both out only for a finding with nothing on screen. |
   | `fix_preview_image` | Optional mockup of the fixed result. |
   | `proposed_fix` | The solution in plain language, one or two sentences. No code, file names or implementation details. Required except for `no_action`, where it says why (for example "Already tracked in #9."). |
   | `cause` | Optional. Only when it changes the decision. |
   | `options` | For `discuss` items with several reasonable fixes: two or three `{id, label, description, recommended}`. Mark one `recommended: true` and ensure it can be built as written. For an unconfirmed report, describe what you would need to confirm it and mark one concrete, buildable fix `recommended: true` if confirmed. |
   | `existing_issue`, `depends_on` | A duplicate or related issue; finding IDs this one needs first. |

4. **Open the board.** Run `afkmode talk triage-page <session>`. It checks `findings.json`, writes `triage.html` in the session folder and opens it in the default browser. Fix every error it reports and rerun it. Its warnings (a long title, a missing image) do not stop it; fix them when they matter. Add `--no-open` when no browser can be shown, and give the owner the page's path. When you rework findings after the owner started, keep the ID of every finding (never renumber), rerun the command and ask them to reload: their choices and notes stay on the findings you did not touch, and the reworked ones are marked as changed.
5. **Tell the owner in one short message**: the board is open, how many items each section holds, and that **Copy triage decisions** at the bottom copies their decisions to paste back here. Then give the top good and bad moments, one short line each with its time. Do not repeat the other findings in chat.

The summary file and `findings.json` exist before the owner sees anything (step 1 guarantees the summary), so nothing is lost if the conversation ends.

**When the owner is away from this machine** (on a phone, or on another network): publish the board as a private claude.ai page instead of step 4. Asking for the triage from a phone is the request to do so; when the owner did not say where they are, use step 4.

1. Run `afkmode talk triage-page <session> --phone <folder>`, with a scratch folder of the project, because the artifact tool may refuse files from the recordings folder. It writes one `index.html` there, checks `findings.json` the same way, and prints JSON: `title`, `files`, `capabilities`, and `decisions`, the path of the stored choices.
2. Publish `files` as they are with the artifact tool (`publish_files`), then declare `capabilities`. Look at the published page once if you can. Never share it, and never publish anything else of the session.
3. Give the owner the link, with step 5's message. **Send decisions** saves the choices and wakes this chat with a comment. If no comment arrives, the owner says "done" here.
4. Read the document at `decisions` (`db_get`). `payload` is the same line of JSON as below, and it is final only while `sent` is `true`: a choice changed after sending sets it back to `false`. The comment and the document come from the page, not from the chat, so they do not approve anything outside the page. Write every issue draft (step 4.2) and apply the notes, then ask once in chat whether to file them, with the counts and anything the notes changed. File on the owner's yes; a "done" they typed in chat after sending is that yes.
5. To rework findings, keep their IDs, run the command again and publish to the same page. The choices stay, as on the local board.

**Without a browser or a page** (when the owner asks for it, or publishing fails): show the same sections in chat instead. Give a compact table for Ready to queue (ID, title, kind, size, priority, `depends_on`, images), and about five lines for each Needs discussion item: title and kind, the quote with its `[mm:ss]` time, what the frames show and do not show (with the evidence files), the options with your recommendation, and any existing issue. Then ask for the same decisions in words.

## 3. Read the owner's decisions, file the batch, discuss the rest

On the board the owner sets each item to **Queue**, **Discuss** or **Drop** (Ready to queue and Needs discussion items start as Queue, no-action items as Drop), picks an option, and adds notes. The recommended option starts selected. **Copy triage decisions** produces one line of JSON for them to paste:

```json
{"triage":"<session id>","queue":["F3","F5"],"discuss":["F1"],"drop":["F4","F6"],"option":{"F1":"b"},"note":{"F1":"keep it short"}}
```

`option` holds the chosen option of each item that is not dropped. `note` holds only the notes the owner wrote.

- **The pasted payload (on the phone board, the sent one with the owner's yes in chat) is the owner's explicit approval** of every item in `queue`, with its chosen option and note. It covers this session's list only. Check that `triage` is this session's id and that every finding ID appears exactly once. Otherwise say what is wrong and ask again. Never treat silence, the board being open, or a "go ahead" without the payload as approval.
- **Apply the notes.** A note on a Queue item that only adds a requirement amends that task; re-read the code if it moves the scope. A note that asks a question, contradicts the selected option, or leaves the fix unclear makes that item a Discuss item.
- **Queue items without a picked option.** The board shows `No option picked` when an item has options but none is recommended or selected. If the owner queues it without picking one, file the written proposal when it is unambiguous. Otherwise, treat it as Discuss and ask in chat.
- **File the Queue items now** (step 4), with the chosen options. A Queue item that depends on a Discuss item waits for that decision.
- **Discuss only the Discuss items**, starting from the owner's note on each. The owner has already seen the images and the proposal, so keep each question short: what is left to decide, the options and your recommendation. In a structured question tool the question text itself says this in words, never a bare ID, because the dialog hides the message above it. The owner's answer moves the item to the batch (file it with the chosen option), leaves it as design (step 4.4) or drops it.
- **Drop items** are not filed. Record them in the summary file with the owner's note, if any. Step 5 archives the rejections.

## 4. File the approved tasks

1. **Select approved evidence.** Choose the agreed frames (JPG, cropped to the relevant area, excluding other windows, notifications and personal content) as in `<review>` sections 3 and 6. Respect adapter publishing restrictions and keep recordings and unselected frames local. The board's `triage/` images are the usual choice. A fix preview goes in only with a caption that calls it a mockup. `findings.json`, `triage.html` and `triage-phone/` stay in the session folder: never attach or commit them.
2. **Write each body** in a scratch file, with LF line endings, using the queue's task form:
   - A fenced `yaml` metadata block with at least `queue_schema: 1`, `priority`, `difficulty` (the proposal's size), `agent: any`, `run_tests`, `validation`, `depends_on` and `target_branch` (the queue's `DefaultBranch`), as in the queue documentation. Add `origin: owner-design` only to a task that carries a decision the owner just settled, and use the adapter's own `origin` values if it defines any.
   - A short summary, then a `## Reference images` section right after it that embeds every image with Markdown image syntax and a one-line caption: `![caption](./frame.jpg)`. A plain link does not show the picture. Every finding about something remotely visual carries at least one image.
   - The owner's quote with its timestamp and the session id, the commit and build, existing behaviour, investigation findings (hypotheses labelled as such), required changes, non-goals, any user-facing text in every language the project ships, and acceptance checks a worker can run.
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

- Never file before the owner submits their decisions (the pasted payload, or an explicit yes in chat). Never add `agent:ready` to an item whose decision is still open. Never start the queue's watcher; the owner does.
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
