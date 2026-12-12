Set-StrictMode -Version Latest

# Time budgets for running implementers. The check-ins in AgentQueue.Checkin.ps1 catch a
# worker that is stuck or silent; they cannot catch one that is busy forever. A
# low-difficulty task once ran for most of a working day, editing, exporting, taking
# screenshots and rerunning checks the whole time: every coded signal said "healthy". Activity is
# not progress, so the budget never looks at it to decide how long a run may go on.
#
# The clock: active implementer minutes of the current run (Update-QueueSlotRecord in
# AgentQueue.Slots.ps1 counts only time in phase 'agent'), so host gates, reviews, quota
# waits, hand-overs and earlier attempts never consume it. Thresholds come from RunBudget in
# the queue settings by difficulty, or from the issue (`budget_minutes` + `budget_reason`), see
# Get-QueueRunBudgetPolicy in AgentQueue.Common.ps1. Per run, every minute, from the watcher:
#   warn    a deterministic nudge through the live channel (no tokens): finish the original scope
#   decide  a mandatory budget judgment, not counted against Judgment.MaxCheckinsPerIssue, with the
#           evidence below; it may nudge, grant ONE extension for a named remaining step, or park.
#           When judgment cannot run (disabled, no account, refused, capped) a coded nudge is the
#           fallback and the deadline stands.
#   over    at the limit (+ the extension) a controlled stop through the stop-now hand-over path:
#           the work is committed to agent-recovery/<n>/<run> and pushed, synced, gated and reviewed,
#           and the issue goes back to agent:ready with a brief, or to agent:blocked when this issue
#           was already stopped by its budget once (no endless retries). A tool process that is
#           still running at the limit gets FinishGraceMinutes to end first.
# Every step is recorded in the slot record (budget_* fields, so it survives a watcher restart),
# the task notes, the ledger and, for decisions, extensions and stops, a marked issue comment.
# Nothing is ever interrupted outside phase 'agent' (gates, review, commit, publication).

$script:QueueBudgetShellPattern = '^(conhost|node|cmd|powershell|pwsh|bash|sh|git)\.exe$'

function Get-QueueRunBudgetPolicyForRecord {
    <# The policy of one slot run, from its difficulty and the issue override it was started with. #>
    param($Config = $null, [Parameter(Mandatory)]$Record)
    $names = @($Record.PSObject.Properties.Name)
    $difficulty = if ($names -contains 'difficulty' -and [string]$Record.difficulty) { [string]$Record.difficulty } else { 'low' }
    $minutes = if ($names -contains 'budget_override_min' -and $null -ne $Record.budget_override_min) { [double]$Record.budget_override_min } else { 0.0 }
    $reason = if ($names -contains 'budget_override_reason') { [string]$Record.budget_override_reason } else { '' }
    return (Get-QueueRunBudgetPolicy -Config $Config -Difficulty $difficulty -OverrideMinutes $minutes -OverrideReason $reason)
}

function Get-QueueRunBudgetStatus {
    <# Where a run stands against its budget. Pure: the record, the policy and the time. #>
    param([Parameter(Mandatory)]$Record, [Parameter(Mandatory)]$Policy, [datetime]$Now = (Get-Date))
    $names = @($Record.PSObject.Properties.Name)
    $get = { param($n, $d) if ($names -contains $n -and $null -ne $Record.$n -and [string]$Record.$n -ne '') { $Record.$n } else { $d } }
    $active = Get-QueueSlotActiveMinutes -Record $Record -Now $Now
    $extension = [double](& $get 'budget_extension_min' 0)
    $deadline = [double]$Policy.MaxMinutes + $extension
    $level = if ($active -ge $deadline) { 'over' } elseif ($active -ge [double]$Policy.DecideMinutes) { 'decide' } elseif ($active -ge [double]$Policy.WarnMinutes) { 'warn' } else { 'ok' }
    return [pscustomobject]@{
        active = $active; warn = [double]$Policy.WarnMinutes; decide = [double]$Policy.DecideMinutes; max = [double]$Policy.MaxMinutes
        deadline = $deadline; extension = $extension; extensions = [int](& $get 'budget_extensions' 0); remaining = [Math]::Round($deadline - $active, 1)
        level = $level; stage = [string](& $get 'budget_stage' ''); decision = [string](& $get 'budget_decision' ''); source = [string]$Policy.Source
        last_change = [string](& $get 'budget_last_change' ''); enabled = [bool]$Policy.Enabled
    }
}

function Get-QueueRunState {
    <# One word for a slot run, for status and reports: running | over-budget | hung | awaiting-validation
       | handover | completed | blocked | ready. #>
    param([Parameter(Mandatory)]$Record, $Health = $null, $Budget = $null, [bool]$Alive = $true)
    $names = @($Record.PSObject.Properties.Name)
    $phase = if ($names -contains 'phase') { [string]$Record.phase } else { '' }
    if ($phase -eq 'finished') {
        $outcome = if ($names -contains 'outcome') { [string]$Record.outcome } else { '' }
        switch ($outcome) { 'done' { return 'completed' } 'blocked' { return 'blocked' } 'crashed' { return 'hung' } default { return 'ready' } }
    }
    if (-not $Alive) { return 'hung' }
    if (($names -contains 'handover' -and $Record.handover) -or $phase -like 'handover*' -or $phase -eq 'stopping') { return 'handover' }
    if ($phase -in @('gates', 'map-proof', 'review', 'commit', 'publish')) { return 'awaiting-validation' }
    if ($phase -eq 'agent' -and $null -ne $Health) {
        $heartbeat = if ($Health.PSObject.Properties.Name -contains 'heartbeat_min') { $Health.heartbeat_min } else { $null }
        if ($null -ne $heartbeat -and [double]$heartbeat -gt 3) { return 'hung' }
        $signal = Get-QueueHealthSignal -Health $Health
        if ($signal -like 'quiet:*') { return 'hung' }
    }
    if ($phase -eq 'agent' -and $null -ne $Budget -and $Budget.enabled -and $Budget.level -ne 'ok') { return 'over-budget' }
    return 'running'
}

function Get-QueueRunActivity {
    <# What the worker has been doing, from the tail of its event log: tool calls, failed ones, edits,
       exports, test runs, and the last check that worked. Claude and
       Codex event lines; malformed lines are skipped. #>
    param([string]$EventsPath, [int]$TailLines = 4000)
    $a = [ordered]@{ calls = 0; failed = 0; edits = 0; exports = 0; tests = 0
        last_ok_check = ''; last_failure = ''; failures = @() }
    if (-not $EventsPath -or -not (Test-Path -LiteralPath $EventsPath)) { return [pscustomobject]$a }
    $prop = { param($o, $n) if ($null -ne $o -and $null -ne $o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $pending = @{}
    $failures = New-Object System.Collections.Generic.List[string]
    $checkPattern = Join-QueueRegexAlternatives -Builtin 'Test-AgentQueue|Test-QueueDisplay' -Extra ([string](Get-QueuePatternSetting 'CheckCommands'))
    $isCheck = { param($c) $c -match $checkPattern }
    $classify = {
        param([string]$c)
        if ($c -match '--export-(release|debug|pack)|export[-_]web|web[-_]export') { $a.exports++ }
        if (& $isCheck $c) { $a.tests++ }
    }
    $short = { param([string]$c) $c = ($c -replace '\s+', ' ').Trim(); if ($c.Length -gt 160) { $c.Substring(0, 160) } else { $c } }
    foreach ($line in @(Read-QueueEventsTail -Path $EventsPath -Tail $TailLines)) {
        if ($line -notmatch 'tool_use|tool_result|command_execution|file_change') { continue }
        try { $e = $line | ConvertFrom-Json } catch { continue }
        $message = & $prop $e 'message'
        $content = & $prop $message 'content'
        if ($null -ne $content) {
            foreach ($block in @($content)) {
                $type = [string](& $prop $block 'type')
                if ($type -eq 'tool_use') {
                    $a.calls++
                    $name = [string](& $prop $block 'name')
                    $toolInput = & $prop $block 'input'
                    $cmd = [string](& $prop $toolInput 'command')
                    if ($name -in @('Edit', 'Write', 'MultiEdit', 'NotebookEdit')) { $a.edits++ }
                    $what = if ($cmd) { $cmd } elseif ($null -ne (& $prop $toolInput 'file_path')) { "$name $(& $prop $toolInput 'file_path')" } else { $name }
                    if ($cmd) { & $classify $cmd }
                    $id = [string](& $prop $block 'id')
                    if ($id) { $pending[$id] = $what }
                }
                elseif ($type -eq 'tool_result') {
                    $id = [string](& $prop $block 'tool_use_id')
                    $what = if ($id -and $pending.ContainsKey($id)) { [string]$pending[$id] } else { 'a tool call' }
                    if ([bool](& $prop $block 'is_error')) { $a.failed++; $a.last_failure = (& $short $what); $failures.Add((& $short $what)) }
                    elseif (& $isCheck $what) { $a.last_ok_check = (& $short $what) }
                }
            }
            continue
        }
        $item = & $prop $e 'item'
        $itemType = [string](& $prop $item 'type')
        if ($itemType -eq 'command_execution') {
            $cmd = [string](& $prop $item 'command')
            if ([string](& $prop $e 'type') -eq 'item.started') { $a.calls++; & $classify $cmd }
            elseif ([string](& $prop $e 'type') -eq 'item.completed') {
                $code = & $prop $item 'exit_code'
                if ($null -ne $code -and [int]$code -ne 0) { $a.failed++; $a.last_failure = (& $short $cmd); $failures.Add((& $short $cmd)) }
                elseif (& $isCheck $cmd) { $a.last_ok_check = (& $short $cmd) }
            }
        }
        elseif ($itemType -eq 'file_change' -and [string](& $prop $e 'type') -eq 'item.completed') { $a.edits++ }
    }
    $a.failures = @($failures.ToArray() | Select-Object -Last 6)
    return [pscustomobject]$a
}

function Get-QueueTaskCriteria {
    <# The task's remaining criteria as written: the packet's "Required changes" and "Acceptance"
       sections (the judgment decides which are done). #>
    param([string]$Worktree, [int]$MaxChars = 3000)
    if (-not $Worktree) { return '' }
    $path = Join-Path $Worktree '.agent-run\current-task.md'
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    $text = [string](Get-Content -Raw -Encoding UTF8 -LiteralPath $path)
    $parts = @([regex]::Matches($text, '(?ms)^##\s+(Required changes|Acceptance[^\r\n]*)\r?\n.*?(?=^##\s|\z)') | ForEach-Object { $_.Value.Trim() })
    $joined = ($parts -join "`n`n")
    if ($joined.Length -gt $MaxChars) { $joined = $joined.Substring(0, $MaxChars) + "`n... (see $path)" }
    return $joined
}

function Get-QueueBudgetImplementationEvidence {
    param([string]$Worktree, [int]$MaxChars = 18000)
    if (-not $Worktree -or -not (Test-Path -LiteralPath $Worktree)) { return 'Worker worktree unavailable; implementation evidence could not be read.' }
    $change = Get-QueueMeaningfulChange -Worktree $Worktree
    $lines = @('### Worker implementation (bounded; scratch/screenshots excluded)', '', $change.Stat)
    foreach ($path in $change.Paths) {
        $lines += "- Changed path: $path"
        # HEAD includes staged and unstaged edits. Untracked files are explicitly identified.
        $tracked = Invoke-QueueGit -RepoRoot $Worktree -Arguments @('ls-files', '--error-unmatch', '--', $path)
        if ($tracked.ExitCode -eq 0) {
            $patch = Invoke-QueueGit -RepoRoot $Worktree -Arguments @('diff', '--no-ext-diff', '--no-color', '--unified=3', 'HEAD', '--', $path)
            $lines += '```diff', [string]$patch.Output, '```'
        }
        else {
            $lines += "Untracked implementation: $path (inspect in worker worktree)."
            $full = Join-Path $Worktree $path
            if (Test-Path -LiteralPath $full -PathType Leaf) {
                $reader = [IO.File]::OpenText($full)
                try {
                    $buffer = New-Object char[] ([Math]::Min(4000, $MaxChars))
                    $count = $reader.ReadBlock($buffer, 0, $buffer.Length)
                    $sample = -join $buffer[0..([Math]::Max(0, $count - 1))]
                    if ($sample -notmatch '\x00') { $lines += '```text', $sample, '```' }
                    else { $lines += '(binary content omitted)' }
                }
                finally { $reader.Dispose() }
            }
        }
        if (($lines -join "`n").Length -ge $MaxChars) { break }
    }
    $text = $lines -join "`n"
    if ($text.Length -gt $MaxChars) { $text = $text.Substring(0, $MaxChars) }
    return $text + "`n[Evidence bounded to $MaxChars characters / 20 paths; inspect remaining changes in $Worktree.]"
}

function Format-QueueBudgetEvidence {
    <# The budget judgment's evidence: time, milestones, the real diff, what the worker keeps doing. #>
    param([Parameter(Mandatory)]$Record, $Health = $null, [Parameter(Mandatory)]$Status, $Activity = $null, [string]$Criteria = '', [datetime]$Now = (Get-Date))
    $names = @($Record.PSObject.Properties.Name)
    $get = { param($n) if ($names -contains $n) { [string]$Record.$n } else { '' } }
    $started = & $get 'started'
    $wall = if ($started) { [Math]::Round(($Now - [datetime]$started).TotalMinutes) } else { '?' }
    $lines = @("## Time budget of #$($Record.issue)", '',
        ("- Active implementer time: **{0:0.#} min** of a {1:0.#} min budget ({2}); warn at {3:0.#}, decision at {4:0.#}; hard limit now {5:0.#} min (extensions used: {6})." -f
            $Status.active, $Status.max, $Status.source, $Status.warn, $Status.decide, $Status.deadline, $Status.extensions),
        ("- Wall time since this run started: {0} min (gates and reviews do not count toward active time; background judgment does). Round {1}, role {2}, account {3}." -f $wall, (& $get 'round'), (& $get 'role'), (& $get 'account')),
        ("- Last meaningful change (diff outside scratch/screenshots): {0}" -f $(if ($Status.last_change) { "$([Math]::Round(($Now - [datetime]$Status.last_change).TotalMinutes)) min ago ($($Status.last_change))" } else { 'none seen by the watcher' })))
    foreach ($field in 'worktree', 'events', 'log') { $lines += "- Worker ${field}: $(& $get $field)" }
    if (& $get 'worktree') { $lines += "- Task packet: $(Join-Path ([string](& $get 'worktree')) '.agent-run/current-task.md')" }
    $lines += '', (Get-QueueBudgetImplementationEvidence -Worktree (& $get 'worktree'))
    if ($null -ne $Health) {
        $lines += "- Diff: $($Health.diffstat)"
        $lines += "- Last agent output $($Health.quiet_min) min ago; last file written in the worktree $($Health.worktree_write_min) min ago."
        if (@($Health.processes).Count) { $lines += '- Live run processes: ' + ((@($Health.processes) | ForEach-Object { '{0} {1} ({2} min)' -f $_.pid, $_.name, $_.minutes }) -join '; ') }
    }
    if ($null -ne $Activity) {
        $lines += ("- Recent activity (event tail): {0} tool calls, {1} failed, {2} edits, {3} exports, {4} test runs." -f
            $Activity.calls, $Activity.failed, $Activity.edits, $Activity.exports, $Activity.tests)
        $lines += "- Last check that worked: $(if ($Activity.last_ok_check) { '`' + $Activity.last_ok_check + '`' } else { 'none in the tail' })"
        if (@($Activity.failures).Count) { $lines += '- Recent failed tools: ' + ((@($Activity.failures) | ForEach-Object { '`' + $_ + '`' }) -join '; ') }
    }
    if ($null -ne $Health -and @($Health.calls).Count) {
        $lines += '- Last tool calls (oldest first):'
        foreach ($c in @($Health.calls | Select-Object -Last 15)) { $lines += "  - $(if ($c.Length -gt 160) { $c.Substring(0, 160) } else { $c })" }
    }
    $events = & $get 'events'
    $milestones = @(Get-QueueRecentAgentMessages -EventsPath $events -Count 4)
    if ($milestones.Count) { $lines += '', '### Worker-reported milestones (unverified)', ''; $lines += $milestones }
    if ($Criteria) { $lines += '', '### Remaining task criteria (as written; judge which are done)', '', $Criteria }
    return ($lines -join "`n")
}

function Stop-QueueRunForBudget {
    <# The controlled stop at the budget: the slot is stopped and a park hand-over child keeps,
       pushes the work to its recovery branch (AgentQueue.Handover.ps1). The stop claims the run in the
       slot record atomically with the child's phase changes (Request-QueueSlotStop): a run that has
       left phase 'agent' (result, gates, review, commit, publication, preservation) is not stopped,
       and once claimed the child can enter none of them. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)]$Record, [string]$Why = '', [string]$Label = '', [string]$Question = '', [double]$Active = 0, [double]$Deadline = 0,
        [string]$StartBranch = 'main', [switch]$NoPublish)
    $n = [int]$Record.issue
    $fresh = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n
    if ($null -eq $fresh -or [string]$fresh.run_id -ne [string]$Record.run_id) { return 'not stopped: the slot runs another run now' }
    $stopped = Stop-QueueSlotForHandover -RepoRoot $RepoRoot -StateRoot $StateRoot -Record $fresh -Mode park -Cause 'budget' -Fields @{
        handover_label = $Label; handover_question = $Question; handover_detail = $Why; handover_active_min = $Active; handover_deadline_min = $Deadline
        budget_stage = 'stopping'; budget_stopped_at = (Get-Date).ToString('o') }
    if (-not $stopped.Stopped) { return [string]$stopped.Detail }
    $names = @($fresh.PSObject.Properties.Name)
    $row = [pscustomobject]@{ n = $n; title = $(if ($names -contains 'title') { [string]$fresh.title } else { '' }); unblocks = 0; priority = 0
        checkin_minutes = $(if ($names -contains 'checkin_minutes') { [int]$fresh.checkin_minutes } else { 0 }); difficulty = $(if ($names -contains 'difficulty') { [string]$fresh.difficulty } else { 'low' }) }
    $null = Start-QueueSlotProcess -RepoRoot $RepoRoot -StateRoot $StateRoot -Repository $Repository -Row $row -StartBranch $StartBranch -NoPublish:$NoPublish -Handover park
    return "stopped run $($fresh.run_id); its hand-over keeps the work on a recovery branch"
}

function Invoke-QueueRunBudget {
    <# One minute of the budget for one slot run (see the file header). Returns Action (none | warned |
       decided | grace | stopped | stop-failed) and Detail. Judge, StopRun and Nudge replace the real
       judgment, stop and live-channel delivery (the self-test). #>
    param(
        [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Repository, $Config = $null,
        [Parameter(Mandatory)]$Record, $Health = $null, [datetime]$Now = (Get-Date), [string]$RepoRoot = '', [string]$Target = 'main',
        [scriptblock]$Judge = $null, [scriptblock]$StopRun = $null, [scriptblock]$Nudge = $null, [scriptblock]$Clock = { Get-Date }
    )
    if ($PSBoundParameters.ContainsKey('Now') -and -not $PSBoundParameters.ContainsKey('Clock')) { $Clock = { $Now }.GetNewClosure() }
    $Now = & $Clock
    $none = { param($d) [pscustomobject]@{ Action = 'none'; Detail = $d; Status = $null } }
    $n = [int]$Record.issue
    $fresh = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n
    if ($null -eq $fresh -or [string]$fresh.run_id -ne [string]$Record.run_id) { return (& $none 'slot ownership changed') }
    $Record = $fresh
    $names = @($Record.PSObject.Properties.Name)
    $phase = if ($names -contains 'phase') { [string]$Record.phase } else { '' }
    if ($phase -ne 'agent') { return (& $none "phase '$phase' is never interrupted") }
    if ($names -contains 'handover' -and $Record.handover) { return (& $none 'hand-over in progress') }
    $policy = Get-QueueRunBudgetPolicyForRecord -Config $Config -Record $Record
    if (-not $policy.Enabled) { return (& $none 'budget disabled') }
    $runId = [string]$Record.run_id
    $set = {
        param([hashtable]$f)
        # A judgment/stop can outlive this run. Never write its budget into its successor.
        try { Update-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n -Fields $f -Now $Now -ExpectRunId $runId }
        catch { if (Test-QueueStopClaimedError $_) { return }; throw }
        foreach ($k in $f.Keys) { $Record | Add-Member -NotePropertyName $k -NotePropertyValue $f[$k] -Force }
    }

    # The last meaningful change: the diff outside scratch and screenshots moved (Get-QueueWorktreeActivity).
    if ($null -ne $Health -and $Health.PSObject.Properties.Name -contains 'fingerprint' -and $Health.fingerprint) {
        $seen = if ($names -contains 'budget_fingerprint') { [string]$Record.budget_fingerprint } else { '' }
        if ([string]$Health.fingerprint -ne $seen) {
            $f = @{ budget_fingerprint = [string]$Health.fingerprint }
            if ($seen -or [string]$Health.fingerprint -ne 'clean') { $f['budget_last_change'] = $Now.ToString('o') }
            & $set $f
        }
    }
    $status = Get-QueueRunBudgetStatus -Record $Record -Policy $policy -Now $Now
    if ($status.level -eq 'ok') { return [pscustomobject]@{ Action = 'none'; Detail = 'within budget'; Status = $status } }

    if ($null -eq $Nudge) {
        $Nudge = { param($rec, $text) Add-QueueHostRefinement -StatePath (Get-QueueRefinementStatePath -RunRoot $StateRoot -RunId ([string]$rec.run_id)) -Text $text }
    }
    $say = { param($text) $ok = $false; try { $ok = [bool](& $Nudge $Record $text) } catch { $ok = $false }; return $ok }
    $comment = {
        param($text)
        try { Add-QueueIssueComment -Repository $Repository -Number $n -Body ("<!-- $script:QueueMarkerPrefix-budget run=$runId -->`n" + $text) }
        catch { Write-Warning "Could not comment on #${n}: $($_.Exception.Message)" }
    }
    $log = {
        param($kind, $detail)
        Add-QueueLedger -StateRoot $StateRoot -Record ([ordered]@{ kind = $kind; issue = $n; run = $runId; active_min = $status.active; deadline_min = $status.deadline; detail = $detail })
        Add-QueueTaskNote -StateRoot $StateRoot -IssueNumber $n -Text ("budget {0} at {1:0.#}/{2:0.#} active min: {3}" -f ($kind -replace '^budget-', ''), $status.active, $status.deadline, $detail)
        Write-Host ("{0:HH:mm:ss} #{1} time budget ({2:0.#}/{3:0.#} active min): {4}" -f $Now, $n, $status.active, $status.deadline, $detail)
    }
    $limitText = "At $('{0:0.#}' -f $status.deadline) active minutes the queue stops this run and keeps your work for a hand-over."

    # ---- The limit: a controlled stop (a running tool command gets a short grace to finish first).
    if ($status.level -eq 'over') {
        if ($status.stage -in @('stopping', 'stop-failed')) { return [pscustomobject]@{ Action = 'none'; Detail = "already $($status.stage)"; Status = $status } }
        $tool = @()
        if ($null -ne $Health) {
            $tool = @(@($Health.processes) | Where-Object { $_.name -notmatch $script:QueueBudgetShellPattern -and $_.name -notmatch '^(claude|codex)' } | Sort-Object minutes -Descending | Select-Object -First 1)
        }
        $graceEnd = $status.deadline + [double]$policy.FinishGraceMinutes
        if ($tool.Count -gt 0 -and $status.active -lt $graceEnd) {
            if ($names -notcontains 'budget_grace_at' -or -not [string]$Record.budget_grace_at) {
                $null = & $say ("Queue time budget: the limit of {0:0.#} active minutes is reached. The command now running ({1}) may finish; the run stops at {2:0.#} min at the latest. Do not start anything new: write your report now." -f $status.deadline, $tool[0].name, $graceEnd)
                & $set @{ budget_grace_at = $Now.ToString('o') }
                & $log 'budget-grace' "limit reached while $($tool[0].name) runs; it may finish until $('{0:0.#}' -f $graceEnd) min"
                return [pscustomobject]@{ Action = 'grace'; Detail = "waiting for $($tool[0].name)"; Status = $status }
            }
            return [pscustomobject]@{ Action = 'none'; Detail = "grace: $($tool[0].name) still runs"; Status = $status }
        }
        $why = ("over its time budget: {0:0.#} active min of {1:0.#} ({2}{3})" -f $status.active, $status.deadline, $status.source, $(if ($status.extensions) { ", after $($status.extensions) extension(s)" } else { '' }))
        $attempts = if ($names -contains 'budget_stop_attempts') { [int]$Record.budget_stop_attempts } else { 0 }
        try {
            $Now = & $Clock
            $fresh = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n
            if ($null -eq $fresh -or [string]$fresh.run_id -ne $runId -or [string]$fresh.phase -ne 'agent') { return (& $none 'slot changed before deadline stop') }
            $Record = $fresh
            $outcome = if ($null -ne $StopRun) { [string](& $StopRun $Record $why '' '') }
            else { throw 'no stop path (the watcher passes one)' }
            if ($outcome -like 'not stopped*') { & $log 'budget-stop' $outcome; return [pscustomobject]@{ Action = 'none'; Detail = $outcome; Status = $status } }
            & $set @{ budget_stage = 'stopping'; budget_stopped_at = $Now.ToString('o') }
            & $log 'budget-stop' "$why; $outcome"
            return [pscustomobject]@{ Action = 'stopped'; Detail = $outcome; Status = $status }
        }
        catch {
            $attempts++
            $stage = if ($attempts -ge 3) { 'stop-failed' } else { $status.stage }
            & $set @{ budget_stop_attempts = $attempts; budget_stage = $stage; budget_stop_error = $_.Exception.Message }
            & $log 'budget-stop-failed' "attempt $attempts`: $($_.Exception.Message)"
            if ($stage -eq 'stop-failed') { & $comment "**Over its time budget, but the queue could not stop the run** ($why): $($_.Exception.Message). The owner should stop it (``Supervise-AgentQueue.ps1 stop-now``)." }
            return [pscustomobject]@{ Action = 'stop-failed'; Detail = $_.Exception.Message; Status = $status }
        }
    }

    # ---- The decision point: one mandatory budget judgment (or the coded fallback).
    if ($status.level -eq 'decide' -and $status.stage -in @('', 'warned', 'judging')) {
        $prior = @(Get-QueueEvents -StateRoot $StateRoot | Where-Object { [string]$_.type -eq 'budget' -and [string]$_.run -eq $runId }).Count
        $canExtend = $status.extensions -lt [int]$policy.MaxExtensions
        $allowed = @('nudge') + $(if ($canExtend) { @('extend') } else { @() }) + @('park_ready', 'park_blocked')
        $decision = $null
        $event = $null
        $why = ''
        $worktree = if ($names -contains 'worktree') { [string]$Record.worktree } else { '' }
        $events = if ($names -contains 'events') { [string]$Record.events } else { '' }
        if ($status.stage -eq 'judging') {
            $event = Get-QueueEvent -StateRoot $StateRoot -Id ([string]$Record.budget_event)
            $received = Receive-QueueJudgmentAsync -EventId ([string]$Record.budget_event)
            if (-not $received.Ready) { return [pscustomobject]@{ Action = 'pending'; Detail = 'budget judgment running; deadline stands'; Status = $status } }
            $decision = $received.Decision
            $why = 'judgment unavailable or interrupted; deadline stands'
        }
        elseif ($prior -lt [int]$policy.MaxJudgmentsPerRun) {
            $activity = Get-QueueRunActivity -EventsPath $events
            $evidence = Format-QueueBudgetEvidence -Record $Record -Health $Health -Status $status -Activity $activity -Criteria (Get-QueueTaskCriteria -Worktree $worktree) -Now $Now
            $summary = ("Time budget decision for #{0}: {1:0.#} active implementer minutes of {2:0.#} ({3}). Decide: nudge it to finish the original scope, extend ONCE (at most {4:0.#} min) for a concrete remaining step, or park it (its work is kept). Activity is not progress." -f
                $n, $status.active, $status.max, $status.source, $policy.ExtensionMinutes)
            $event = New-QueueEvent -StateRoot $StateRoot -Type 'budget' -Issues @($n) -Summary $summary -Details '' -Allowed $allowed -Signature "budget:$($policy.Difficulty)" -RunId $runId
            try {
                $decision = if ($null -ne $Judge) { & $Judge $event $evidence }
                elseif ((Get-QueueJudgmentSettings -Config $Config).Enabled) {
                    Start-QueueJudgmentAsync -StateRoot $StateRoot -Config $Config -Event $event -RepoRoot $(if ($worktree) { $worktree } else { $RepoRoot }) -Target $Target -Extra $evidence -Role 'budget'
                    & $set @{ budget_stage = 'judging'; budget_event = [string]$event.id }
                    return [pscustomobject]@{ Action = 'pending'; Detail = 'budget judgment started; deadline stands'; Status = $status }
                }
            }
            catch { $decision = $null; $why = $_.Exception.Message }
            if ($null -ne $decision -and $null -ne $Judge) {
                # A stand-in judge is validated like a real one.
                $refusal = Test-QueueDecision -Decision $decision -Event (Get-QueueEvent -StateRoot $StateRoot -Id $event.id)
                if ($refusal) { $null = Set-QueueEventState -StateRoot $StateRoot -Id $event.id -State 'refused' -Fields @{ decision = $decision; outcome = "refused: $refusal" }; $why = $refusal; $decision = $null }
            }
            if ($null -eq $decision) {
                $current = Get-QueueEvent -StateRoot $StateRoot -Id $event.id
                if (-not $why) { $why = [string]$current.outcome }
                if (-not $why) { $why = 'no decision' }
                if ([string]$current.state -in @('pending', 'claimed')) { $null = Set-QueueEventState -StateRoot $StateRoot -Id $event.id -State 'failed' -Fields @{ outcome = $why } }
            }
            if ($null -ne $decision) { $null = Set-QueueEventState -StateRoot $StateRoot -Id $event.id -State 'executing' }
        }
        else { $why = "cap of $($policy.MaxJudgmentsPerRun) budget judgment(s) for this run reached" }

        # A judgment is advisory until the watcher checks current ownership and time again.
        $fresh = Get-QueueSlotRecord -StateRoot $StateRoot -IssueNumber $n
        if ($null -eq $fresh -or [string]$fresh.run_id -ne $runId -or [string]$fresh.phase -ne 'agent') { return (& $none 'late judgment discarded: slot changed or left implementation') }
        $Now = & $Clock
        $Record = $fresh
        $status = Get-QueueRunBudgetStatus -Record $Record -Policy $policy -Now $Now
        if ($status.level -eq 'over') {
            return Invoke-QueueRunBudget -StateRoot $StateRoot -Repository $Repository -Config $Config -Record $Record -Health $Health -Clock $Clock -RepoRoot $RepoRoot -Target $Target -StopRun $StopRun -Nudge $Nudge
        }
        $action = if ($null -ne $decision) { [string]$decision.action } else { 'fallback' }
        $dget = { param($k) if ($null -ne $decision -and $null -ne $decision.PSObject.Properties[$k]) { $decision.$k } else { $null } }
        $brief = [string](& $dget 'brief')
        $reason = [string](& $dget 'reason')
        $outcome = ''
        $stage = 'decided'
        switch ($action) {
            'extend' {
                $asked = 0.0
                try { $asked = [double](& $dget 'extension_minutes') } catch { $asked = 0.0 }
                $minutes = [Math]::Min([double]$policy.ExtensionMinutes, [Math]::Max(1.0, $asked))
                $newDeadline = $status.deadline + $minutes
                & $set @{ budget_extension_min = ($status.extension + $minutes); budget_extensions = ($status.extensions + 1); budget_extension_step = $brief }
                $sent = & $say ("Queue time budget: ONE extension of {0:0.#} active minutes is granted (new limit {1:0.#} min) for this remaining step only:`n`n{2}`n`nThere is no further extension. Finish that step, then report; at the new limit the run stops and its work is kept for a hand-over." -f $minutes, $newDeadline, $brief)
                $outcome = ("extended once by {0:0.#} min to {1:0.#} active min for: {2}{3}" -f $minutes, $newDeadline, $brief, $(if ($sent) { '' } else { ' (worker message not delivered)' }))
                & $comment ("**Time budget extended once** ({0:0.#} of {1:0.#} active min used, {2}): +{3:0.#} min, new limit {4:0.#} min.`n`nRemaining step: {5}`n`n_Why (judgment):_ {6}" -f $status.active, $status.max, $status.source, $minutes, $newDeadline, $brief, $reason)
            }
            'nudge' {
                $sent = & $say ($brief + "`n`n(Queue time budget: $('{0:0.#}' -f $status.active) of $('{0:0.#}' -f $status.deadline) active minutes used. $limitText)")
                $outcome = "nudged to finish$(if ($sent) { '' } else { ' (not delivered: no open live channel)' })"
                & $comment ("**Time budget check** ({0:0.#} of {1:0.#} active min, {2}): the worker was told to finish the original scope; the run stops at {1:0.#} min and keeps its work.`n`n_Why (judgment):_ {3}" -f $status.active, $status.deadline, $status.source, $reason)
            }
            { $_ -in @('park_ready', 'park_blocked') } {
                $label = if ($action -eq 'park_blocked') { 'agent:blocked' } else { '' }
                $question = [string](& $dget 'question')
                $stopWhy = "parked at its time budget decision ({0:0.#} active min): {1}" -f $status.active, $reason
                try {
                    $done = if ($null -ne $StopRun) { [string](& $StopRun $Record $stopWhy $label $question) } else { throw 'no stop path (the watcher passes one)' }
                    $outcome = "parked by judgment: $done"
                    if ($done -notlike 'not stopped*') { $stage = 'stopping' }
                }
                catch { $outcome = "park refused at execution ($($_.Exception.Message)); the deadline stands" }
            }
            default {
                # The coded fallback: judgment off, no account, refused, failed or capped. Never extends.
                $sent = & $say ("Queue time budget: you have worked {0:0.#} of {1:0.#} active minutes on this run ({2}). Screenshots, exports, scratch files and repeated test sessions do not extend it. Finish the original scope now and report; record any missing evidence in limitations. {3}" -f
                        $status.active, $status.deadline, $status.source, $limitText)
                $outcome = "fallback nudge ($(if ($why) { $why } else { 'no decision' }))$(if ($sent) { '' } else { '; not delivered: no open live channel' })"
                & $comment ("**Time budget check** ({0:0.#} of {1:0.#} active min, {2}): no budget judgment ({3}); the worker was told to finish, and the run stops at {1:0.#} min and keeps its work." -f
                    $status.active, $status.deadline, $status.source, $(if ($why) { $why } else { 'no decision' }))
            }
        }
        if ($null -ne $event -and $null -ne $decision) { Complete-QueueEvent -StateRoot $StateRoot -Id $event.id -Outcome $outcome }
        & $set @{ budget_stage = $stage; budget_decided_at = $Now.ToString('o'); budget_decision = $action }
        & $log 'budget-decision' "$action`: $outcome"
        return [pscustomobject]@{ Action = $(if ($stage -eq 'stopping') { 'stopped' } else { 'decided' }); Detail = "$action`: $outcome"; Status = $status }
    }

    # ---- The warning: a coded nudge, once per run.
    if ($status.level -eq 'warn' -and -not $status.stage) {
        $sent = & $say ("Queue time budget: {0:0.#} of {1:0.#} active minutes used on this run ({2}). Activity is not progress: screenshots, exports, scratch files and repeated test sessions do not extend it. Focus on finishing the original scope; record any missing evidence in limitations. At {3:0.#} min the queue decides whether to nudge, extend once or hand the task over. {4}" -f
                $status.active, $status.max, $status.source, $status.decide, $limitText)
        & $set @{ budget_stage = 'warned'; budget_warned_at = $Now.ToString('o') }
        & $log 'budget-warn' "warned$(if ($sent) { '' } else { ' (not delivered: no open live channel)' })"
        return [pscustomobject]@{ Action = 'warned'; Detail = 'warned'; Status = $status }
    }
    return [pscustomobject]@{ Action = 'none'; Detail = "$($status.level), stage $($status.stage)"; Status = $status }
}
