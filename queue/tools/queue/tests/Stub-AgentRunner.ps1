[CmdletBinding()]
param(
    [string]$Runtime, [string]$RepoRoot, [string]$PromptPath, [string]$ResultPath, [string]$EventsPath, [string]$StderrPath,
    [string]$SchemaPath, [string]$Model = '', [string]$ReasoningEffort = '', [string]$RefinementStatePath = '',
    [int]$FinishedGraceSeconds = 300, [int]$LeftoverGraceSeconds = 30, [double]$MaxMinutes = 0, [string]$RunId = '',
    [string]$ResumeSession = '', [switch]$ReadOnly, [switch]$NoEdits, [switch]$NoTools
)

# Offline stand-in for Invoke-AgentRunner.ps1 (AGENT_QUEUE_RUNNER), used by the queue smoke
# (Test-QueueSmoke.ps1): no model, no CLI. By the schema it is given:
#  - task result: appends a line to stub-<issue>.txt and returns a completed result. An issue body
#    containing STUB_SLOW leaves work in progress and waits to be stopped (the stop-now scenario);
#    STUB_HANG (first attempt only) starts a child that never ends and hangs, so only the time
#    budget can stop it (the budget-timeout scenario). STUB_EDIT (every attempt) starts a child that
#    keeps appending to stub-<issue>-edits.txt and waits (the abort scenario: Ctrl+C, a killed watcher).
#    STUB_SEQUENCE: a,b,c plays one step per attempt, counted in the worktree's ignored
#    .agent-scratch, so the count carries on only while the worktree is reused: capacity (half the
#    work, an ignored import cache, then a usage-limit refusal), revert-capacity (removes
#    stub-<issue>.txt, then the refusal), noop (a completed result that changes nothing), finish.
#    STUB_EVIDENCE: good also commits a visual experiment's screenshots and evidence.json.
#  - review: accept (AGENT_QUEUE_STUB_REVIEW=gaps: fix_needed with only evidence_gaps; =bug: one bug;
#    =bug-once: one bug the first time in this worktree, then accept).
#  - judgment: park_ready.
# Every run writes a session line and a result line with token usage, like Claude's stream.

$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $EventsPath), (Split-Path -Parent $ResultPath) | Out-Null
$session = if ($ResumeSession) { $ResumeSession } else { 'stub-' + [guid]::NewGuid().ToString('N').Substring(0, 8) }
$stubPermission = $null
$events = @(('{{"type":"system","subtype":"init","session_id":"{0}"}}' -f $session))
$packet = ''
$packetPath = Join-Path $RepoRoot '.agent-run\current-task.md'
if (Test-Path -LiteralPath $packetPath) { $packet = [IO.File]::ReadAllText($packetPath) }
$issue = 0
$m = [regex]::Match($packet, '# Task #(\d+)')
if ($m.Success) { $issue = [int]$m.Groups[1].Value }

switch ([IO.Path]::GetFileName($SchemaPath)) {
    'review.schema.json' {
        $result = [ordered]@{ verdict = 'accept'; summary = 'stub review'; requirements_missed = @(); bugs = @(); rule_violations = @(); evidence_gaps = @(); fix_instructions = '' }
        switch ([Environment]::GetEnvironmentVariable('AGENT_QUEUE_STUB_REVIEW')) {
            'gaps' { $result.verdict = 'fix_needed'; $result.evidence_gaps = @('no narrow-screen pass') }
            'bug' { $result.verdict = 'fix_needed'; $result.bugs = @('stub bug'); $result.fix_instructions = 'fix it' }
            'bug-once' {
                $once = Join-Path $RepoRoot '.agent-scratch\stub-review-once.txt'
                if (-not (Test-Path -LiteralPath $once)) {
                    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $once) | Out-Null
                    [IO.File]::WriteAllText($once, 'reviewed', $utf8)
                    $result.verdict = 'fix_needed'; $result.bugs = @('stub bug'); $result.fix_instructions = 'fix it'
                }
            }
            'reject' { $result.verdict = 'reject'; $result.requirements_missed = @('stub rejection') }
            'model' {
                [IO.File]::WriteAllText($StderrPath, '400 model_not_found', $utf8)
                return [pscustomobject]@{ ExitCode = 1; EventsPath = $EventsPath; StderrPath = $StderrPath }
            }
            'invalid' { $result.verdict = 'unknown' }
        }
    }
    'judgment.schema.json' {
        $result = [ordered]@{ action = 'park_ready'; reason = 'stub'; brief = ''; question = ''; runtime = ''; pid = 0; next_checkin_minutes = 0; extension_minutes = 0; issue_title = ''; issue_body = ''; evidence = @() }
    }
    default {
        if ($packet -match 'STUB_SLOW' -and $packet -notmatch 'stop-now') {
            # A worker that is still busy when the owner stops the queue: some work in the tree, a
            # message and a tool call in its events, then it waits to be stopped.
            [IO.File]::AppendAllText((Join-Path $RepoRoot "stub-$issue.txt"), "slow work in progress`n", $utf8)
            $early = @($events) + '{"type":"assistant","message":{"content":[{"type":"text","text":"Working through the slow part of the task."}]}}' +
                '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"node slow-step.js"}}]}}'
            [IO.File]::WriteAllLines($EventsPath, [string[]]$early, $utf8)
            Start-Sleep -Seconds 600
        }
        if ($packet -match 'STUB_EDIT') {
            # A worker that keeps editing its worktree through a child of its own (the abort scenario:
            # after a stop, the file must stop growing). The child carries the run marker, like a
            # real agent's children.
            $edits = Join-Path $RepoRoot "stub-$issue-edits.txt"
            $loop = "while (`$true) { [IO.File]::AppendAllText('$edits', 'edit' + [Environment]::NewLine); Start-Sleep -Milliseconds 200 } # stub-edit-child $RepoRoot"
            $psi = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', ('-NoProfile -Command "' + $loop + '"')
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
            if (Get-Command New-QueueRunMarker -ErrorAction SilentlyContinue) {
                $psi.EnvironmentVariables['AGENT_QUEUE_RUN'] = New-QueueRunMarker -RunId $RunId -Role 'agent' -Checkout $RepoRoot
            }
            $null = [Diagnostics.Process]::Start($psi)
            [IO.File]::WriteAllLines($EventsPath, [string[]](@($events) + '{"type":"assistant","message":{"content":[{"type":"text","text":"Stub editing."}]}}'), $utf8)
            Start-Sleep -Seconds 600
        }
        if ($packet -match 'STUB_HANG' -and $packet -notmatch 'A previous attempt left partial work') {
            # A hung worker: work in the tree, a child of its own that never ends, then silence.
            [IO.File]::AppendAllText((Join-Path $RepoRoot "stub-$issue.txt"), "hung work`n", $utf8)
            # A real agent runs in Invoke-AgentRunner's job with the run marker, which its children
            # inherit; this stub runs inside the slot process, so it marks its child the same way.
            $psi = New-Object Diagnostics.ProcessStartInfo 'powershell.exe', "-NoProfile -Command `"Start-Sleep 600 # stub-hang-child $RepoRoot`""
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
            if (Get-Command New-QueueRunMarker -ErrorAction SilentlyContinue) {
                $psi.EnvironmentVariables['AGENT_QUEUE_RUN'] = New-QueueRunMarker -RunId $RunId -Role 'agent' -Checkout $RepoRoot
            }
            $null = [Diagnostics.Process]::Start($psi)
            [IO.File]::WriteAllLines($EventsPath, [string[]](@($events) + '{"type":"assistant","message":{"content":[{"type":"text","text":"Stub hung."}]}}'), $utf8)
            Start-Sleep -Seconds 600
        }
        $step = 'finish'
        $sequence = [regex]::Match($packet, 'STUB_SEQUENCE: ([a-z,-]+)')
        if ($sequence.Success) {
            $counter = Join-Path $RepoRoot ".agent-scratch\stub-attempts-$issue.txt"
            New-Item -ItemType Directory -Force -Path (Split-Path -Parent $counter) | Out-Null
            $attempt = 1 + $(if (Test-Path -LiteralPath $counter) { [int]([IO.File]::ReadAllText($counter)) } else { 0 })
            [IO.File]::WriteAllText($counter, [string]$attempt, $utf8)
            $steps = @($sequence.Groups[1].Value -split ',')
            $step = $steps[[Math]::Min($attempt, $steps.Count) - 1]
        }
        if ($step -in @('capacity', 'revert-capacity')) {
            # A worker whose account hits its usage limit: some work and an ignored cache file
            # (capacity), or every earlier edit removed (revert-capacity), then a refusal and no result.
            if ($step -eq 'capacity') {
                [IO.File]::AppendAllText((Join-Path $RepoRoot "stub-$issue.txt"), "half the work`n", $utf8)
                New-Item -ItemType Directory -Force -Path (Join-Path $RepoRoot '.godot') | Out-Null
                [IO.File]::WriteAllText((Join-Path $RepoRoot '.godot\import-cache.txt'), 'expensive import', $utf8)
            }
            else { Remove-Item -LiteralPath (Join-Path $RepoRoot "stub-$issue.txt") -ErrorAction SilentlyContinue }
            [IO.File]::WriteAllLines($EventsPath, [string[]]@($events), $utf8)
            [IO.File]::WriteAllText($StderrPath, "You've hit your usage limit. Your limit will reset at 5pm.", $utf8)
            return [pscustomobject]@{ ExitCode = 1; EventsPath = $EventsPath; StderrPath = $StderrPath }
        }
        if ($step -ne 'noop') {
            [IO.File]::AppendAllText((Join-Path $RepoRoot "stub-$issue.txt"), "stub work$(if ($ResumeSession) { " (resumed $ResumeSession)" })`n", $utf8)
        }
        # Project-check scenarios (tests\Test-CheckGates.ps1): 'violate' adds a file whose line the stub check
        # runner reports, 'clean' removes it again, and the commit- steps make the worker commit its own work
        # (a clean tree at completion, so only the publication gate can judge it).
        # 'commit-fix' removes it and commits; 'advance' lands another task's commit on the remote target meanwhile (its
        # file holds a VIOLATION of its own: debt the project check must not charge to this task); 'edit-config' and
        # 'edit-provider' change the check's own policy (.afkmode/config.yml, a file that configuration names), uncommitted,
        # and 'commit-edit-config' commits that change.
        if ($step -in @('violate', 'commit-violate', 'advance-commit-violate')) { [IO.File]::AppendAllText((Join-Path $RepoRoot "viol-$issue.txt"), "VIOLATION $issue`n", $utf8) }
        if ($step -in @('clean', 'commit-fix')) { Remove-Item -LiteralPath (Join-Path $RepoRoot "viol-$issue.txt") -ErrorAction SilentlyContinue }
        if ($step -in @('edit-config', 'commit-edit-config')) { [IO.File]::AppendAllText((Join-Path $RepoRoot '.afkmode\config.yml'), "# edited by #$issue`n", $utf8) }
        if ($step -eq 'edit-provider') { [IO.File]::AppendAllText((Join-Path $RepoRoot 'tools\run_engine.py'), "# edited by #$issue`n", $utf8) }
        if ($step -in @('commit-violate', 'commit-clean', 'commit-fix', 'commit-edit-config', 'advance-commit-violate')) {
            $null = & git -C $RepoRoot add -A
            $null = & git -C $RepoRoot commit -q -m "Stub commit for #$issue"
        }
        if ($step -in @('advance', 'advance-commit-violate')) {
            $remoteUrl = ([string](& git -C $RepoRoot remote get-url origin)).Trim()
            $other = Join-Path $RepoRoot (".agent-scratch\upstream-$issue-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
            $null = & git clone -q -b main $remoteUrl $other
            [IO.File]::WriteAllText((Join-Path $other "upstream-$issue.txt"), "VIOLATION that another task landed`n", $utf8)
            $null = & git -C $other add -A
            $null = & git -C $other -c user.name=Other -c user.email=other@example.invalid -c commit.gpgsign=false commit -q -m "Another task landed (during #$issue)"
            $null = & git -C $other push -q origin HEAD:main
        }
        # STUB_PROOF_EDIT: a proof-relevant edit, then an immediate completed result; the host's
        # map proof runs after the worker has returned.
        if ($packet -match 'STUB_PROOF_EDIT') {
            New-Item -ItemType Directory -Force -Path (Join-Path $RepoRoot 'src\sim') | Out-Null
            [IO.File]::WriteAllText((Join-Path $RepoRoot 'src\sim\gen.py'), "v-$issue`n", $utf8)
        }
        if ($packet -match 'STUB_EVIDENCE: good') {
            # A visual experiment's evidence: two real 1x1 PNGs and the manifest that pairs them.
            $dir = Join-Path $RepoRoot "docs\visual-experiments\stub-$issue"
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            [IO.File]::WriteAllBytes((Join-Path $dir 'before.png'), [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='))
            [IO.File]::WriteAllBytes((Join-Path $dir 'after.png'), [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=='))
            $manifest = [ordered]@{ schema = 1; issue = $issue; summary = 'Stub experiment'; capture = [ordered]@{ route = 'stub'; viewport = '1x1' }
                pairs = @([ordered]@{ caption = 'The stub view'; before = "docs/visual-experiments/stub-$issue/before.png"; after = "docs/visual-experiments/stub-$issue/after.png" }) }
            [IO.File]::WriteAllText((Join-Path $dir 'evidence.json'), (($manifest | ConvertTo-Json -Depth 5) -replace "`r`n", "`n") + "`n", $utf8)
        }
        $result = [ordered]@{ status = 'completed'; blocker_class = 'none'; summary = "stub work on #$issue"
            commit_title = "Stub change for #$issue"; commit_description = @('stub'); validation_run = @('stub'); passed_checks = @('stub'); task_owned_changes = $true; design_decisions = @()
            deviations = @(); limitations = @(); findings = @(); github_issue_requests = @(); human_test_recommended = $false; blocking_reason = ''; blocker_resolution = '' }
        if ($step -in @('permission-claim', 'permission-runtime', 'permission-account')) {
            $result.status = 'blocked'; $result.blocker_class = 'infrastructure_blocked'
            $result.blocking_reason = 'The filesystem is read-only.'; $result.blocker_resolution = 'Verify access.'
            if ($step -ne 'permission-claim') {
                $stubPermission = [pscustomobject]@{ preflight_required = $true; verified = $false; evidence = 'tool-error'
                    error = 'Access denied'; failed_operation = 'create probe'; scope = $(if ($step -eq 'permission-runtime') { 'runtime' } else { 'account' }) }
            }
        }
    }
}
$events += ('{{"type":"result","subtype":"success","session_id":"{0}","total_cost_usd":0.01,"usage":{{"input_tokens":100,"cache_read_input_tokens":1000,"cache_creation_input_tokens":10,"output_tokens":50}}}}' -f $session)
[IO.File]::WriteAllLines($EventsPath, [string[]]$events, $utf8)
[IO.File]::WriteAllText($StderrPath, '', $utf8)
[IO.File]::WriteAllText($ResultPath, ($result | ConvertTo-Json -Depth 10), $utf8)
[pscustomobject]@{ ExitCode = 0; EventsPath = $EventsPath; StderrPath = $StderrPath; Permissions = $stubPermission }
