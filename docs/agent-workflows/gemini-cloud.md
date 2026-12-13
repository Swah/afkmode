# Cloud Gemini (GitHub MCP) Instructions

This file is for **cloud Gemini sessions** (Gemini web/app) connected to `Swah/afkmode` via the custom GitHub MCP Server. Local Antigravity / `agy` CLI sessions can follow `GEMINI.md` and `AGENTS.md` directly.

Read `AGENTS.md` and `CONTRIBUTING.md` first for all shared `afkmode` project rules (including committing straight to `main`, never rewriting Git history, and keeping tests restricted to privacy/security).

## GitHub MCP Server Tool Constraints

### 1. Run mutating GitHub calls sequentially (one write at a time)
- **Never parallelize mutating GitHub MCP calls** (`issue_write`, `update_issue_comment`, `add_issue_comment`, `create_or_update_file`, `delete_file`, `create_pull_request`, etc.) in the same turn.
- Batching multiple writes to the same issue or repository can cause a tool-response mismatch in the MCP bridge (duplicated or dropped responses), aborting the turn.
- Parallel batching is fine for **read-only** calls (`issue_read`, `list_issues`, `list_commits`, `get_commit`, directory listings with `get_file_contents`).
- After each mutating call, check that the returned ID/SHA matches the intended target before issuing the next write.

### 2. Avoid unreachable or private-repo URLs in mutating tool payloads
- Gemini's tool proxy scans arguments passed to mutating GitHub MCP calls (such as `issue_write`, `add_issue_comment`, or `create_or_update_file`) for URLs/domains and runs an unauthenticated accessibility check.
- Including a URL pointing to a **private repository** (or a local-only address such as a localhost port) in an issue body, comment, or file content causes the proxy to reject the call with `PERMISSION_DENIED: This website is inaccessible: ...` even when the GitHub MCP Connector has full write permissions.
- **Workaround:** Reference private repositories in `owner/repo` or `#123` shorthand instead of full URLs, and describe local endpoints without raw host:port URLs. (Public repository URLs do not trigger this block.)

### 3. Reading single files (`get_file_contents` limitation)
- Calling `get_file_contents` on a single file may return only a download confirmation (`successfully downloaded text file (SHA: ...)`) without exposing the file's text.
- When that happens:
  - Use `list_commits` (filtered by `path`) and `get_commit` (`detail: "full_patch"`) to reconstruct or inspect the file's actual contents.
  - Use `search_code` to retrieve relevant excerpts where indexed.
  - Use issues, pull requests, and comments as supplementary context.
- Never claim to have read a file when only a download confirmation was returned, and clearly distinguish verified repo state from planned or inferred behavior.

### 4. Editing files & binary assets
- When updating an existing file with `create_or_update_file`, fetch its current blob SHA first via `get_file_contents` (or the directory listing).
- Binary files (such as PNGs/JPEGs) cannot be transferred directly from chat through the GitHub MCP connector; note them for the owner to upload locally.
- Commit requested documentation or issue-workflow updates directly to `main` (per `AGENTS.md`) unless the owner asks to pause for review or use a branch. Do not activate queue issues (`agent:ready`) unless explicitly requested.
