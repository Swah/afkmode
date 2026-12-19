# Triage a Point and Talk session into queue tasks

Turn a recorded session into decisions, then into queue tasks. The owner records, then types one command. The agent finds the latest session of the project, reviews it (or reuses the review that already exists), walks the owner through the findings one decision at a time, and files the approved ones as queue tasks in the project's own repository, with screenshots. It is the interactive, issue-filing companion of the `point-and-talk-review` skill, and it reuses that skill's procedure for loading, evidence and investigation.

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
2. **Reuse the review.** If a summary file for this session exists, read it completely, together with its evidence images, and check its commit against `session.json`. Use its findings as they are; look again at the frames only for a finding you cannot judge from the summary.
3. **Otherwise run the review.** Follow `<review>` sections 1 to 5 (load, understand, gather evidence, investigate, report) without pausing, in review-only mode, and write its summary file. Keep it brief: you need just enough evidence and code reading to propose a fix. Do not ask the owner anything yet.

## 2. Present the triage list

Present every finding at once, as one compact table and then one short block per finding of about five lines:

- **ID, kind and title**: `Q3 · polish · Settings button does nothing on first click`.
- **Said**: the owner's words, quoted short, with the `[mm:ss]` time. Mark `(?)` low-confidence speech as uncertain.
- **Context**: when the session has the application's context, the states in force and the notable moment the finding rests on, from its Context block (`<review>` section 2), one line.
- **Seen**: what the frames show, and what they do not show. Name the evidence files. For a remark about a spot, give where the narrator pointed (cursor position and time from `afkmode talk mouse`; see `<review>` sections 2 and 3).
- **Proposal**: one or two sentences giving the fix, then its size (`low`, `high` or `complex`, the queue's `difficulty` values) and the kind of decision it needs: `task`, or `design` when it changes rules, behaviour the project documents, or anything the adapter calls protected.
- **Existing**: a duplicate or related issue, if there is one. Then the proposal is "comment on #N" or "no action", not a new task.

The summary file must exist before you ask anything (step 1 guarantees it), so nothing is lost if the conversation ends.

## 3. Confirm with the owner

Never file anything without the owner's explicit yes. Ask for verdicts on the whole list in one go. When a structured question tool is available, use it with up to four findings per question and these options: **Queue as proposed**, **Queue, amended** (the owner's note carries the amendment), **Design first** and **Drop**. Otherwise accept a reply such as `1 ok, 2 drop, 3 like X, 5 design`. Silence, an unclear answer or a general "go ahead" on an unseen list is not a yes: ask again.

- **Design first** applies to items that change what the project has decided (rules, documented behaviour, the adapter's guardrails). Resolve these before the rest of the list is finalised. Propose two or three options in one line each, with a recommendation, then ask again for that item only. Keep it short: the aim is a decision, not a document.
- An amendment changes the task, not only its text. Re-read the code if it moves the scope.
- When nothing is pending, show the final list with title, priority, size, `depends_on` and the images each task will carry, and ask for one approval to file the batch. Approval covers only this list and this session.

## 4. File the approved tasks

1. **Select approved evidence.** Choose the agreed frames (JPG, cropped to the relevant area, excluding other windows, notifications and personal content) as in `<review>` sections 3 and 6. Respect adapter publishing restrictions and keep recordings and unselected frames local.
2. **Write each body** in a scratch file, with LF line endings, using the queue's task form:
   - A fenced `yaml` metadata block with at least `queue_schema: 1`, `priority`, `difficulty` (the proposal's size), `agent: any`, `run_tests`, `validation`, `depends_on` and `target_branch` (the queue's `DefaultBranch`), as in the queue documentation. Add `origin: owner-design` only to a task that carries a decision the owner just settled, and use the adapter's own `origin` values if it defines any.
   - A short summary, then a `## Reference images` section right after it that embeds every image with Markdown image syntax and a one-line caption: `![caption](./frame.jpg)`. A plain link does not show the picture. Every finding about something remotely visual carries at least one image.
   - A `## Context` section when the finding has one: the states in force and the notable moments it rests on, with their keys, values, labels and times, never local paths. An attachment or a ref's file is never attached unless the adapter allows its kind; the review's local analysis of it is summarised in words.
   - The owner's quote with its timestamp and the session id, the commit and build, existing behaviour, investigation findings (hypotheses labelled as such), required changes, non-goals, any user-facing text in every language the project ships, and acceptance checks a worker can run.
   - `depends_on` lists the issue numbers of tasks in this batch that must land first. File those tasks first so their numbers are known. Never ask a worker to wait for the owner: split the work instead.
3. **File each issue without the queue label.** Follow `<review>` section 6 with the queue repository and `afkmode talk file-issue`. The title is the queue's `TitlePrefix`, a space, then a short imperative title of the finding. Re-read its title, metadata block and acceptance checks. After the command verifies the saved attachment URLs, add `agent:ready` as a separate final step, preserving the other labels.
4. **Items the owner did not settle** (still design-first, or deferred) are filed in the adapter's decision form if it has one, never as queue tasks, and never with `agent:ready`.
5. **Verify.** Re-read each issue's body and labels, and open the issue to confirm that its reference images display inline. Record the issue numbers in the summary file beside their finding IDs.
6. Report one line per issue: number, title and link. List the findings that were dropped or deferred.

If publishing evidence fails or the owner declines it, follow the recovery instructions in `<review>` section 6. Record the issue ID if one exists and resolve the upload before adding `agent:ready`.

## Rules

- Never file before the owner approves the final list. Never add `agent:ready` to an item the owner marked design first and has not settled. Never start the queue's watcher; the owner does.
- Never file into the afkmode repository. The target is the queue configuration's `Repository`.
- Keep proposals short. The owner reads a list of 5 to 15 items in one sitting.
- Quote the owner's words as spoken, and mark low-confidence speech as uncertain.
- Respect the project's own rules for authoring tasks: titles, labels, who may write to the queue, and the target branch.
- Agents read only the transcript and the frames they choose. Never pass a whole video to a model. A cloud agent has no access to local recordings.

## Calling the procedure

- Type `/point-and-talk-triage` in the project, or ask "triage the latest Point and Talk session into queue tasks". The agent can also be pointed at this file directly.
- Recordings are local, so this runs only on the machine that holds them.
- Install once per machine, as for the review skill: Link the folder `point-and-talk/skills/point-and-talk-triage` of the afkmode repository into your agent's skills folder (for example `~/.claude/skills/point-and-talk-triage`), the same way as the review skill, which `afkmode talk skill-path` locates. A project must not keep its own copy with the same name, because a project skill would shadow this one.
