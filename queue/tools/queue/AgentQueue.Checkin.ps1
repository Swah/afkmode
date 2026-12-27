Set-StrictMode -Version Latest

# Check-ins on running tasks. Two layers:
#  - a coded health read every minute, no tokens: the runner heartbeat (status.json), the run's
#    processes with their runtimes, a loop signal from the worker's events, and what the task is
#    actually producing in its worktree (diff and recently written files). That last one matters:
#    agents that drive test sessions through their own subagents write nothing to the top-level event
#    log for long stretches while they are busy (three "silent" tasks were once all working).
#  - judgment check-ins on a schedule (Get-QueueCheckinDue, a pure function of state, health and
#    time, so the self-test can drive it without waiting): every T minutes (`checkin_minutes`, else
#    30 for low and 60 for high difficulty), backing off T, 2T, 4T... while the task makes real
#    progress, back to T when it does not, always at 4T elapsed (the ceiling), and early when a
#    coded signal is ambiguous. Identical signals in several slots become one incident.
# Neither layer bounds a run that is busy forever: that is the time budget (AgentQueue.Budget.ps1),
# which the check-in pass runs first for every slot, whatever the judgment settings and caps.

# Paths that are evidence, not progress: scratch, run folders, builds, the import cache and
# screenshots. Writing them shows a worker is busy; it never counts as a change of the task's diff.
function Get-QueueEvidencePathPattern {
    <# The built-in evidence paths, plus Patterns.EvidenceDirs (project-relative folders) for images and recordings. #>
    $pattern = '^(\.agent-scratch|\.agent-run|build|\.godot)/|(^|/)screenshots?/'
    foreach ($dir in @(Get-QueuePatternSetting 'EvidenceDirs' @())) {
        $clean = ([string]$dir -replace '\\', '/').Trim('/')
        if ($clean) { $pattern += '|^' + [regex]::Escape($clean) + '/.*\.(png|jpe?g|webp|gif|mp4|webm)$' }
    }
    return $pattern
}

function Get-QueueMeaningfulChange {
    <# The worktree's diff outside scratch and screenshots: a fingerprint ('clean' when there is
       none), a one-line stat, and how many evidence files were left out. Hash dirty files so
       same-size edits also update the last meaningful change. #>
    param([Parameter(Mandatory)][string]$Worktree)
    # A read only: no optional index refresh, so a watcher killed mid-read leaves no index.lock behind.
    $status = Invoke-QueueGit -RepoRoot $Worktree -Arguments @('--no-optional-locks', 'status', '--porcelain', '--untracked-files=all')
    if ($status.ExitCode -ne 0) { return [pscustomobject]@{ Fingerprint = ''; Stat = 'git status failed'; Files = 0; Evidence = 0; Paths = @() } }
    $kept = New-Object System.Collections.Generic.List[string]
    $paths = New-Object System.Collections.Generic.List[string]
    $evidence = 0
    $evidencePattern = Get-QueueEvidencePathPattern
    foreach ($line in @(([string]$status.Output) -split "`r?`n" | Where-Object { $_.Trim() })) {
        # Invoke-Native trims the first line, so the two-letter code may have lost its leading blank.
        $m = [regex]::Match($line, '^\s*(\S{1,2})\s+(.+)$')
        if (-not $m.Success) { continue }
        $path = $m.Groups[2].Value
        if ($path -match ' -> ') { $path = ($path -split ' -> ')[-1] }
        $path = $path.Trim('"') -replace '\\', '/'
        if ($path -match $evidencePattern) { $evidence++; continue }
        $content = ''
        try { $full = Join-Path $Worktree $path; if (Test-Path -LiteralPath $full -PathType Leaf) { $content = (Get-FileHash -LiteralPath $full -Algorithm SHA256).Hash } } catch { }
        $kept.Add(('{0} {1} {2}' -f $m.Groups[1].Value, $path, $content))
        $paths.Add($path)
    }
    $added = 0; $deleted = 0
    $num = Invoke-QueueGit -RepoRoot $Worktree -Arguments @('--no-optional-locks', 'diff', '--numstat', 'HEAD')
    if ($num.ExitCode -eq 0) {
        foreach ($line in @(([string]$num.Output) -split "`r?`n" | Where-Object { $_.Trim() })) {
            $p = $line -split "`t"
            if ($p.Count -lt 3 -or (($p[2] -replace '\\', '/') -match $evidencePattern)) { continue }
            $kept.Add("n $line")
            if ($p[0] -match '^\d+$') { $added += [int]$p[0] }
            if ($p[1] -match '^\d+$') { $deleted += [int]$p[1] }
        }
    }
    $fingerprint = 'clean'
    if ($paths.Count -gt 0) {
        $sha = [Security.Cryptography.SHA1]::Create()
        try { $fingerprint = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($kept.ToArray() -join "`n"))) | Select-Object -First 8 | ForEach-Object { $_.ToString('x2') }) }
        finally { $sha.Dispose() }
    }
    $stat = '{0} file(s) changed outside scratch/screenshots, +{1} -{2} lines{3}' -f $paths.Count, $added, $deleted, $(if ($evidence) { "; $evidence scratch/screenshot file(s) ignored" } else { '' })
    return [pscustomobject]@{ Fingerprint = $fingerprint; Stat = $stat; Files = $paths.Count; Evidence = $evidence; Paths = @($paths.ToArray() | Select-Object -First 20) }
}

function Get-QueueWorktreeActivity {
    <# The newest write under the worktree's scratch and run folders (test sessions, logs,
       evidence), and the fingerprint of its meaningful diff (Get-QueueMeaningfulChange): a stream of
       screenshots or scratch files changes the write time, never the fingerprint. Bounded: at most
       MaxFiles files are looked at. #>
    param([Parameter(Mandatory)][string]$Worktree, [int]$MaxFiles = 4000)
    $newest = [datetime]::MinValue
    $count = 0
    foreach ($sub in (@('.agent-scratch', '.agent-run') + @(Get-QueuePatternSetting 'EvidenceDirs' @() | ForEach-Object { ([string]$_).Replace('/', '\') }))) {
        $root = Join-Path $Worktree $sub
        if (-not (Test-Path -LiteralPath $root)) { continue }
        try {
            foreach ($file in [IO.Directory]::EnumerateFiles($root, '*', [IO.SearchOption]::AllDirectories)) {
                if (++$count -gt $MaxFiles) { break }
                $t = [IO.File]::GetLastWriteTimeUtc($file)
                if ($t -gt $newest) { $newest = $t }
            }
        }
        catch { }   # a profile folder past MAX_PATH or a file in use: skip, this is a hint only
    }
    $change = Get-QueueMeaningfulChange -Worktree $Worktree
    return [pscustomobject]@{ NewestWriteUtc = $(if ($newest -eq [datetime]::MinValue) { $null } else { $newest }); Fingerprint = $change.Fingerprint; DiffStat = $change.Stat }
}

# The tool-event reader must tolerate empty or incomplete JSON objects. Under StrictMode,
# .PSObject.Properties.Name can throw when a tool_input is {} (a valid tool call).

function Get-QueueRecentToolCalls {
    <# The worker's last tool calls (command or tool name), from Claude or Codex event lines. #>
    param([string]$EventsPath, [int]$Count = 30, [int]$TailLines = 400)
    if (-not $EventsPath -or -not (Test-Path -LiteralPath $EventsPath)) { return @() }
    $calls = New-Object System.Collections.Generic.List[string]
    foreach ($line in @(Read-QueueEventsTail -Path $EventsPath -Tail $TailLines)) {
        if ($line -notmatch 'tool_use|command_execution|function_call') { continue }
        try { $e = $line | ConvertFrom-Json } catch { continue }
        if ($null -ne $e.PSObject.Properties['message'] -and $null -ne $e.message -and $null -ne $e.message.PSObject.Properties['content']) {
            foreach ($block in @($e.message.content)) {
                if ($null -eq $block -or $null -eq $block.PSObject.Properties['type'] -or [string]$block.type -ne 'tool_use') { continue }
                $blockName = if ($null -ne $block.PSObject.Properties['name']) { [string]$block.name } else { 'tool' }
                $toolInput = if ($null -ne $block.PSObject.Properties['input']) { $block.input } else { $null }
                $what = if ($null -ne $toolInput -and $null -ne $toolInput.PSObject.Properties['command']) { [string]$toolInput.command }
                elseif ($null -ne $toolInput -and $null -ne $toolInput.PSObject.Properties['file_path']) { "$blockName $($toolInput.file_path)" }
                else { $blockName }
                $calls.Add(("{0}: {1}" -f $blockName, $what))
            }
            continue
        }
        if ($null -ne $e.PSObject.Properties['item'] -and $null -ne $e.item -and $null -ne $e.item.PSObject.Properties['type'] -and [string]$e.item.type -eq 'command_execution' -and [string]$e.type -eq 'item.started') {
            if ($null -ne $e.item.PSObject.Properties['command']) { $calls.Add(('shell: {0}' -f [string]$e.item.command)) }
        }
    }
    return @($calls.ToArray() | Select-Object -Last $Count)
}

function Get-QueueLoopSignal {
    <# The same command repeated: the most frequent of the last calls, when it is at least Repeat
       times and half of them. Returns the command or ''. #>
    param([string[]]$Calls = @(), [int]$Repeat = 5)
    if (@($Calls).Count -lt $Repeat) { return '' }
    $top = @($Calls | Group-Object | Sort-Object Count -Descending | Select-Object -First 1)
    if ($top.Count -eq 0) { return '' }
    if ($top[0].Count -ge $Repeat -and $top[0].Count * 2 -ge @($Calls).Count) { return [string]$top[0].Name }
    return ''
}

function Get-QueueRunHealth {
    <# Coded health of one slot's current run. No tokens. #>
    param([Parameter(Mandatory)]$Record, [datetime]$Now = (Get-Date), [object[]]$Snapshot = $null, [int]$LoopRepeat = 5,
        # The supervisor's status: local state only, no events tail, no worktree scan.
        [switch]$Light)
    $get = { param($n) if ($null -ne $Record.PSObject.Properties[$n]) { $Record.$n } else { $null } }
    $events = [string](& $get 'events')
    $status = $null
    if ($events) { $status = Read-QueueJson -Path (Join-Path (Split-Path -Parent $events) 'status.json') }
    $sget = { param($n) if ($null -ne $status -and $null -ne $status.PSObject.Properties[$n]) { $status.$n } else { $null } }
    $minutes = { param($t) if ($t) { [Math]::Round(($Now.ToUniversalTime() - ([datetime]$t).ToUniversalTime()).TotalMinutes, 1) } else { $null } }
    $processes = @()
    $tracked = [string](& $sget 'run_processes')
    if ($tracked) {
        if ($null -eq $Snapshot) { try { $Snapshot = Get-QueueProcessSnapshot } catch { $Snapshot = @() } }
        $byId = @{}
        foreach ($p in @($Snapshot)) { $byId[[int]$p.Id] = $p }
        foreach ($m in [regex]::Matches($tracked, '([^,()]+?) \((\d+)\)')) {
            $p = $byId[[int]$m.Groups[2].Value]
            if ($null -eq $p -or $null -eq $p.Created) { continue }
            $processes += [pscustomobject]@{ pid = [int]$p.Id; name = [string]$p.Name; minutes = [Math]::Round(($Now - [datetime]$p.Created).TotalMinutes, 1)
                command = $(if ($p.Command.Length -gt 200) { $p.Command.Substring(0, 200) } else { [string]$p.Command }) }
        }
    }
    $calls = @()
    if (-not $Light) { $calls = @(Get-QueueRecentToolCalls -EventsPath $events) }
    $activity = $null
    $worktree = [string](& $get 'worktree')
    if (-not $Light -and $worktree -and (Test-Path -LiteralPath $worktree)) { $activity = Get-QueueWorktreeActivity -Worktree $worktree }
    $quiet = & $minutes (& $sget 'last_output')
    $writeQuiet = $null
    if ($null -ne $activity -and $null -ne $activity.NewestWriteUtc) { $writeQuiet = [Math]::Round(($Now.ToUniversalTime() - $activity.NewestWriteUtc).TotalMinutes, 1) }
    return [pscustomobject]@{
        issue = [int](& $get 'issue'); phase = [string](& $get 'phase'); heartbeat_min = (& $minutes (& $sget 'updated')); agent_alive = (& $sget 'agent_alive')
        quiet_min = $quiet; worktree_write_min = $writeQuiet; host_phase = [string](& $sget 'host_phase')
        processes = @($processes); calls = $calls; loop = (Get-QueueLoopSignal -Calls $calls -Repeat $LoopRepeat)
        fingerprint = $(if ($null -ne $activity) { $activity.Fingerprint } else { '' }); diffstat = $(if ($null -ne $activity) { $activity.DiffStat } else { '' })
    }
}

function Get-QueueStatusReport {
    <# What `Supervise-AgentQueue.ps1 status` prints: one row per slot record, then the watcher.
       Status once gave no answer for over 2 minutes while stop and stop-now answered at once.
       It read each slot's events tail with Get-Content -Tail (minutes on a 43 MB file), took a WMI process snapshot per slot with no timeout, and ran
       git status, git diff and file hashing in every slot's worktree. Now it reads local state only:
       the slot records, each run's status.json, and the health the watcher keeps in the slot record
       every minute (health_*: the worktree diff, the last write, the loop signal). It runs no git and
       reads no events file. The optional reads that remain (one process snapshot for every slot, the
       pending-event count) share one deadline, DeadlineSeconds from the start of the call: what is
       not done by then is reported as skipped, so the whole command is bounded. #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)]$Config, [double]$DeadlineSeconds = 4, [datetime]$Now = (Get-Date))
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $left = { [Math]::Max(0.0, $DeadlineSeconds - $clock.Elapsed.TotalSeconds) }
    $skipped = New-Object System.Collections.Generic.List[string]
    $records = @(Get-QueueSlotRecords -StateRoot $StateRoot)
    $snapshot = @()
    if (@($records | Where-Object { $_.PSObject.Properties.Name -contains 'events' }).Count -gt 0) {
        # One snapshot for every row, on a worker thread so the deadline holds even if WMI hangs.
        $probe = { param($seconds) Get-QueueProcessSnapshot -TimeoutSeconds $seconds }
        $snapshot = Invoke-QueueBounded -Seconds (& $left) -Action $probe -Argument ([int][Math]::Max(1, [Math]::Floor((& $left))))
        if ($null -eq $snapshot) { $snapshot = @(); $skipped.Add('process list (time limit)') }
    }
    $rows = @()
    foreach ($record in $records) {
        $health = Get-QueueRunHealth -Record $record -Snapshot $snapshot -Light -Now $Now
        $alive = Test-QueueSlotRunning -Record $record
        $names = @($record.PSObject.Properties.Name)
        $get = { param($n) if ($names -contains $n) { $record.$n } else { '' } }
        # The watcher's own health of this run (worktree scan, events tail), at most a few minutes old.
        $healthAt = [string](& $get 'health_at')
        $healthAge = $null
        if ($healthAt) { try { $healthAge = [Math]::Round(($Now - [datetime]$healthAt).TotalMinutes, 1) } catch { } }
        if ($null -ne $healthAge) {
            $w = & $get 'health_write_min'
            if ($null -ne $w -and [string]$w -ne '') { $health.worktree_write_min = [Math]::Round([double]$w + $healthAge, 1) }
        }
        $budget = Get-QueueRunBudgetStatus -Record $record -Policy (Get-QueueRunBudgetPolicyForRecord -Config $Config -Record $record) -Now $Now
        $runState = Get-QueueRunState -Record $record -Health $health -Budget $budget -Alive $alive
        $phase = [string](& $get 'phase')
        $reason = switch ($budget.level) {
            'warn' { "past the warning at $($budget.warn) active min" }
            'decide' { "past the decision point at $($budget.decide) active min (decision: $(if ($budget.decision) { $budget.decision } else { 'pending' }))" }
            'over' { "past its limit of $($budget.deadline) active min ($(if ($budget.stage) { $budget.stage } else { 'stopping at the next tick' }))" }
            default { '' }
        }
        $signal = Get-QueueHealthSignal -Health $health
        if (-not $signal -and [string](& $get 'health_signal') -and $null -ne $healthAge -and $healthAge -le 5) { $signal = [string](& $get 'health_signal') }
        $stepSince = [string](& $get 'step_since')
        $rows += [ordered]@{ issue = [int]$record.issue; state = $runState; phase = $phase; alive = $alive
            step = [string](& $get 'step'); step_detail = [string](& $get 'step_detail')
            step_min = $(if ($stepSince) { [Math]::Round(($Now - [datetime]$stepSince).TotalMinutes, 1) } else { $null })
            recent_steps = @(@(& $get 'steps') | Where-Object { $null -ne $_ -and $_ -ne '' } | Select-Object -Last 4 | ForEach-Object { '{0}{1} {2}s' -f $_.step, $(if ($_.detail) { " ($($_.detail))" } else { '' }), $_.seconds })
            reuse = $(if ([string](& $get 'reuse_why')) { 'worktree {0}, diff {1}, session {2}: {3}' -f (& $get 'reuse_worktree'), (& $get 'reuse_diff'), (& $get 'reuse_session'), (& $get 'reuse_why') } else { '' })
            account = (& $get 'account'); started = (& $get 'started')
            active_min = $budget.active; budget_min = $budget.deadline; budget_source = $budget.source; budget_level = $budget.level; budget_reason = $reason
            budget_stage = $budget.stage; extensions = $budget.extensions; minutes_left = $budget.remaining
            last_meaningful_change = $budget.last_change
            awaiting_validation = ($phase -in @('gates', 'map-proof', 'review', 'commit', 'publish', 'handover-gates', 'handover-review'))
            preserved = ([bool](& $get 'handover') -and $phase -in @('handover-sync', 'handover-gates', 'handover-review'))
            stopped_by = (& $get 'handover_reason')
            intervention_reason = (& $get 'handover_detail'); stopped_active_min = (& $get 'handover_active_min'); stopped_budget_min = (& $get 'handover_deadline_min')
            quiet_min = $health.quiet_min; worktree_write_min = $health.worktree_write_min; heartbeat_min = $health.heartbeat_min
            signal = $signal; diff = [string](& $get 'health_diff'); health_age_min = $healthAge
            processes = @($health.processes | ForEach-Object { '{0} {1} {2}min' -f $_.pid, $_.name, $_.minutes }) }
    }
    $watcher = Read-QueueJson -Path (Get-QueueWatcherStatePath -StateRoot $StateRoot)
    $running = Test-QueueWatcherRunning -StateRoot $StateRoot
    $wget = { param($n) if ($null -ne $watcher -and $watcher.PSObject.Properties.Name -contains $n) { $watcher.$n } else { $null } }
    $updated = [string](& $wget 'updated')
    # Pending judgment events: small local files, counted while the deadline allows.
    $pending = $null
    try {
        $pending = 0
        foreach ($f in @(Get-ChildItem -LiteralPath (Get-QueueEventsRoot -StateRoot $StateRoot) -Filter 'ev-*.json' -ErrorAction SilentlyContinue)) {
            if ((& $left) -le 0) { $pending = $null; $skipped.Add('pending events (time limit)'); break }
            $e = Read-QueueJson -Path $f.FullName
            if ($null -ne $e -and [string]$e.state -in @('pending', 'claimed', 'decided', 'executing')) { $pending++ }
        }
    }
    catch { $pending = $null; $skipped.Add("pending events ($($_.Exception.Message))") }
    $waits = Read-QueueWatcherDeferred -StateRoot $StateRoot -Now $Now
    $summary = [ordered]@{
        watcher = $(if (-not $running) { 'not running (no watcher holds .agent-run\queue-host.lock): nothing is claimed until one starts' }
            elseif ($null -eq $watcher) { 'running (an older watcher: it writes no watcher.json)' }
            else { 'running: {0}' -f [string](& $wget 'state') })
        watcher_updated_min = $(if ($updated) { [Math]::Round(($Now - [datetime]$updated).TotalMinutes, 1) } else { $null })
        paused = (Test-Path (Join-Path $StateRoot 'PAUSE')); stopping = (Test-Path (Join-Path $StateRoot 'STOP_AFTER_CURRENT')); stop_now = (Test-Path (Join-Path $StateRoot 'STOP_NOW'))
        holds = @((Get-QueueHolds -StateRoot $StateRoot).Keys); pending_events = $pending
        cooldowns = @(Get-QueueCooldownLines -StateRoot $StateRoot -Now $Now)
        waiting = @($waits.Keys | Sort-Object | ForEach-Object { '#{0} until {1}: {2}' -f $_, [string]$waits[$_].until, [string]$waits[$_].reason })
        idle = $(if ($running) { & $wget 'idle' } else { $null })
        skipped = @($skipped.ToArray())
        seconds = [Math]::Round($clock.Elapsed.TotalSeconds, 1)
    }
    return [pscustomobject]@{ Rows = @($rows); Summary = $summary }
}

function Invoke-QueueBounded {
    <# Runs Action (with Argument) on a worker thread of this process and waits at most Seconds for
       it. Returns its output, or $null when it did not finish in time (the thread is asked to stop
       and left; status exits right after). Action must be self-contained: it runs in a new runspace
       that has this script's functions defined by name (Get-QueueProcessSnapshot and the like). #>
    param([double]$Seconds, [Parameter(Mandatory)][scriptblock]$Action, $Argument = $null)
    if ($Seconds -le 0) { return $null }
    $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($name in @('Get-QueueProcessSnapshot')) {
        $fn = Get-Command $name -CommandType Function -ErrorAction SilentlyContinue
        if ($null -ne $fn) { $iss.Commands.Add((New-Object Management.Automation.Runspaces.SessionStateFunctionEntry($name, $fn.Definition))) }
    }
    $ps = [PowerShell]::Create($iss)
    try {
        $null = $ps.AddScript($Action.ToString()).AddArgument($Argument)
        $async = $ps.BeginInvoke()
        if (-not $async.AsyncWaitHandle.WaitOne([int]([Math]::Ceiling($Seconds * 1000)))) {
            $null = $ps.BeginStop($null, $null)
            $ps = $null   # not disposed: Dispose would wait for the stuck call
            return $null
        }
        return @($ps.EndInvoke($async))
    }
    catch { return $null }
    finally { if ($null -ne $ps) { $ps.Dispose() } }
}

function Get-QueueHealthSignal {
    <# An ambiguous coded signal worth an early check-in, as a signature shared across slots
       (for incident grouping), or '' when the run looks fine. #>
    param([Parameter(Mandatory)]$Health, [double]$QuietMinutes = 20, [double]$ProcessMinutes = 45)
    if ($Health.loop) {
        $shape = ([string]$Health.loop -replace '\d+', '#') -replace '\s+', ' '
        return ('loop:' + $shape.Substring(0, [Math]::Min(80, $shape.Length)))
    }
    $long = @($Health.processes | Where-Object { $_.minutes -ge $ProcessMinutes -and $_.name -notmatch '^(conhost|node|cmd|powershell|pwsh|bash)\.exe$' -and $_.name -notmatch '^(claude|codex)' } |
            Sort-Object minutes -Descending | Select-Object -First 1)
    if ($long.Count -gt 0) { return ('long-process:' + $long[0].name.ToLowerInvariant()) }
    # Quiet only counts when the worktree is quiet too: subagent work writes files, not events.
    $quiet = $null -ne $Health.quiet_min -and $Health.quiet_min -ge $QuietMinutes
    $writesQuiet = $null -eq $Health.worktree_write_min -or $Health.worktree_write_min -ge $QuietMinutes
    if ($quiet -and $writesQuiet) { return ('quiet:' + ($(if ($Health.host_phase) { $Health.host_phase } else { 'unknown' }))) }
    return ''
}

function New-QueueCheckinState {
    param([Parameter(Mandatory)][int]$BaseMinutes, [Parameter(Mandatory)][datetime]$Started)
    return @{ base = $BaseMinutes; interval = $BaseMinutes; started = $Started.ToString('o'); next_due = $Started.AddMinutes($BaseMinutes).ToString('o')
        ceiling_done = $false; last_checkin = ''; last_fingerprint = ''; count = 0; last_early = '' }
}

function Get-QueueCheckinDue {
    <# Whether a check-in is due now, and why: scheduled | ceiling | early:<signal>. Pure. #>
    param([Parameter(Mandatory)][hashtable]$State, $Health = $null, [Parameter(Mandatory)][datetime]$Now, [string]$Signal = '')
    $started = [datetime]$State.started
    $base = [double]$State.base
    if (-not $State.ceiling_done -and ($Now - $started).TotalMinutes -ge 4 * $base) { return [pscustomobject]@{ Due = $true; Reason = 'ceiling' } }
    if ($Now -ge [datetime]$State.next_due) { return [pscustomobject]@{ Due = $true; Reason = 'scheduled' } }
    if ($Signal) {
        # Early check-ins at most once per half interval, so one stuck signal does not spend a call a minute.
        $lastEarly = if ($State.last_early) { [datetime]$State.last_early } else { [datetime]::MinValue }
        $lastAny = if ($State.last_checkin) { [datetime]$State.last_checkin } else { $started }
        if (($Now - $lastEarly).TotalMinutes -ge $base / 2 -and ($Now - $lastAny).TotalMinutes -ge [Math]::Min(10, $base / 2)) {
            return [pscustomobject]@{ Due = $true; Reason = "early:$Signal" }
        }
    }
    return [pscustomobject]@{ Due = $false; Reason = '' }
}

function Update-QueueCheckinState {
    <# After a check-in: back off (2x, capped at 4T) when the diff changed since the last one, back to
       T when it did not; a `continue` decision may set the next time itself. #>
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][datetime]$Now, [string]$Fingerprint = '', [string]$Reason = 'scheduled', [int]$NextMinutes = 0)
    $base = [double]$State.base
    $progress = $Fingerprint -and $State.last_fingerprint -and $Fingerprint -ne $State.last_fingerprint
    if (-not $State.last_fingerprint -and $Fingerprint -and $State.count -eq 0) { $progress = $true }
    $State.interval = if ($progress) { [Math]::Min(4 * $base, 2 * [double]$State.interval) } else { $base }
    if ($NextMinutes -gt 0) { $State.interval = [Math]::Min(4 * $base, [double]$NextMinutes) }
    $State.next_due = $Now.AddMinutes([double]$State.interval).ToString('o')
    $State.last_checkin = $Now.ToString('o')
    $State.last_fingerprint = $Fingerprint
    $State.count = [int]$State.count + 1
    if ($Reason -eq 'ceiling' -or ($Now - [datetime]$State.started).TotalMinutes -ge 4 * $base) { $State.ceiling_done = $true }
    if ($Reason -like 'early:*') { $State.last_early = $Now.ToString('o') }
    return $State
}

function Group-QueueCheckins {
    <# Due check-ins -> work items: slots with the same non-empty signal become one incident. #>
    param([object[]]$Due = @())
    $groups = @{}
    $items = @()
    foreach ($d in @($Due)) {
        if ($d.Signal) { if (-not $groups.ContainsKey($d.Signal)) { $groups[$d.Signal] = @() }; $groups[$d.Signal] += $d }
        else { $items += [pscustomobject]@{ Kind = 'checkin'; Signal = ''; Members = @($d) } }
    }
    foreach ($key in @($groups.Keys)) {
        $members = @($groups[$key])
        if ($members.Count -ge 2) { $items += [pscustomobject]@{ Kind = 'incident'; Signal = $key; Members = $members } }
        else { $items += [pscustomobject]@{ Kind = 'checkin'; Signal = $key; Members = $members } }
    }
    return $items
}

function Format-QueueHealthForSnapshot {
    param([Parameter(Mandatory)]$Health, $Record = $null, [string]$Reason = '')
    $lines = @("### #$($Health.issue) ($Reason)", '')
    if ($null -ne $Record) {
        foreach ($n in @('phase', 'account', 'started', 'expected_minutes', 'worktree', 'events', 'run_id')) {
            if ($null -ne $Record.PSObject.Properties[$n]) { $lines += "- ${n}: $($Record.$n)" }
        }
    }
    $lines += "- heartbeat age: $($Health.heartbeat_min) min; agent alive: $($Health.agent_alive); last agent output: $($Health.quiet_min) min ago; last file written in the worktree: $($Health.worktree_write_min) min ago; host phase: $($Health.host_phase)"
    $lines += "- diff: $($Health.diffstat)"
    if ($Health.loop) { $lines += "- LOOP SIGNAL: repeated call ``$($Health.loop)``" }
    if (@($Health.processes).Count) { $lines += '- live run processes (pid, name, minutes, command):'; foreach ($p in $Health.processes) { $lines += "  - $($p.pid) $($p.name) $($p.minutes) min: $($p.command)" } }
    if (@($Health.calls).Count) { $lines += '- last tool calls (oldest first):'; foreach ($c in $Health.calls) { $lines += "  - $(if ($c.Length -gt 160) { $c.Substring(0, 160) } else { $c })" } }
    return ($lines -join "`n")
}

function Add-QueueHostRefinement {
    <# A nudge from the queue host, delivered through the run's live-refinement channel at the
       worker's next tool call (Claude, Codex and Antigravity). Returns $false when the channel is not open.
       Standing 'advisory' (the default): the host's monitoring wrote it, often from a judgment model that read
       the run's own output, so the worker gets it as a host note that cannot change the task's scope or
       authorization (live-refinement-hook.js). 'owner': the owner typed it (Supervise-AgentQueue nudge) and it
       carries the standing of an owner refinement. #>
    param([Parameter(Mandatory)][string]$StatePath, [Parameter(Mandatory)][string]$Text, [ValidateSet('advisory', 'owner')][string]$Standing = 'advisory')
    if (-not (Test-Path -LiteralPath $StatePath -PathType Leaf)) { return $false }
    $added = Invoke-QueueRefinementLocked -StatePath $StatePath -Action {
        $state = Read-QueueRefinementState -StatePath $StatePath
        if ($null -eq $state -or [string]$state.channel -ne 'open') { return $false }
        $now = (Get-Date).ToUniversalTime().ToString('o')
        $state.refinements = @(@($state.refinements) + [pscustomobject][ordered]@{
                key = 'queue-host-' + [guid]::NewGuid().ToString('N').Substring(0, 8); author = $(if ($Standing -eq 'owner') { 'queue supervisor (owner)' } else { 'queue-host (monitoring)' })
                created_at = $now; body = $Text; standing = $Standing
                sequence = @($state.refinements).Count + 1; state = 'pending'; observed_at = $now; delivered_at = ''; reported = $false
            })
        Write-QueueJson -Path $StatePath -Value $state
        return $true
    }
    return [bool]$added
}
