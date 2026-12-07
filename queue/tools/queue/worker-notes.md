# Parallel queue workers

- Work only inside the assigned worktree and its review evidence folder (`AGENT_QUEUE_EVIDENCE_DIR`). If a folder in the worktree is a junction to the host checkout, leave that link to the queue.
- Keep task scratch under `.agent-scratch/<task>/`; owner-facing evidence goes in `AGENT_QUEUE_EVIDENCE_DIR` (outside the worktree), not only there. Preserve the queue's run marker for child-process cleanup.
- Follow the assigned checks. Where the project allows Godot at all, run it headlessly with Dummy audio. Record the exact command, outcome and remaining coverage.
- The packet reports the active implementation budget. Gates, host artifact checks, reviews and publication run outside it. Never end a turn waiting on a background command; the run then ends at once. Report concrete progress and remaining work at check-in.
- Respond to fix briefs and return the complete structured result, with a meaningful summary and commit title. Independent review is opt-in.
