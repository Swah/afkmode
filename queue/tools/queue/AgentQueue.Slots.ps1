Set-StrictMode -Version Latest

# Per-watcher restart notices, initialized before StrictMode reads them.
$script:QueueRestartAnnounced = @{}

# Parallel host bookkeeping: which issues are ready and what each unblocks, which slot runs what,
# holds while a repair lands, and token usage per run. All state lives in the main checkout's
# .agent-run\ (the slot registry in slots\, usage in usage\), written atomically under the state lock.

# ---- Ready rows and picks ---------------------------------------------------------------------

function Get-QueueReadyRows {
    <# Every trusted agent:ready / agent:running queue issue, with its open dependencies and how many
       other listed issues wait on it (unblocks). An issue the queue may not claim (metadata, or a
       target_branch this queue does not publish to) stays listed with its problem, so the dry run, the
       idle report, `ready` and the dashboard say why instead of showing nothing. account is the issue's
       own account pin ('auto' when none); agent_ok is false, with agent_why, when the watcher's own
       -Agent/-Account pins do not intersect the issue's. #>
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)]$Config, [string]$RunnerAgent = 'auto', [string]$RunnerAccount = 'auto')
    $trusted = @(Get-QueueTrustedLogins -Repository $Repository -Config $Config)
    $open = @{}
    foreach ($n in @(Get-QueueOpenIssueNumbers -Repository $Repository)) { $open[[int]$n] = $true }
    $rows = @()
    $seen = @{}
    foreach ($label in 'agent:ready', 'agent:running') {
        foreach ($i in @(Get-QueueIssueSummaries -Repository $Repository -Label $label)) {
            if ($seen.ContainsKey([int]$i.number)) { continue }
            $seen[[int]$i.number] = $true
            $body = [string]$i.body
            if (-not ([string]$i.title).StartsWith([string]$Config.TitlePrefix)) { continue }
            if ($trusted -notcontains [string]$i.author.login) { continue }
            $labels = @(Get-LabelNames -Issue $i)
            # A finished experiment waiting for the owner is not ready work. A missing or unknown schema,
            # unsafe experiment metadata and a branch this queue does not publish to stay listed with
            # their problem, so the idle report says why they are not claimed.
            if ($labels -contains $script:QueueValidationLabel) { continue }
            if (@($labels | Where-Object { $script:QueueBlockedLabels -contains $_ }).Count) { continue }
            $problem = Get-QueueAdmissionProblem -Body $body -Labels $labels -Config $Config -IssueNumber ([int]$i.number)
            $agent = Get-QueueTaskAgent -Body $body
            $conflict = Get-QueueTaskRunnerConflict -Body $body -RunnerAgent $RunnerAgent -RunnerAccount $RunnerAccount
            $qwenModeling = (Get-QueueDifficulty -Body $body) -eq 'modeling' -and ($agent -eq 'qwen' -or $RunnerAgent -eq 'qwen')
            $agyComplex = (Get-QueueDifficulty -Body $body) -eq 'complex' -and ($agent -eq 'antigravity' -or $RunnerAgent -eq 'antigravity')
            $deps = @(Get-QueueDependencies -Body $body)
            $override = Get-QueueBudgetOverride -Body $body
            $rows += [pscustomobject]@{
                n = [int]$i.number; title = ([string]$i.title).Replace([string]$Config.TitlePrefix, '').Trim()
                state = $(if ($labels -contains 'agent:running') { 'running' } else { 'ready' })
                priority = (Get-QueuePriority -Body $body); difficulty = (Get-QueueDifficulty -Body $body); agent = $agent
                account = (Get-QueueTaskAccount -Body $body)
                agent_ok = (-not $conflict -and -not $qwenModeling -and -not $agyComplex)
                agent_why = $(if ($conflict) { $conflict } elseif ($qwenModeling) { "modeling work does not run on Qwen (agent '$agent', watcher '$RunnerAgent')" }
                    elseif ($agyComplex) { "complex work runs only on Claude or Codex (agent '$agent', watcher '$RunnerAgent')" } else { '' })
                run_tests = (Test-QueueFlag -Body $body -Name 'run_tests' -Default $false)
                open_deps = @($deps | Where-Object { $open.ContainsKey($_) }); deps = $deps; unblocks = 0; Issue = $i
                repair = ((Get-MetadataValue -Body $body -Name 'kind') -eq 'repair')
                checkin_minutes = (Get-QueueCheckinMinutes -Body $body)
                budget_minutes = $override.Minutes; budget_reason = $override.Reason; authoring_warnings = @(Get-QueueAuthoringWarnings -Body $body)
                problem = $problem
            }
        }
    }
    $byNumber = @{}
    foreach ($r in $rows) { $byNumber[$r.n] = $r }
    # unblocks counts every admissible issue that waits on this one, directly or through a chain
    # (an issue that heads an eight-issue chain but has one direct dependent must outrank one with
    # three direct dependents, so a direct count is not enough).
    $waiting = @{}
    foreach ($r in $rows) {
        foreach ($d in $r.open_deps) {
            if (-not $byNumber.ContainsKey($d)) { continue }
            if (-not $waiting.ContainsKey($d)) { $waiting[$d] = New-Object System.Collections.Generic.List[int] }
            $waiting[$d].Add($r.n)
        }
    }
    foreach ($r in $rows) {
        $reached = @{}
        $stack = New-Object System.Collections.Generic.Stack[int]
        $stack.Push($r.n)
        while ($stack.Count -gt 0) {
            $at = $stack.Pop()
            if (-not $waiting.ContainsKey($at)) { continue }
            foreach ($w in $waiting[$at]) { if ($w -ne $r.n -and -not $reached.ContainsKey($w)) { $reached[$w] = $true; $stack.Push($w) } }
        }
        $r.unblocks = $reached.Count
    }
    return @($rows)
}

function Select-QueueSlotPicks {
    <# Up to Count eligible issues: ready, every dependency closed (and, with -LocalOnly, not merely
       committed locally by a /no-publish run), not already in a slot, not held for a repair. Most
       unblocked work first, then priority, then issue number. #>
    param([object[]]$Rows = @(), [int]$Count = 1, [int[]]$Busy = @(), [hashtable]$Holds = @{}, [int[]]$LocalOnly = @(),
        # issue (string) -> @{ until; reason }: a slot for it ended 'wait' (no account, checkout not
        # ready, claimed elsewhere) and is not tried again before 'until': no claim loop.
        [hashtable]$Deferred = @{}, [datetime]$Now = (Get-Date))
    $eligible = @(@($Rows) | Where-Object {
            $r = $_
            $r.state -eq 'ready' -and $r.agent_ok -and @($r.open_deps).Count -eq 0 -and $Busy -notcontains $r.n -and
            -not ($null -ne $r.PSObject.Properties['problem'] -and [string]$r.problem) -and
            -not $Holds.ContainsKey([string]$r.n) -and @(@($r.deps) | Where-Object { $LocalOnly -contains $_ }).Count -eq 0 -and
            -not (Test-QueueDeferred -Deferred $Deferred -IssueNumber $r.n -Now $Now)
        })
    # Explicit comparison sort: Sort-Object ties are not stable in Windows PowerShell 5.1.
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($r in $eligible) {
        $at = 0
        while ($at -lt $list.Count) {
            $o = $list[$at]
            # Repairs of shared tooling go first: other tasks are held for them.
            $before = ($r.repair -and -not $o.repair) -or ($r.repair -eq $o.repair -and (
                    ($r.unblocks -gt $o.unblocks) -or ($r.unblocks -eq $o.unblocks -and ($r.priority -lt $o.priority -or ($r.priority -eq $o.priority -and $r.n -lt $o.n)))))
            if ($before) { break }
            $at++
        }
        $list.Insert($at, $r)
    }
    return @($list.ToArray() | Select-Object -First ([Math]::Max(0, $Count)))
}

# ---- Waits and idle diagnosis ------------------------------------------------------------
# Before this a slot that ended 'wait' (no account above the hard reserve, a worktree in the way) was
# picked again at the next poll: two issues once started a new slot every ~64 s for
# hours, each one reading every account's quota and writing a log. The watcher now keeps the
# retry_at the slot reported and leaves that issue alone until then; and when nothing is eligible it
# says why, per ready issue, instead of looking silently stopped.

$script:QueueWaitBackoffMinutes = @{ Min = 1.0; Default = 10.0; Max = 30.0 }

function Test-QueueDeferred {
    param([hashtable]$Deferred = @{}, [int]$IssueNumber, [datetime]$Now = (Get-Date))
    if ($null -eq $Deferred -or -not $Deferred.ContainsKey([string]$IssueNumber)) { return $false }
    return ([datetime]$Deferred[[string]$IssueNumber].until -gt $Now)
}

function Get-QueueWaitUntil {
    <# When a slot that ended 'wait' may be tried again: its retry_at, clamped between 1 and 30 minutes
       from now (an account reset days away must not park the issue for days: a login or a cooldown
       can end sooner), 10 minutes when it gave none. Pure. #>
    param([AllowNull()]$RetryAt, [datetime]$Now = (Get-Date))
    $b = $script:QueueWaitBackoffMinutes
    $minutes = [double]$b.Default
    if ($null -ne $RetryAt -and [string]$RetryAt) { $minutes = ([datetime]$RetryAt - $Now).TotalMinutes }
    return $Now.AddMinutes([Math]::Min([double]$b.Max, [Math]::Max([double]$b.Min, $minutes)))
}

function Get-QueueIssueQueueNote {
    <# The first line of the newest queue comment on an issue (its last outcome), without markers. #>
    param($Issue, [int]$MaxChars = 160)
    $text = ''
    foreach ($c in @($Issue.comments)) {
        $body = [string]$c.body
        if ($body -notmatch "<!-- $([regex]::Escape($script:QueueMarkerPrefix))") { continue }
        $line = @(($body -replace '<!--.*?-->', '') -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }) | Select-Object -First 1
        if ($line) { $text = [string]$line }
    }
    $text = ($text -replace '\*\*', '').Trim()
    if ($text.Length -gt $MaxChars) { $text = $text.Substring(0, $MaxChars) + '...' }
    return $text
}

function Get-QueueReadyDiagnosis {
    <# For every admissible ready issue: whether the watcher would claim it now and, if not, every
       reason (open dependencies with their own state, a dependency blocked with its recovery branch
       and last queue note, a repair hold, a wait after no account was free, a runtime pin, a slot
       already on it). DescribeIssue {param($n)} returns the issue (labels, comments, state) for an
       open dependency that is not itself admissible (blocked, not a queue task); it is called once
       per such issue. Pure apart from DescribeIssue. #>
    param([object[]]$Rows = @(), [int[]]$Busy = @(), [hashtable]$Holds = @{}, [int[]]$LocalOnly = @(), [hashtable]$Deferred = @{},
        [string]$RunnerAgent = 'auto', [scriptblock]$DescribeIssue = $null, [datetime]$Now = (Get-Date),
        # The queue's repository: a hold on a repair of this repository that is listed but not admissible
        # says so (the task would otherwise wait for a repair the queue can never claim).
        [string]$Repository = '')
    $byNumber = @{}
    foreach ($r in @($Rows)) { $byNumber[[int]$r.n] = $r }
    $described = @{}
    $describe = {
        param([int]$d)
        if ($described.ContainsKey($d)) { return $described[$d] }
        $text = "#$d open"
        if ($null -ne $DescribeIssue) {
            try {
                $i = & $DescribeIssue $d
                if ($null -ne $i) {
                    $labels = @(Get-LabelNames -Issue $i)
                    $queueLabels = @($labels | Where-Object { $_ -like 'agent:*' })
                    $text = "#$d " + $(if ($queueLabels.Count) { $queueLabels -join '+' } else { 'open, not a queued task (no agent:ready)' })
                    $recovery = Get-QueuePreservedBranch -Issue $i
                    if ($recovery) { $text += ", work kept on $recovery" }
                    $note = Get-QueueIssueQueueNote -Issue $i
                    if ($note -and @($labels | Where-Object { $script:QueueBlockedLabels -contains $_ }).Count) { $text += ": $note" }
                }
            }
            catch { $text = "#$d open (could not read it: $($_.Exception.Message))" }
        }
        $described[$d] = $text
        return $text
    }
    $own = @{}
    foreach ($r in @($Rows)) {
        if ($r.state -ne 'ready') { continue }
        $why = New-Object System.Collections.Generic.List[string]
        if ($Busy -contains [int]$r.n) { $why.Add('already in a slot') }
        if ($null -ne $r.PSObject.Properties['problem'] -and [string]$r.problem) { $why.Add("not claimable: $($r.problem)") }
        if (-not $r.agent_ok) {
            $why.Add($(if ($null -ne $r.PSObject.Properties['agent_why'] -and [string]$r.agent_why) { [string]$r.agent_why } else { "pinned to agent '$($r.agent)'; this watcher runs '$RunnerAgent'" }))
        }
        if ($Holds.ContainsKey([string]$r.n)) {
            $h = $Holds[[string]$r.n]
            $text = "held for repair #{0} ({1})" -f $h.repair, $h.reason
            $repairRow = Get-QueueHoldRepairRow -Hold $h -ByNumber $byNumber -Repository $Repository
            if ($null -ne $repairRow -and $null -ne $repairRow.PSObject.Properties['problem'] -and [string]$repairRow.problem) {
                $taskProblem = if ($null -ne $r.PSObject.Properties['problem']) { [string]$r.problem } else { '' }
                $text += $(if ($taskProblem -ceq [string]$repairRow.problem) { ", which is not claimable either, for the same reason" } else { ", which is not claimable: $($repairRow.problem)" }) +
                    "; the hold stays until the repair lands or is closed"
            }
            $why.Add($text)
        }
        if (Test-QueueDeferred -Deferred $Deferred -IssueNumber $r.n -Now $Now) {
            $w = $Deferred[[string]$r.n]
            $why.Add(("waiting until {0:HH:mm}: {1}" -f [datetime]$w.until, $w.reason))
        }
        foreach ($d in @($r.deps | Where-Object { $LocalOnly -contains $_ })) { $why.Add("dependency #$d is committed locally only (no-publish), not on the target") }
        $own[[int]$r.n] = $why
    }
    $out = @()
    foreach ($r in @($Rows)) {
        if ($r.state -ne 'ready') { continue }
        $why = New-Object System.Collections.Generic.List[string]
        foreach ($d in @($r.open_deps)) {
            if ($byNumber.ContainsKey([int]$d)) {
                $dep = $byNumber[[int]$d]
                if ($dep.state -eq 'running') { $why.Add("waits on #$d (running now)") }
                else {
                    $depWhy = @()
                    if ($own.ContainsKey([int]$d)) { $depWhy = @($own[[int]$d]) }
                    if (@($dep.open_deps).Count) { $depWhy += ('itself waits on ' + ((@($dep.open_deps) | ForEach-Object { "#$_" }) -join ', ')) }
                    $why.Add("waits on #$d (ready$(if ($depWhy.Count) { ': ' + ($depWhy -join '; ') } else { ', next to start' }))")
                }
            }
            else { $why.Add('waits on ' + (& $describe ([int]$d))) }
        }
        foreach ($w in @($own[[int]$r.n])) { $why.Add($w) }
        $admissible = -not ($null -ne $r.PSObject.Properties['problem'] -and [string]$r.problem)
        $out += [pscustomobject]@{ n = [int]$r.n; title = [string]$r.title; eligible = ($why.Count -eq 0); admissible = $admissible; why = @($why.ToArray()) }
    }
    return @($out)
}

function Get-QueueHoldRepairRow {
    <# The listed row of the repair a hold waits on, when that repair is in this queue's own repository;
       $null otherwise (an engine repair upstream, a closed or unlisted repair). Pure. #>
    param($Hold, [hashtable]$ByNumber = @{}, [string]$Repository = '')
    if ($null -eq $Hold) { return $null }
    $get = { param($n) if ($Hold -is [System.Collections.IDictionary]) { if ($Hold.Contains($n)) { $Hold[$n] } else { $null } } elseif ($null -ne $Hold.PSObject.Properties[$n]) { $Hold.$n } else { $null } }
    $where = [string](& $get 'repository')
    if ($where -and $Repository -and -not [string]::Equals($where, $Repository, [StringComparison]::OrdinalIgnoreCase)) { return $null }
    if ($where -and -not $Repository) { return $null }
    $repair = 0
    try { $repair = [int](& $get 'repair') } catch { return $null }
    if ($repair -le 0 -or -not $ByNumber.ContainsKey($repair)) { return $null }
    return $ByNumber[$repair]
}

function Get-QueueCooldownLines {
    <# Accounts cooling down now, from account-state.json (no quota read). #>
    param([Parameter(Mandatory)][string]$StateRoot, [datetime]$Now = (Get-Date))
    $state = Read-QueueJson -Path (Join-Path (Get-QueueAccountStateRoot -RunRoot $StateRoot) 'account-state.json')
    $lines = @()
    if ($null -eq $state) { return $lines }
    foreach ($p in $state.PSObject.Properties) {
        $until = [string]$p.Value.until
        if (-not $until) { continue }
        try { $at = [datetime]$until } catch { continue }
        if ($at -le $Now) { continue }
        $lines += ('{0} until {1:MM-dd HH:mm} ({2})' -f $p.Name, $at, [string]$p.Value.reason)
    }
    return $lines
}

function Get-QueueWatcherStatePath { param([Parameter(Mandatory)][string]$StateRoot) Join-Path $StateRoot 'watcher.json' }

function Read-QueueWatcherDeferred {
    <# The waits recorded in watcher.json that have not expired (issue -> @{ until; reason }): a
       restarted watcher and `Supervise-AgentQueue.ps1 ready/status` honour them. #>
    param([Parameter(Mandatory)][string]$StateRoot, [datetime]$Now = (Get-Date))
    $out = @{}
    $w = Read-QueueJson -Path (Get-QueueWatcherStatePath -StateRoot $StateRoot)
    if ($null -eq $w -or $w.PSObject.Properties.Name -notcontains 'deferred' -or $null -eq $w.deferred) { return $out }
    foreach ($p in @($w.deferred.PSObject.Properties)) {
        $until = $null
        try { $until = [datetime]$p.Value.until } catch { continue }
        if ($until -le $Now) { continue }
        $out[[string]$p.Name] = @{ until = $until.ToString('o'); reason = [string]$p.Value.reason }
        if ($p.Value.PSObject.Properties['capacity']) { $out[[string]$p.Name].capacity = $p.Value.capacity }
    }
    return $out
}

function Get-QueueFrontierKey {
    <# A short text of everything that decides which ready issue is eligible: each listed issue's
       state and open dependencies, slots in use, holds, live waits. Equal keys: the idle diagnosis
       would say the same. Pure. #>
    param([object[]]$Rows = @(), [int[]]$Busy = @(), [hashtable]$Holds = @{}, [hashtable]$Deferred = @{}, [int[]]$LocalOnly = @(), [datetime]$Now = (Get-Date))
    $parts = @(@($Rows) | Sort-Object { [int]$_.n } | ForEach-Object {
            '{0}={1}/{2}/{3}{4}{5}' -f $_.n, $_.state, (@($_.open_deps) -join ','), $(if ($Busy -contains [int]$_.n) { 'b' } else { '' }),
                $(if ($Holds.ContainsKey([string]$_.n)) { 'h' } else { '' }), $(if (Test-QueueDeferred -Deferred $Deferred -IssueNumber ([int]$_.n) -Now $Now) { 'w' } else { '' })
        })
    return (($parts -join ';') + '|busy=' + ((@($Busy) | Sort-Object) -join ',') + '|local=' + ((@($LocalOnly) | Sort-Object) -join ','))
}

function Test-QueueWatcherRunning {
    <# Whether a watcher holds this checkout's lock (Start-AgentQueue.ps1 opens queue-host.lock with
       no sharing for its whole lifetime). A crashed watcher's file is not held. #>
    param([Parameter(Mandatory)][string]$StateRoot)
    $lock = Join-Path $StateRoot 'queue-host.lock'
    if (-not (Test-Path -LiteralPath $lock)) { return $false }
    try { $f = [IO.File]::Open($lock, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite); $f.Dispose(); return $false }
    catch [IO.IOException] { return $true }
    catch { return $false }
}

function Format-QueueIdleReport {
    <# The console lines of an idle watcher: totals, then one line per ready issue that is not
       claimed and why, then accounts cooling down. #>
    param([object[]]$Diagnosis = @(), [int]$Running = 0, [int]$Parallel = 1, [string[]]$Cooldowns = @(), [string]$State = 'running', [datetime]$Now = (Get-Date))
    $ready = @($Diagnosis).Count
    $eligible = @($Diagnosis | Where-Object { $_.eligible }).Count
    $refused = @($Diagnosis | Where-Object { $null -ne $_.PSObject.Properties['admissible'] -and -not $_.admissible }).Count
    $lines = @(('{0:HH:mm:ss} Watcher {1}: {2} of {3} slots busy; {4} ready issue(s), {5} eligible to claim now{6}.' -f $Now, $State, $Running, $Parallel, $ready, $eligible,
            $(if ($refused) { ", $refused not admissible (owner action below)" } else { '' })))
    foreach ($d in @($Diagnosis | Where-Object { -not $_.eligible })) { $lines += ('   #{0} {1}: {2}' -f $d.n, $d.title, (@($d.why) -join '; ')) }
    if (@($Cooldowns).Count) { $lines += ('   accounts cooling down: ' + (@($Cooldowns) -join '; ')) }
    return $lines
}

# ---- Slot registry ----------------------------------------------------------------------------

function Get-QueueSlotsRoot {
    param([Parameter(Mandatory)][string]$StateRoot)
    $dir = Join-Path $StateRoot 'slots'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    return $dir
}

function Get-QueueSlotPath { param([string]$StateRoot, [int]$IssueNumber) Join-Path (Get-QueueSlotsRoot -StateRoot $StateRoot) "$IssueNumber.json" }

function Get-QueueSlotRecords {
    param([Parameter(Mandatory)][string]$StateRoot)
    # Only claimed slots have a phase. slots\0.json is a step note written by a judgment run with no
    # issue; callers read .phase on every record, which throws under strict mode (it crashed the host).
    return @(Get-ChildItem -LiteralPath (Get-QueueSlotsRoot -StateRoot $StateRoot) -Filter '*.json' -ErrorAction SilentlyContinue |
            ForEach-Object { Read-QueueJson -Path $_.FullName } |
            Where-Object { $null -ne $_ -and $_.PSObject.Properties.Name -contains 'phase' })
}

function Get-QueueSlotRecord {
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$IssueNumber)
    return (Read-QueueJson -Path (Get-QueueSlotPath -StateRoot $StateRoot -IssueNumber $IssueNumber))
}

function Get-QueueAwakeTicks {
    <# This machine's awake time since boot, in 100 ns ticks (QueryUnbiasedInterruptTime: it stops while
       the computer sleeps or hibernates), or -1 when unavailable. Shared by every process on the machine. #>
    if (-not ('AgentQueueHost.AwakeClock' -as [type])) {
        try {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace AgentQueueHost {
    public static class AwakeClock {
        [DllImport("kernel32.dll")] static extern bool QueryUnbiasedInterruptTime(out ulong time);
        public static long Ticks() { ulong t; return QueryUnbiasedInterruptTime(out t) ? (long)t : -1; }
    }
}
'@
        }
        catch { return [long]-1 }
    }
    try { return [long][AgentQueueHost.AwakeClock]::Ticks() } catch { return [long]-1 }
}

function Get-QueueAgentElapsedMinutes {
    <# Minutes since the agent phase began, without time the computer spent asleep: the wall clock, capped by
       the awake clock when the record has a reading from this boot (a sleeping laptop is not a working agent,
       and a run must not wake up over its time budget). #>
    param([string]$Since, $SinceAwake, [datetime]$Now)
    $wall = [Math]::Max(0.0, ($Now - [datetime]$Since).TotalMinutes)
    $start = [long]-1
    if ($null -ne $SinceAwake -and [string]$SinceAwake -ne '' -and [long]::TryParse([string]$SinceAwake, [ref]$start) -and $start -gt 0) {
        $awakeNow = Get-QueueAwakeTicks
        if ($awakeNow -ge $start) { return [Math]::Min($wall, ($awakeNow - $start) / 600000000.0) }
    }
    return $wall
}

function Update-QueueSlotRecord {
    <# Merges Fields into the issue's slot record (created when missing). Also keeps the run's active
       implementer time: agent_minutes is the time already spent in phase 'agent', agent_since
       when that phase began, so the clock runs only while the worker works and survives a host
       restart. A new run_id starts a new clock and drops the previous run's budget_* state. #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][hashtable]$Fields, [datetime]$Now = (Get-Date),
        # The slot child's own updates name its run: refused (Stop-claimed error, nothing written) once
        # the record belongs to another run or a stop has claimed this one (Request-QueueSlotStop).
        [string]$ExpectRunId = '')
    $path = Get-QueueSlotPath -StateRoot $StateRoot -IssueNumber $IssueNumber
    Invoke-QueueStateLocked -Name $path -Action {
        $record = Read-QueueSlotRecordForUpdate -Path $path -IssueNumber $IssueNumber
        if ($ExpectRunId) {
            $refusal = Get-QueueSlotStopRefusal -Record $record -RunId $ExpectRunId
            if ($refusal) { throw "$script:QueueStopClaimedPrefix $refusal" }
        }
        Merge-QueueSlotFields -Record $record -Fields $Fields -Now $Now
        Write-QueueJson -Path $path -Value $record
    }
}

# The slot child's phase transitions and the watcher's stops (time budget, stop-now) meet in the
# slot record, under its lock. A stop claims the run (stop_claim = run_id) only while it is in phase
# 'agent'; the child moves to any other phase only while no stop has claimed it. So either the stop
# wins and the child never starts a gate, commit, publication or preservation, or the child is in
# one and the stop backs off. Never both.
$script:QueueStopClaimedPrefix = 'Queue stop claimed this run:'

function Test-QueueStopClaimedError {
    <# The error a refused slot update raises (Update-QueueSlotRecord -ExpectRunId). #>
    param($ErrorRecord)
    $message = if ($ErrorRecord -is [Management.Automation.ErrorRecord]) { [string]$ErrorRecord.Exception.Message } elseif ($ErrorRecord -is [Exception]) { [string]$ErrorRecord.Message } else { [string]$ErrorRecord }
    return $message.StartsWith($script:QueueStopClaimedPrefix, [StringComparison]::Ordinal)
}

function Read-QueueSlotRecordForUpdate {
    param([string]$Path, [int]$IssueNumber)
    $record = [ordered]@{ issue = $IssueNumber }
    $old = Read-QueueJson -Path $Path
    if ($null -ne $old) { foreach ($p in $old.PSObject.Properties) { $record[$p.Name] = $p.Value } }
    return $record
}

function Get-QueueSlotStopRefusal {
    <# Why the child of RunId may no longer write the record: '' when it may. #>
    param([Parameter(Mandatory)]$Record, [Parameter(Mandatory)][string]$RunId)
    $current = if ($Record.Contains('run_id')) { [string]$Record['run_id'] } else { '' }
    if ($current -and $current -ne $RunId) { return "the slot record belongs to run $current now" }
    if ($Record.Contains('stop_claim') -and [string]$Record['stop_claim'] -eq $RunId) {
        return "run $RunId was stopped ($(if ($Record.Contains('handover_reason')) { $Record['handover_reason'] } else { 'stop' }))"
    }
    return ''
}

function Merge-QueueSlotFields {
    param([Parameter(Mandatory)]$Record, [Parameter(Mandatory)][hashtable]$Fields, [datetime]$Now = (Get-Date))
    $oldRun = if ($Record.Contains('run_id')) { [string]$Record['run_id'] } else { '' }
    if ($Fields.ContainsKey('run_id') -and [string]$Fields['run_id'] -ne $oldRun) {
        foreach ($k in @($Record.Keys | Where-Object { $_ -like 'budget_*' -or $_ -like 'step*' -or $_ -like 'reuse_*' })) { $Record.Remove($k) }
        $Record['agent_minutes'] = 0.0
        $Record['agent_since'] = ''
        $Record['agent_since_awake'] = ''
    }
    # Host steps: every phase change and every Write-QueueStep starts a new step; the one it
    # ends goes to a short history with its duration, so a quiet stretch reads as "gating: Compile
    # preflight, 2 min" instead of a gap.
    $newStep = ''
    if ($Fields.ContainsKey('step')) { $newStep = [string]$Fields['step'] }
    elseif ($Fields.ContainsKey('phase') -and (-not $Record.Contains('phase') -or [string]$Record['phase'] -ne [string]$Fields['phase'])) { $newStep = [string]$Fields['phase'] }
    if ($newStep) {
        $history = New-Object System.Collections.Generic.List[object]
        if ($Record.Contains('steps') -and $null -ne $Record['steps']) { foreach ($s in @($Record['steps'])) { if ($null -ne $s) { $history.Add($s) } } }
        if ($Record.Contains('step') -and [string]$Record['step'] -and $Record.Contains('step_since') -and [string]$Record['step_since']) {
            $took = [Math]::Round([Math]::Max(0.0, ($Now - [datetime]$Record['step_since']).TotalSeconds))
            $history.Add([ordered]@{ step = [string]$Record['step']; detail = $(if ($Record.Contains('step_detail')) { [string]$Record['step_detail'] } else { '' }); since = [string]$Record['step_since']; seconds = $took })
        }
        while ($history.Count -gt 20) { $history.RemoveAt(0) }
        $Record['steps'] = @($history.ToArray())
        $Record['step'] = $newStep
        $Record['step_since'] = $Now.ToString('o')
        $Record['step_detail'] = $(if ($Fields.ContainsKey('step_detail')) { [string]$Fields['step_detail'] } else { '' })
    }
    if ($Fields.ContainsKey('phase')) {
        $since = if ($Record.Contains('agent_since')) { [string]$Record['agent_since'] } else { '' }
        if ([string]$Fields['phase'] -eq 'agent') {
            if (-not $since) { $Record['agent_since'] = $Now.ToString('o'); $Record['agent_since_awake'] = [string](Get-QueueAwakeTicks) }
        }
        elseif ($since) {
            $done = if ($Record.Contains('agent_minutes')) { [double]$Record['agent_minutes'] } else { 0.0 }
            $awake = if ($Record.Contains('agent_since_awake')) { $Record['agent_since_awake'] } else { $null }
            $Record['agent_minutes'] = [Math]::Round($done + (Get-QueueAgentElapsedMinutes -Since $since -SinceAwake $awake -Now $Now), 3)
            $Record['agent_since'] = ''
            $Record['agent_since_awake'] = ''
        }
    }
    foreach ($k in $Fields.Keys) { $Record[$k] = $Fields[$k] }
    $Record['updated'] = $Now.ToString('o')
}

function Request-QueueSlotStop {
    <# Atomically claims run RunId for a stop and writes Fields with it: only when the record still
       holds that run, no stop claimed it yet, and its phase is one of OnlyPhases (the time budget:
       'agent') and none of NotPhases (the owner's stop-now: commit, publication, preservation).
       Returns '' when claimed, else why not; nothing is written then. #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$RunId,
        [hashtable]$Fields = @{}, [string[]]$OnlyPhases = @(), [string[]]$NotPhases = @(), [datetime]$Now = (Get-Date))
    $path = Get-QueueSlotPath -StateRoot $StateRoot -IssueNumber $IssueNumber
    return [string](Invoke-QueueStateLocked -Name $path -Action {
            $record = Read-QueueSlotRecordForUpdate -Path $path -IssueNumber $IssueNumber
            $current = if ($record.Contains('run_id')) { [string]$record['run_id'] } else { '' }
            $phase = if ($record.Contains('phase')) { [string]$record['phase'] } else { '' }
            if ($current -ne $RunId) { return "not stopped: the slot runs another run now ($current)" }
            if ($record.Contains('stop_claim') -and [string]$record['stop_claim'] -eq $RunId) { return 'not stopped: a stop already claimed this run' }
            if ((@($OnlyPhases).Count -gt 0 -and $phase -notin $OnlyPhases) -or $phase -in @($NotPhases)) { return "not stopped: the run is in '$phase'" }
            $f = @{} + $Fields
            $f['stop_claim'] = $RunId
            $f['stopped_run'] = $RunId
            $f['stopped_phase'] = $phase
            $f['phase'] = 'stopping'
            Merge-QueueSlotFields -Record $record -Fields $f -Now $Now
            Write-QueueJson -Path $path -Value $record
            return ''
        })
}

function Test-QueueSlotRunning {
    <# The child is alive, or it was just launched and has not written its own pid yet. #>
    param($Record)
    if ($null -eq $Record) { return $false }
    if (Test-QueueSlotAlive -Record $Record) { return $true }
    $has = { param($n) $Record.PSObject.Properties.Name -contains $n }
    if ((& $has 'pid') -and [int]$Record.pid -gt 0) { return $false }
    if ((& $has 'launcher_pid') -and [int]$Record.launcher_pid -gt 0) {
        $ticks = if (& $has 'launcher_ticks') { [long]$Record.launcher_ticks } else { 0 }
        return (Test-QueueProcessAlive -ProcessId ([int]$Record.launcher_pid) -CreatedTicks $ticks)
    }
    # Reserved a moment ago by this watcher and not launched yet.
    return ((& $has 'phase') -and [string]$Record.phase -eq 'reserved' -and ((Get-Date) - [datetime]$Record.started).TotalMinutes -lt 2)
}

function Get-QueueSlotActiveMinutes {
    <# Active implementer minutes of the record's current run (see Update-QueueSlotRecord), without time the
       computer slept (Get-QueueAgentElapsedMinutes). Reads only the record, Now and the machine's awake clock. #>
    param($Record, [datetime]$Now = (Get-Date))
    if ($null -eq $Record) { return 0.0 }
    $names = @($Record.PSObject.Properties.Name)
    $done = if ($names -contains 'agent_minutes' -and $null -ne $Record.agent_minutes) { [double]$Record.agent_minutes } else { 0.0 }
    if ($names -contains 'agent_since' -and [string]$Record.agent_since) {
        $awake = if ($names -contains 'agent_since_awake') { $Record.agent_since_awake } else { $null }
        $done += Get-QueueAgentElapsedMinutes -Since ([string]$Record.agent_since) -SinceAwake $awake -Now $Now
    }
    return [Math]::Round($done, 2)
}

function Remove-QueueSlotRecord {
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$IssueNumber)
    $path = Get-QueueSlotPath -StateRoot $StateRoot -IssueNumber $IssueNumber
    Invoke-QueueStateLocked -Name $path -Action { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
}

function Test-QueueProcessAlive {
    <# Same id and the recorded creation time: a recycled pid is not the slot's process. #>
    param([int]$ProcessId, [long]$CreatedTicks = 0)
    if ($ProcessId -le 0) { return $false }
    $ticks = [AgentQueueHost.ProcessControl2]::CreationUtcTicks($ProcessId)
    if ($ticks -lt 0) { return $false }
    if ($CreatedTicks -gt 0 -and [Math]::Abs($ticks - $CreatedTicks) -gt $script:QueueIdentityToleranceTicks) { return $false }
    # An exited process keeps its id and creation time while any other process still holds a handle
    # to it; it is not alive. (Reading it as alive kept a finished hand-over "running" until the
    # handle went, and made a stop report "its pid process is still alive".)
    return [AgentQueueHost.ProcessControl2]::IsRunning($ProcessId, $ticks, $script:QueueIdentityToleranceTicks)
}

function Test-QueueSlotAlive {
    param($Record)
    if ($null -eq $Record -or $Record.PSObject.Properties.Name -notcontains 'pid') { return $false }
    $ticks = 0
    if ($Record.PSObject.Properties.Name -contains 'pid_ticks') { $ticks = [long]$Record.pid_ticks }
    return (Test-QueueProcessAlive -ProcessId ([int]$Record.pid) -CreatedTicks $ticks)
}

function Register-QueueStateRoot {
    <# Adds this project's state root to the machine's registry, so every watcher counts its slots (and
       the dashboard lists the project under its repository name). #>
    param([Parameter(Mandatory)][string]$StateRoot, [string]$Repository = '')
    $shared = Get-QueueSharedStateRoot
    if (-not $shared) { return }
    $path = Join-Path $shared 'projects.json'
    Invoke-QueueStateLocked -Name $path -Action {
        $all = @{}
        $raw = Read-QueueJson -Path $path
        if ($null -ne $raw) { foreach ($p in $raw.PSObject.Properties) { $all[$p.Name] = $p.Value } }
        $entry = @{ root = $StateRoot; seen = (Get-Date).ToString('o') }
        if ($Repository) { $entry.repository = $Repository }
        $all[$StateRoot.ToLowerInvariant()] = $entry
        Write-QueueJson -Path $path -Value $all
    }
}

function Get-QueueKnownStateRoots {
    param([Parameter(Mandatory)][string]$StateRoot)
    $roots = @($StateRoot)
    $shared = Get-QueueSharedStateRoot
    if ($shared) {
        $raw = Read-QueueJson -Path (Join-Path $shared 'projects.json')
        if ($null -ne $raw) {
            foreach ($p in $raw.PSObject.Properties) {
                $root = [string]$p.Value.root
                if ($root -and -not [string]::Equals($root, $StateRoot, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $root)) { $roots += $root }
            }
        }
    }
    return $roots
}

function Get-QueueInFlightAccounts {
    <# account key -> live runs, from every live slot's current run, in every project on this machine. #>
    param([Parameter(Mandatory)][string]$StateRoot, [string]$ExcludeRun = '')
    $counts = @{}
    foreach ($root in @(Get-QueueKnownStateRoots -StateRoot $StateRoot)) {
        foreach ($r in @(Get-QueueSlotRecords -StateRoot $root)) {
            if (-not (Test-QueueSlotAlive -Record $r)) { continue }
            if ($ExcludeRun -and $r.run_id -eq $ExcludeRun) { continue }
            $field = if ($r.phase -eq 'review') { 'reviewer_account' } else { 'account' }
            $names = @($r.PSObject.Properties.Name)
            # A slot for an issue pinned to an account (`account:`) counts on that account from its
            # reservation on (before its child chooses, and over an earlier run's stale account): it can
            # run nowhere else, so slots starting beside it spread to the other accounts.
            if ($field -eq 'account' -and $names -contains 'requested_account' -and [string]$r.requested_account -and
                [string]$r.requested_account -ne 'auto') { $field = 'requested_account' }
            if ($names -notcontains $field -or -not $r.$field) { continue }
            $key = [string]$r.$field
            if ($counts.ContainsKey($key)) { $counts[$key]++ } else { $counts[$key] = 1 }
        }
    }
    return $counts
}

# ---- Holds (tasks waiting on a repair) ---------------------------------------------------------

function Get-QueueHolds {
    <# issue (string) -> @{ repair = <issue>; reason }, from .agent-run\holds.json. #>
    param([Parameter(Mandatory)][string]$StateRoot)
    $raw = Read-QueueJson -Path (Join-Path $StateRoot 'holds.json')
    $holds = @{}
    if ($null -ne $raw) { foreach ($p in $raw.PSObject.Properties) { $holds[$p.Name] = $p.Value } }
    return $holds
}

function Set-QueueHold {
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$IssueNumber, [int]$RepairIssue = 0, [string]$RepairRepository = '', [string]$Reason = '', [switch]$Release)
    $path = Join-Path $StateRoot 'holds.json'
    Invoke-QueueStateLocked -Name $path -Action {
        $holds = Get-QueueHolds -StateRoot $StateRoot
        if ($Release) { $holds.Remove([string]$IssueNumber) }
        else {
            # The engine copy that was running when the task was held: an engine repair counts as loaded once
            # the running copy descends from that commit (Update-QueueHolds).
            $snapshot = Get-QueueEngineSnapshot
            $engineSha = if ($null -ne $snapshot -and $null -ne $snapshot.PSObject.Properties['commit']) { [string]$snapshot.commit } else { '' }
            $holds[[string]$IssueNumber] = @{ repair = $RepairIssue; repository = $RepairRepository; reason = $Reason; since = (Get-Date).ToString('o'); engine = $engineSha }
        }
        Write-QueueJson -Path $path -Value $holds
    }
}

function Test-QueueHoldReleasable {
    <# A repair changes queue config or code, which a running watcher loaded at start: the held task may
       run only in a watcher started after the repair closed (ClosedAt $null = still open). #>
    param([AllowNull()]$ClosedAt, [Parameter(Mandatory)][datetime]$WatcherStarted)
    return ($null -ne $ClosedAt -and [datetime]$ClosedAt -lt $WatcherStarted)
}

function Get-QueueEngineSnapshot {
    <# What the launcher recorded about the running engine copy: its commit and tree hash. #>
    return (Read-QueueJson -Path (Join-Path (Get-QueueEngineRoot) 'engine-snapshot.json'))
}

function Set-QueueEngineMark {
    <# Tells the launcher which engine runs here ('current') and which one lasted its first minute
       ('last-good', the engine a rollback returns to). Nothing outside a launcher. #>
    param([Parameter(Mandatory)][ValidateSet('current', 'last-good')][string]$Name, [switch]$Pending)
    $snapshot = Get-QueueEngineSnapshot
    if ($null -eq $snapshot -or -not $env:AGENT_QUEUE_STARTED_FILE) { return }
    [IO.File]::WriteAllText((Join-Path (Split-Path -Parent $env:AGENT_QUEUE_STARTED_FILE) $Name), [string]$snapshot.commit)
    if ($Name -eq 'current' -and -not $Pending) { [IO.File]::WriteAllText($env:AGENT_QUEUE_STARTED_FILE, [string]$snapshot.commit) }
}

function Get-QueueEngineCheckout {
    <# This machine's clone of the engine repository (queue.Engine.Checkout), or '' when it is not set. #>
    try {
        $config = Get-QueueConfig
        if ($config.ContainsKey('Engine') -and $config['Engine'] -is [hashtable] -and $config['Engine'].ContainsKey('Checkout')) {
            return [Environment]::ExpandEnvironmentVariables([string]$config['Engine']['Checkout'])
        }
    }
    catch { }
    return ''
}

function Test-QueueEngineDescendant {
    <# True when the running engine commit is a strict descendant of the commit a task was held under: a fix
       landed upstream and this watcher runs it. A rollback to an older engine, an unrelated commit or a commit
       the checkout does not know is not. A hold recorded without a commit (an older record) accepts any
       different running commit. #>
    param([string]$Held, [string]$Running)
    if (-not $Running -or $Held -eq $Running) { return $false }
    if (-not $Held) { return $true }
    $checkout = Get-QueueEngineCheckout
    if (-not $checkout -or -not (Test-Path -LiteralPath $checkout)) { return $false }
    $answer = Invoke-QueueGit -RepoRoot $checkout -Arguments @('merge-base', '--is-ancestor', $Held, $Running)
    return ($answer.ExitCode -eq 0)
}

function Update-QueueHolds {
    <# Releases every hold whose repair issue closed before this watcher started. A repair in another
       repository (the shared engine) is released when it was closed as not planned, or closed as completed
       while the running engine commit is a strict descendant of the commit recorded when the task was held
       (the fix cannot be recognised by a commit message: it lives upstream; a rollback to an older engine
       does not release anything). A repair closed but not yet loaded is announced once: update the engine
       pin and restart the watcher. Returns the released issue numbers. #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Repository, [datetime]$WatcherStarted = [datetime]::MaxValue)
    $released = @()
    foreach ($entry in @((Get-QueueHolds -StateRoot $StateRoot).GetEnumerator())) {
        $repair = [int]$entry.Value.repair
        $where = $Repository
        if ($null -ne $entry.Value.PSObject.Properties['repository'] -and [string]$entry.Value.repository) { $where = [string]$entry.Value.repository }
        $foreign = $where -ne $Repository
        $announce = if ($foreign) { "$where#$repair" } else { $repair }
        $closedAt = [datetime]::MinValue
        $abandoned = $false
        if ($repair -gt 0) {
            try {
                $closedAt = Invoke-QueueInRepository -Repository $where -HomeRepository $Repository -Action { Get-QueueIssueClosedAt -Repository $where -Number $repair }
                if ($foreign -and $null -ne $closedAt) {
                    $abandoned = Invoke-QueueInRepository -Repository $where -HomeRepository $Repository -Action { Test-QueueIssueNotPlanned -Repository $where -Number $repair }
                }
            }
            catch {
                # One unreadable repository must not stop the other holds.
                Write-Warning "Could not read repair $where#${repair}: $($_.Exception.Message)"
                continue
            }
        }
        if ($null -eq $closedAt) { continue }
        $loaded = $true
        if ($foreign -and -not $abandoned) {
            $heldEngine = if ($null -ne $entry.Value.PSObject.Properties['engine']) { [string]$entry.Value.engine } else { '' }
            $snapshot = Get-QueueEngineSnapshot
            $runningEngine = if ($null -ne $snapshot -and $null -ne $snapshot.PSObject.Properties['commit']) { [string]$snapshot.commit } else { '' }
            $loaded = Test-QueueEngineDescendant -Held $heldEngine -Running $runningEngine
        }
        $releasable = if ($foreign) { $true } else { Test-QueueHoldReleasable -ClosedAt $closedAt -WatcherStarted $WatcherStarted }
        if (-not $loaded -or -not $releasable) {
            if (-not $script:QueueRestartAnnounced.ContainsKey($announce)) {
                $script:QueueRestartAnnounced[$announce] = $true
                if ($foreign) { Write-Host ("Engine repair {0} is closed, but this watcher still runs the engine it was held under: restart the watcher (it starts on the latest engine) so #{1} runs." -f $announce, $entry.Key) }
                else { Write-Host ("Repair #{0} landed after this watcher started: restart the watcher (stop, pull, start) so #{1} runs with the repaired config." -f $repair, $entry.Key) }
            }
            continue
        }
        Set-QueueHold -StateRoot $StateRoot -IssueNumber ([int]$entry.Key) -Release
        $released += [int]$entry.Key
    }
    return $released
}

# ---- Usage accounting -------------------------------------------------------------------------

function Get-QueueRunSessionId {
    <# The CLI session of a run (Claude session_id, Codex thread_id), for -ResumeSession. #>
    param([string]$EventsPath)
    if (-not $EventsPath -or -not (Test-Path -LiteralPath $EventsPath)) { return '' }
    $hit = Select-String -LiteralPath $EventsPath -Pattern '"(session_id|thread_id)"\s*:\s*"([^"]+)"' -List
    if ($hit) { return $hit.Matches[0].Groups[2].Value }
    return ''
}

function Get-QueueRunUsage {
    <# Token totals of one run from the runner's event log. context is the last resumable turn's
       prompt size, which decides resume vs fresh. #>
    param([string]$EventsPath)
    $u = [ordered]@{ input = [long]0; cached = [long]0; cache_write = [long]0; output = [long]0; context = [long]0; cost_usd = $null }
    if (-not $EventsPath -or -not (Test-Path -LiteralPath $EventsPath)) { return [pscustomobject]$u }
    $get = { param($o, $n) if ($null -ne $o -and $o.PSObject.Properties.Name -contains $n -and $null -ne $o.$n) { $o.$n } else { 0 } }
    foreach ($line in [IO.File]::ReadLines($EventsPath)) {
        if ($line -match '"type"\s*:\s*"assistant"' -and $line -match '"usage"') {
            try {
                $e = $line | ConvertFrom-Json
                $mu = & $get (& $get $e 'message') 'usage'
                if ($mu) { $u.context = [long](& $get $mu 'input_tokens') + [long](& $get $mu 'cache_read_input_tokens') + [long](& $get $mu 'cache_creation_input_tokens') }
            }
            catch { }
            continue
        }
        if ($line -notmatch '"type"\s*:\s*"(result|turn\.completed)"' -and $line -notmatch '"event"\s*:\s*"result"') { continue }
        try { $e = $line | ConvertFrom-Json } catch { continue }
        $agy = (& $get $e 'event') -eq 'result'
        $usage = if ($agy) { & $get (& $get $e 'result') 'usage' } else { & $get $e 'usage' }
        if (-not $usage) { continue }
        $u.input += [long](& $get $usage 'input_tokens')
        $u.cached += [long](& $get $usage 'cache_read_input_tokens') + [long](& $get $usage 'cached_input_tokens') + [long](& $get $usage 'cache_read_tokens')
        $u.cache_write += [long](& $get $usage 'cache_creation_input_tokens')
        $u.output += [long](& $get $usage 'output_tokens')
        if ($usage.PSObject.Properties['reasoning_output_tokens'] -or $usage.PSObject.Properties['thinking_tokens']) {
            $u['reasoning'] = [long]$u['reasoning'] + [long](& $get $usage 'reasoning_output_tokens') + [long](& $get $usage 'thinking_tokens')
        }
        if ((& $get $e 'type') -eq 'turn.completed') { $u.context = [long](& $get $usage 'input_tokens') }
        $cost = & $get $e 'total_cost_usd'
        if ($cost) { $u.cost_usd = [double]$cost }
    }
    return [pscustomobject]$u
}

function Add-QueueUsageRecord {
    <# One line per model run (implement, fix, review, judgment, checkin, repair) in
       .agent-run\usage\issue-<n>.jsonl, plus the same line in the host ledger. #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$Role,
        [string]$RunId = '', [string]$Runtime = '', [string]$Account = '', [string]$Model = '', [double]$Minutes = 0, $Usage = $null, [string]$Outcome = '')
    $dir = Join-Path $StateRoot 'usage'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    if ($null -eq $Usage) { $Usage = [pscustomobject]@{ input = 0; cached = 0; cache_write = 0; output = 0; context = 0; cost_usd = $null } }
    $line = ([ordered]@{ at = (Get-Date).ToString('o'); issue = $IssueNumber; role = $Role; run = $RunId; runtime = $Runtime; account = $Account
            model = $Model; minutes = [Math]::Round($Minutes, 1); outcome = $Outcome; usage = $Usage }) | ConvertTo-Json -Compress -Depth 5
    $path = Join-Path $dir "issue-$IssueNumber.jsonl"
    Invoke-QueueStateLocked -Name $path -Action { [IO.File]::AppendAllText($path, $line + "`n", [Text.UTF8Encoding]::new($false)) }
}

function Get-QueueUsageRecords {
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$IssueNumber)
    $path = Join-Path (Join-Path $StateRoot 'usage') "issue-$IssueNumber.jsonl"
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    return @(Get-Content -LiteralPath $path -Encoding UTF8 | Where-Object { $_.Trim() } | ForEach-Object { try { $_ | ConvertFrom-Json } catch { } })
}

function Format-QueueTokenCount {
    param([long]$Value)
    if ($Value -ge 1000000) { return ('{0:N1}M' -f ($Value / 1000000.0)) }
    if ($Value -ge 1000) { return ('{0:N0}k' -f ($Value / 1000.0)) }
    return [string]$Value
}

function Format-QueueUsageSummary {
    <# Completion-comment lines: one per role with run count, minutes and tokens, then the total. #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$IssueNumber)
    $records = @(Get-QueueUsageRecords -StateRoot $StateRoot -IssueNumber $IssueNumber)
    if ($records.Count -eq 0) { return @() }
    $lines = @()
    $total = @{ runs = 0; minutes = 0.0; input = [long]0; cached = [long]0; output = [long]0; cost = 0.0; costKnown = $false }
    foreach ($role in @('implement', 'fix', 'review', 'judgment', 'checkin', 'budget', 'repair', 'finding-match')) {
        $mine = @($records | Where-Object { [string]$_.role -eq $role })
        if ($mine.Count -eq 0) { continue }
        $in = [long]0; $ca = [long]0; $out = [long]0; $min = 0.0; $cost = 0.0; $known = $false
        foreach ($r in $mine) {
            $in += [long]$r.usage.input + [long]$r.usage.cache_write; $ca += [long]$r.usage.cached; $out += [long]$r.usage.output; $min += [double]$r.minutes
            if ($null -ne $r.usage.cost_usd) { $cost += [double]$r.usage.cost_usd; $known = $true }
        }
        $who = (@($mine | ForEach-Object { '{0} {1}' -f $_.runtime, $_.model } | Select-Object -Unique) -join ', ')
        $lines += ('{0}: {1} run(s), {2:N0} min, {3} in + {4} cache-read, {5} out{6} ({7})' -f $role, $mine.Count, $min,
            (Format-QueueTokenCount $in), (Format-QueueTokenCount $ca), (Format-QueueTokenCount $out), $(if ($known) { (', API-equivalent ${0:N2}' -f $cost) } else { '' }), $who)
        $total.runs += $mine.Count; $total.minutes += $min; $total.input += $in; $total.cached += $ca; $total.output += $out
        if ($known) { $total.cost += $cost; $total.costKnown = $true }
    }
    $lines += ('total: {0} run(s), {1:N0} min, {2} in + {3} cache-read, {4} out{5}' -f $total.runs, $total.minutes,
        (Format-QueueTokenCount $total.input), (Format-QueueTokenCount $total.cached), (Format-QueueTokenCount $total.output),
        $(if ($total.costKnown) { (', API-equivalent ${0:N2} (Claude runs only)' -f $total.cost) } else { '' }))
    return $lines
}
