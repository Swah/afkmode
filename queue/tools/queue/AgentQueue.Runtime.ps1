Set-StrictMode -Version Latest

# Live settings of a running watcher (README.md, "Live settings"): the parallel limit, the account and
# agent pins and drain mode change with START_AGENT_QUEUE.cmd /set:... (or Supervise-AgentQueue.ps1 set)
# without a restart. Two files in .agent-run, both scoped to one watcher by its pid and creation time:
#   runtime.json            written by the watcher only: its identity, the values it was launched with
#                           and the ones in effect now (and why a request was refused, if one was).
#   runtime-overrides.json  written by the commands: the requested values, stamped with the identity of
#                           the watcher they were meant for. The watcher reads it every tick, drops one
#                           stamped for another watcher, and validates every value again against its own
#                           settings: an invalid request changes nothing.
# A watcher deletes both when it starts and when it exits, as it does STOP_NOW and schedule.json, so a
# request never outlives the watcher it was meant for. Nothing here touches billing, quota or dispatch
# rules: a live pin narrows the account choice exactly as /profile: at launch does.

function Get-QueueRuntimeStatePath { param([Parameter(Mandatory)][string]$StateRoot) Join-Path $StateRoot 'runtime.json' }
function Get-QueueRuntimeOverridesPath { param([Parameter(Mandatory)][string]$StateRoot) Join-Path $StateRoot 'runtime-overrides.json' }

$script:QueueRuntimeAgents = @('auto', 'claude', 'codex', 'qwen', 'antigravity')
$script:QueueRuntimeMaxParallel = 16

function ConvertTo-QueueRuntimeAgent {
    <# The agent name the watcher uses for a value the owner typed (the launcher's aliases included), or throws. #>
    param([Parameter(Mandatory)][string]$Value)
    $v = $Value.Trim().ToLowerInvariant()
    switch ($v) { 'chatgpt' { $v = 'codex' } 'gpt' { $v = 'codex' } 'openai' { $v = 'codex' } 'anthropic' { $v = 'claude' } }
    if ($v -notin $script:QueueRuntimeAgents) { throw "Unknown agent '$Value': use auto, claude, codex, qwen or antigravity." }
    return $v
}

function ConvertTo-QueueRuntimeParallel {
    <# A parallel limit from text, or throws. #>
    param([Parameter(Mandatory)][string]$Value)
    $n = 0
    if ($Value.Trim() -notmatch '^\d{1,3}$' -or -not [int]::TryParse($Value.Trim(), [ref]$n) -or $n -lt 1 -or $n -gt $script:QueueRuntimeMaxParallel) {
        throw "The parallel limit must be a whole number from 1 to $($script:QueueRuntimeMaxParallel) (got '$Value')."
    }
    return $n
}

function ConvertTo-QueueRuntimeDrain {
    param([Parameter(Mandatory)][string]$Value)
    switch ($Value.Trim().ToLowerInvariant()) {
        { $_ -in @('on', 'true', '1', 'yes') } { return $true }
        { $_ -in @('off', 'false', '0', 'no') } { return $false }
    }
    throw "Drain must be on or off (got '$Value')."
}

function Get-QueueRuntimeSettingProblem {
    <# '' when the settings can run on this queue's configuration, else why not. A watcher would claim
       nothing with an unknown or disabled account, an agent without an enabled account, or an account
       pin of another provider than the agent pin, so those are refused rather than applied. #>
    param([Parameter(Mandatory)]$Config, [int]$Parallel, [string]$Agent = 'auto', [string]$Account = 'auto')
    if ($Parallel -lt 1 -or $Parallel -gt $script:QueueRuntimeMaxParallel) { return "the parallel limit must be from 1 to $($script:QueueRuntimeMaxParallel) (got $Parallel)" }
    if ($Agent -notin $script:QueueRuntimeAgents) { return "unknown agent '$Agent'" }
    $accounts = @(Get-QueueAccounts -Config $Config)
    if ($Agent -ne 'auto' -and @($accounts | Where-Object { $_.Provider -eq $Agent }).Count -eq 0) {
        return "no enabled $Agent account is configured in the queue settings"
    }
    if ($Account -and $Account -ne 'auto') {
        $found = @($accounts | Where-Object { $_.Key -eq $Account -or $_.Name -eq $Account })
        if ($found.Count -eq 0) {
            return ("'{0}' is not an enabled account of this queue (configured: {1}; auto removes the pin)" -f $Account, ((@($accounts | ForEach-Object { $_.Key }) -join ', ')))
        }
        if ($Agent -ne 'auto' -and @($found | Where-Object { $_.Provider -eq $Agent }).Count -eq 0) {
            return "account '$Account' is not a $Agent account, and the agent is pinned to $Agent (set the agent to auto or to the account's provider)"
        }
    }
    return ''
}

function Get-QueueOwnProcessTicks { return [AgentQueueHost.ProcessControl2]::CreationUtcTicks($PID) }

function Test-QueueRuntimeIdentity {
    <# Whether a record's pid and pid_ticks name the given process (within the identity tolerance). #>
    param($Record, [int]$ProcessId, [long]$Ticks)
    if ($null -eq $Record) { return $false }
    $names = @($Record.PSObject.Properties.Name)
    if ($names -notcontains 'pid' -or $names -notcontains 'pid_ticks') { return $false }
    try { return ([int]$Record.pid -eq $ProcessId -and [Math]::Abs([long]$Record.pid_ticks - $Ticks) -le $script:QueueIdentityToleranceTicks) }
    catch { return $false }
}

function New-QueueRuntimeSettings {
    <# Called by the watcher once it owns the checkout's lock: drops the files of an earlier watcher and
       publishes this one's identity and launch values. Returns the state Update-QueueRuntimeSettings keeps. #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$Parallel, [string]$Agent = 'auto', [string]$Account = 'auto',
        [bool]$Drain = $false, [ValidateSet('parallel', 'serial')][string]$Mode = 'parallel')
    $overrides = Get-QueueRuntimeOverridesPath -StateRoot $StateRoot
    if (Test-Path -LiteralPath $overrides) {
        Remove-Item -LiteralPath $overrides -Force -ErrorAction SilentlyContinue
        Write-Host 'Dropped live settings written for an earlier watcher.'
    }
    $launch = [ordered]@{ parallel = $Parallel; agent = $(if ($Agent) { $Agent } else { 'auto' }); account = $(if ($Account) { $Account } else { 'auto' }); drain = [bool]$Drain }
    $state = [pscustomobject]@{
        StateRoot = $StateRoot; Ticks = (Get-QueueOwnProcessTicks); Started = (Get-Date).ToString('o'); Mode = $Mode
        Launch = $launch; Effective = [ordered]@{}; AppliedAt = $null; Requested = $null; Problem = ''; Stamp = ''
    }
    foreach ($k in @($launch.Keys)) { $state.Effective[$k] = $launch[$k] }
    Save-QueueRuntimeSettings -Runtime $state
    return $state
}

function Save-QueueRuntimeSettings {
    param([Parameter(Mandatory)]$Runtime)
    $record = [ordered]@{
        pid = $PID; pid_ticks = $Runtime.Ticks; started = $Runtime.Started; updated = (Get-Date).ToString('o'); mode = $Runtime.Mode
        effective = $Runtime.Effective; launch = $Runtime.Launch; requested = $Runtime.Requested; applied_at = $Runtime.AppliedAt; problem = $Runtime.Problem
    }
    try { Write-QueueJson -Path (Get-QueueRuntimeStatePath -StateRoot $Runtime.StateRoot) -Value $record } catch { Write-Warning "Could not record the live settings: $($_.Exception.Message)" }
}

function Update-QueueRuntimeSettings {
    <# The watcher's read of runtime-overrides.json, every tick. Updates Runtime.Effective (the launch
       values with the requested ones on top) when the request is this watcher's and valid, and returns
       the console lines to print (none when nothing changed). -Config is the watcher's own settings. #>
    param([Parameter(Mandatory)]$Runtime, [Parameter(Mandatory)]$Config)
    $path = Get-QueueRuntimeOverridesPath -StateRoot $Runtime.StateRoot
    $lines = @()
    $request = Read-QueueJson -Path $path
    if ($null -ne $request -and -not (Test-QueueRuntimeIdentity -Record $request -ProcessId $PID -Ticks $Runtime.Ticks)) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        return @('Dropped live settings written for another watcher.')
    }
    $want = [ordered]@{}
    foreach ($k in @($Runtime.Launch.Keys)) { $want[$k] = $Runtime.Launch[$k] }
    $requested = [ordered]@{}
    $problem = ''
    if ($null -ne $request) {
        $names = @($request.PSObject.Properties.Name)
        try {
            if ($names -contains 'parallel' -and $null -ne $request.parallel) { $want.parallel = ConvertTo-QueueRuntimeParallel ([string]$request.parallel); $requested.parallel = $want.parallel }
            if ($names -contains 'agent' -and $null -ne $request.agent) { $want.agent = ConvertTo-QueueRuntimeAgent ([string]$request.agent); $requested.agent = $want.agent }
            if ($names -contains 'account' -and $null -ne $request.account) {
                $a = ([string]$request.account).Trim()
                if (-not $a -or $a -match '\s') { throw "Invalid account '$a'." }
                $want.account = $a; $requested.account = $a
            }
            if ($names -contains 'drain' -and $null -ne $request.drain) { $want.drain = [bool]$request.drain; $requested.drain = $want.drain }
        }
        catch { $problem = $_.Exception.Message }
        if (-not $problem) { $problem = Get-QueueRuntimeSettingProblem -Config $Config -Parallel $want.parallel -Agent $want.agent -Account $want.account }
    }
    $stamp = if ($null -ne $request) { ($request | ConvertTo-Json -Compress -Depth 4) } else { '' }
    if ($stamp -eq $Runtime.Stamp) { return @() }   # the same request (or none) as last tick
    $Runtime.Stamp = $stamp
    $Runtime.Requested = $(if ($null -ne $request) { $requested } else { $null })
    if ($problem) {
        $Runtime.Problem = "live settings refused, the watcher keeps its current ones: $problem"
        Save-QueueRuntimeSettings -Runtime $Runtime
        return @("Live settings refused: $problem. Still running with: $(Format-QueueRuntimeSettings $Runtime.Effective).")
    }
    $Runtime.Problem = ''
    $changed = @($want.Keys | Where-Object { [string]$want[$_] -ne [string]$Runtime.Effective[$_] })
    if ($changed.Count -gt 0) {
        $before = Format-QueueRuntimeSettings $Runtime.Effective
        foreach ($k in @($want.Keys)) { $Runtime.Effective[$k] = $want[$k] }
        $Runtime.AppliedAt = (Get-Date).ToString('o')
        $lines += ('{0:HH:mm:ss} Live settings applied: {1} (was {2}).' -f (Get-Date), (Format-QueueRuntimeSettings $Runtime.Effective), $before)
    }
    Save-QueueRuntimeSettings -Runtime $Runtime
    return $lines
}

function Format-QueueRuntimeSettings {
    param([Parameter(Mandatory)]$Settings)
    return ('parallel {0}, agent {1}, account {2}, drain {3}' -f $Settings.parallel, $Settings.agent, $Settings.account, $(if ($Settings.drain) { 'on' } else { 'off' }))
}

function Remove-QueueRuntimeSettings {
    <# The watcher's exit: its live settings end with it. Only its own files are removed. #>
    param([Parameter(Mandatory)]$Runtime)
    $statePath = Get-QueueRuntimeStatePath -StateRoot $Runtime.StateRoot
    if (Test-QueueRuntimeIdentity -Record (Read-QueueJson -Path $statePath) -ProcessId $PID -Ticks $Runtime.Ticks) {
        Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath (Get-QueueRuntimeOverridesPath -StateRoot $Runtime.StateRoot) -Force -ErrorAction SilentlyContinue
}

function Get-QueueRuntimeStatus {
    <# runtime.json of the live watcher holding the lock, for status: what is in effect, what it was
       launched with, which values are live changes, and a request not applied yet. $null when no live
       watcher published one (none runs, or it runs an engine from before live settings). #>
    param([Parameter(Mandatory)][string]$StateRoot)
    $record = Read-QueueJson -Path (Get-QueueRuntimeStatePath -StateRoot $StateRoot)
    if ($null -eq $record) { return $null }
    try {
        if (-not (Test-QueueProcessAlive -ProcessId ([int]$record.pid) -CreatedTicks ([long]$record.pid_ticks))) { return $null }
        $live = @(@($record.effective.PSObject.Properties.Name) | Where-Object { [string]$record.effective.$_ -ne [string]$record.launch.$_ })
        $pending = $null
        $request = Read-QueueJson -Path (Get-QueueRuntimeOverridesPath -StateRoot $StateRoot)
        if ($null -ne $request -and (Test-QueueRuntimeIdentity -Record $request -ProcessId ([int]$record.pid) -Ticks ([long]$record.pid_ticks)) -and
            $request.PSObject.Properties.Name -contains 'updated' -and ([string]$record.updated -lt [string]$request.updated -or -not $record.updated)) {
            $pending = 'a /set request waits for the watcher''s next tick (within seconds)'
        }
        return [ordered]@{ parallel = $record.effective.parallel; agent = $record.effective.agent; account = $record.effective.account; drain = $record.effective.drain
            mode = $record.mode; launch = $record.launch; live_changes = $live; applied_at = $record.applied_at; problem = $record.problem; pending = $pending }
    }
    catch { return $null }
}

function Set-QueueRuntimeOverrides {
    <# The /set command: validates the request against this queue's settings and the running watcher's
       launch values, and writes it for that watcher. Empty strings leave a value as it is; -Reset drops
       every live change first (back to the launch values). Throws, writing nothing, when no watcher runs,
       the watcher publishes no live settings, or a value is invalid. #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)]$Config,
        [string]$Parallel = '', [string]$Agent = '', [string]$Account = '', [string]$Drain = '', [switch]$Reset)
    if (-not ($Parallel -or $Agent -or $Account -or $Drain -or $Reset)) {
        throw 'Nothing to set. Use /set:parallel:<1-16>, /set:profile:<account|auto>, /set:agent:<agent|auto>, /set:drain:on|off or /set:reset.'
    }
    # Every value first, so a typo fails the same way whether or not a watcher runs.
    $p = if ($Parallel) { ConvertTo-QueueRuntimeParallel $Parallel } else { $null }
    $g = if ($Agent) { ConvertTo-QueueRuntimeAgent $Agent } else { $null }
    $a = if ($Account) { $Account.Trim() } else { $null }
    if ($null -ne $a -and ($a -eq '' -or $a -match '\s')) { throw "Invalid account '$Account'." }
    if ($null -ne $a -and $a -ieq 'auto') { $a = 'auto' }
    $d = if ($Drain) { ConvertTo-QueueRuntimeDrain $Drain } else { $null }
    if (-not (Test-QueueWatcherRunning -StateRoot $StateRoot)) {
        throw 'No queue watcher is running for this checkout (nothing holds .agent-run\queue-host.lock). /set changes a running watcher only; start one with START_AGENT_QUEUE.cmd and its options (/parallel:<n>, /profile:<account>, /drain).'
    }
    $state = Read-QueueJson -Path (Get-QueueRuntimeStatePath -StateRoot $StateRoot)
    $alive = $false
    try { $alive = $null -ne $state -and (Test-QueueProcessAlive -ProcessId ([int]$state.pid) -CreatedTicks ([long]$state.pid_ticks)) } catch { }
    if (-not $alive) {
        throw 'The running watcher publishes no live settings (.agent-run\runtime.json): it runs an engine from before /set. Stop it (START_AGENT_QUEUE.cmd /stop) and start it again with the settings you want.'
    }
    $merged = [ordered]@{ parallel = $null; agent = $null; account = $null; drain = $null }
    $previous = Read-QueueJson -Path (Get-QueueRuntimeOverridesPath -StateRoot $StateRoot)
    if (-not $Reset -and (Test-QueueRuntimeIdentity -Record $previous -ProcessId ([int]$state.pid) -Ticks ([long]$state.pid_ticks))) {
        foreach ($k in @($merged.Keys)) { if ($previous.PSObject.Properties.Name -contains $k) { $merged[$k] = $previous.$k } }
    }
    if ($null -ne $p) { $merged.parallel = $p }
    if ($null -ne $g) { $merged.agent = $g }
    if ($null -ne $a) { $merged.account = $a }
    if ($null -ne $d) { $merged.drain = $d }
    $effective = [ordered]@{}
    foreach ($k in @($merged.Keys)) { $effective[$k] = $(if ($null -ne $merged[$k]) { $merged[$k] } else { $state.launch.$k }) }
    if ([string]$state.mode -eq 'serial' -and [int]$effective.parallel -gt 1 -and [int]$state.launch.parallel -le 1) {
        # The serial watcher switches to worktree slots between tasks (Start-AgentQueue.ps1); said here so it is no surprise.
        $note = 'this watcher runs the serial in-checkout loop; it switches to worktree slots after its current task'
    }
    else { $note = 'the watcher applies it within seconds (its next tick); running slots are never stopped by a lower limit' }
    $problem = Get-QueueRuntimeSettingProblem -Config $Config -Parallel ([int]$effective.parallel) -Agent ([string]$effective.agent) -Account ([string]$effective.account)
    if ($problem) { throw "Refused: $problem. Nothing was changed." }
    $record = [ordered]@{ pid = [int]$state.pid; pid_ticks = [long]$state.pid_ticks; updated = (Get-Date).ToString('o') }
    foreach ($k in @($merged.Keys)) { $record[$k] = $merged[$k] }
    Write-QueueJson -Path (Get-QueueRuntimeOverridesPath -StateRoot $StateRoot) -Value $record
    return [ordered]@{ requested = $effective; launch = $state.launch; reset = [bool]$Reset; note = $note }
}
