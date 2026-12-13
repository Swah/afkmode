# Security policy

## Reporting a vulnerability

Report vulnerabilities privately through GitHub private vulnerability reporting: open the repository's Security tab and choose "Report a vulnerability" (a security advisory). Do not open public issues for security problems, and do not post secrets or exploit details in public.

## Self-repair issues

The agent queue can file self-repair issues about its own failures. Those go to a destination configured in the user's profile, not to this issue tracker. If you see one here, treat it as a mistake and report it privately as above if it contains sensitive data.


## Queue trust boundary

Only configured trusted task authors may submit executable work. The host checks
task identity and readiness at dispatch and claim, and authenticates the authors
of comments used as queue state. Public discussion is not a control channel.
Keep issue-editing, label-management and repository write permissions restricted
to people you trust to administer the queue. A trusted account is a powerful
principal, not merely a reporter.

The queue is not an isolation boundary for arbitrary hostile code or instructions.
Provider permissions, worktrees and removal of inherited queue credentials reduce
accidental access; they are not a substitute for a dedicated OS account or VM,
repository-scoped credentials, restricted network access and isolated provider
configuration. In particular, command matching and prompt instructions cannot
contain a general-purpose shell. External websites, attachments, logs and
generated issue text remain untrusted evidence, even when referenced by a
maintainer. Ordinary findings are not automatically queued; automated repair
work should be enabled only in an environment with the same trust boundary.

Use a dedicated worker environment for public-project queues, separate from
private projects and personal credentials. Do not grant untrusted contributors
triage or write access. Review changes to the host engine and authorization
configuration before deploying them; project configuration and worker-writable
files are not independent security boundaries. Login-based authorization also
assumes trusted usernames remain under the control of their intended owners.
