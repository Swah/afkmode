Set-StrictMode -Version Latest

# Multi-account selection. State (last use, cooldowns) lives in .agent-run/account-state.json, so it
# is per checkout and never committed. Usage windows and scoring are in AgentQueue.Quota.ps1.
. (Join-Path $PSScriptRoot 'AgentQueue.Quota.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.ApiAccount.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.CapacityStop.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.TaskCost.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.ResetAudit.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.SignIn.ps1')

$script:QueueUsageExhaustedPattern = '(?i)(usage limit|rate.?limit|quota|resource.?exhausted|limit reached|exceeded your|out of (credits|usage)|too many requests|\b429\b|try again (at|in|later)|resets? (at|in))'
$script:QueueLoginRejectedPattern = '(?i)(not logged in|please (run )?.{0,20}login|invalid api key|authentication (failed|error|required)|unauthori[sz]ed|\b401\b|credit balance is too low)'

function Get-QueueAccounts {
    param([Parameter(Mandatory)]$Config)
    $accounts = @()
    $agyConfigured = $false
    foreach ($entry in @($Config.Accounts)) {
        # Disabled keeps an account listed (the account tools show it) but out of the queue.
        if ($entry.ContainsKey('Disabled') -and [bool]$entry.Disabled) { continue }
        $accountHome = [string]$entry['Home']
        if ($entry.Provider -eq 'antigravity') {
            if ($agyConfigured -or $accountHome -or $entry.Name -ne 'gemini') {
                throw 'Configure one Antigravity account named gemini with no Home. The CLI uses the Windows user sign-in.'
            }
            $agyConfigured = $true
        }
        if ($accountHome.StartsWith('~')) { $accountHome = Join-Path $env:USERPROFILE $accountHome.Substring(1).TrimStart('\', '/') }
        $windowsSandbox = if ($entry.ContainsKey('WindowsSandbox')) { [string]$entry.WindowsSandbox } else { 'unelevated' }
        if ($entry.Provider -eq 'codex' -and $windowsSandbox -cnotin @('elevated', 'unelevated')) {
            throw "Invalid WindowsSandbox for Codex account '$($entry.Name)': $windowsSandbox"
        }
        $accounts += [pscustomobject]@{
            Provider = ([string]$entry.Provider).ToLowerInvariant()
            Name     = [string]$entry.Name
            Home     = $accountHome
            WindowsSandbox = $windowsSandbox
            Key      = ('{0}:{1}' -f ([string]$entry.Provider).ToLowerInvariant(), [string]$entry.Name)
            HighModel = $(if ($entry.ContainsKey('HighModel')) { [string]$entry.HighModel } else { '' })
            WeeklyUsageTargetPercent = Get-QueueWeeklyUsageTarget -Entry $entry
            # 'subscription' (rolling 5-hour/weekly windows) or 'api' (Console API credits that renew
            # monthly; AgentQueue.ApiAccount.ps1). Only Claude has an API kind.
            Kind     = $(if ($entry.ContainsKey('Kind') -and [string]$entry.Kind -eq 'api' -and ([string]$entry.Provider).ToLowerInvariant() -eq 'claude') { 'api' } else { 'subscription' })
            # Account ping only (Ping-AllAccounts.ps1): models to try first, and the plan the login should report.
            PingModels   = $(if ($entry.ContainsKey('PingModels')) { @($entry.PingModels | ForEach-Object { [string]$_ }) } else { @() })
            ExpectedPlan = $(if ($entry.ContainsKey('ExpectedPlan')) { [string]$entry.ExpectedPlan } else { '' })
        }
    }
    return $accounts
}

function Get-QueueAccountState {
    param([Parameter(Mandatory)][string]$RunRoot)
    $raw = Read-QueueJson -Path (Join-Path (Get-QueueAccountStateRoot -RunRoot $RunRoot) 'account-state.json')
    $state = @{}
    if ($null -ne $raw) {
        foreach ($property in $raw.PSObject.Properties) {
            $value = $property.Value
            # PowerShell 7 reads the saved times as dates: written back as text they must keep their zone and order.
            $field = { param($name)
                if ($null -eq $value -or $value.PSObject.Properties.Name -notcontains $name) { return '' }
                if ($value.$name -is [datetime]) { return $value.$name.ToString('o') }
                return [string]$value.$name }
            # since: when the cooldown was set (older engines did not record it).
            $state[$property.Name] = @{ lastUsed = (& $field 'lastUsed'); until = (& $field 'until'); reason = (& $field 'reason'); since = (& $field 'since') }
        }
    }
    return $state
}

function Save-QueueAccountState {
    param([Parameter(Mandatory)][string]$RunRoot, [Parameter(Mandatory)][hashtable]$State)
    Write-QueueJson -Path (Join-Path (Get-QueueAccountStateRoot -RunRoot $RunRoot) 'account-state.json') -Value $State
}

function Test-QueueAccountCoolingDown {
    param([hashtable]$State, [string]$Key, [datetime]$Now = (Get-Date))
    if (-not $State.ContainsKey($Key)) { return $false }
    $until = [string]$State[$Key].until
    if ([string]::IsNullOrWhiteSpace($until)) { return $false }
    $parsed = [datetime]::MinValue
    if (-not [datetime]::TryParse($until, [ref]$parsed)) { return $false }
    return ($parsed.ToUniversalTime() -gt $Now.ToUniversalTime())
}

function Get-QueueQuotaCooldownKind {
    <# What a cooldown rests on, which decides whether fresh usage may end it early:
         telemetry - the queue's own reading said a window was full ('quota window exhausted');
         refusal   - the agent or the provider said the account is spent ('capacity stop', 'spent (seen live ...)');
         ''        - anything else (provider throttle 'capacity', login, model, permission): never rechecked. #>
    param([AllowEmptyString()][string]$Reason)
    if ($Reason -eq 'quota window exhausted') { return 'telemetry' }
    if ($Reason -eq 'capacity stop' -or $Reason -like 'spent (seen live*') { return 'refusal' }
    return ''
}

function Test-QueueQuotaCooldownStale {
    <# Whether a fresh usage reading contradicts a quota cooldown. Conservative: unavailable, incomplete or
       older-than-the-cooldown telemetry keeps it, and so does any window (a model-only one included) at 100%.
       A provider refusal also needs structured telemetry (not CLI text), every window below the hard
       reserve's edge, and to be at least RefusalMinAgeMinutes old. Returns @{ Stale; Why }. #>
    param([AllowNull()]$Windows, [AllowEmptyString()][string]$Reason, [AllowNull()]$Since, [datetime]$Now = (Get-Date),
        [double]$Reserve = 10.0, [int]$RefusalMinAgeMinutes = 15)
    $keep = { param($why) [pscustomobject]@{ Stale = $false; Why = $why } }
    $kind = Get-QueueQuotaCooldownKind -Reason $Reason
    if (-not $kind) { return (& $keep 'not a quota cooldown') }
    if ($null -eq $Windows -or $null -eq $Windows.FiveHour -or $null -eq $Windows.Weekly -or
        $null -eq $Windows.FiveHour.UsedPercent -or $null -eq $Windows.Weekly.UsedPercent) { return (& $keep 'fresh usage telemetry unavailable or incomplete') }
    $names = @($Windows.PSObject.Properties.Name)
    if ($null -ne $Since -and $names -contains 'ObservedAt' -and $null -ne $Windows.ObservedAt -and
        [long]$Windows.ObservedAt -lt ([DateTimeOffset]$Since).ToUnixTimeSeconds()) { return (& $keep 'the reading predates the cooldown') }
    $all = @($Windows.FiveHour, $Windows.Weekly)
    if ($names -contains 'Others') { $all += @($Windows.Others | Where-Object { $null -ne $_ -and $null -ne $_.UsedPercent }) }
    if (@($all | Where-Object { [double]$_.UsedPercent -ge 100 }).Count -gt 0) { return (& $keep 'a window is still exhausted') }
    if ($kind -eq 'refusal') {
        $source = if ($names -contains 'Source') { [string]$Windows.Source } else { '' }
        if (-not $source -or $source -eq 'cli') { return (& $keep 'a provider refusal is ended only by structured telemetry') }
        if ($null -ne $Since -and ($Now - [datetime]$Since).TotalMinutes -lt $RefusalMinAgeMinutes) { return (& $keep "a provider refusal is kept at least $RefusalMinAgeMinutes min") }
        if (@($all | Where-Object { [double]$_.UsedPercent -ge (100 - $Reserve) }).Count -gt 0) { return (& $keep 'a window is within the hard reserve of its limit') }
    }
    return [pscustomobject]@{ Stale = $true; Why = 'fresh usage shows headroom' }
}

function Invoke-QueueQuotaRecheck {
    <# At most one fresh, read-only usage probe per account every IntervalMinutes, shared by every watcher
       on the machine (quota-recheck.json, claimed under the state lock before probing). A failed probe
       backs off, doubling up to an hour. Force (the owner's refresh command) skips the wait.
       Reader: {param($account, $notBefore)} as Select-QueueAgentAccount's QuotaReader.
       Returns @{ Probed; Windows; Error; NextAt }. #>
    param([Parameter(Mandatory)][string]$RunRoot, [Parameter(Mandatory)]$Account, [Parameter(Mandatory)][scriptblock]$Reader,
        [AllowNull()]$Since, [datetime]$Now = (Get-Date), [double]$IntervalMinutes = 5, [switch]$Force)
    $path = Join-Path (Get-QueueAccountStateRoot -RunRoot $RunRoot) 'quota-recheck.json'
    $update = { param([scriptblock]$Change)
        Invoke-QueueStateLocked -Name $path -Action {
            $doc = Read-QueueJson -Path $path
            $store = @{}
            if ($null -ne $doc) { foreach ($p in $doc.PSObject.Properties) { $store[$p.Name] = $p.Value } }
            $entry = if ($store.ContainsKey($Account.Key)) { $store[$Account.Key] } else { $null }
            $result = & $Change $entry
            if ($null -ne $result.Entry) { $store[$Account.Key] = $result.Entry; $null = Write-QueueJson -Path $path -Value $store }
            $result
        } }
    $failures = 0
    $claim = & $update { param($entry)
        $next = $null
        $failed = 0
        if ($null -ne $entry) {
            if ($entry.PSObject.Properties.Name -contains 'failures') { $failed = [int]$entry.failures }
            if ($entry.PSObject.Properties.Name -contains 'nextAt' -and $entry.nextAt) { try { $next = [datetime]$entry.nextAt } catch { } }
        }
        if (-not $Force -and $null -ne $next -and $next -gt $Now) { return [pscustomobject]@{ Go = $false; NextAt = $next; Failures = $failed; Entry = $null } }
        $next = $Now.AddMinutes($IntervalMinutes)
        [pscustomobject]@{ Go = $true; NextAt = $next; Failures = $failed; Entry = @{ nextAt = $next.ToString('o'); failures = $failed; probedAt = $Now.ToString('o') } } }
    if (-not $claim.Go) { return [pscustomobject]@{ Probed = $false; Windows = $null; Error = ''; NextAt = $claim.NextAt } }
    $failures = [int]$claim.Failures
    $notBefore = if ($null -ne $Since) { ([DateTimeOffset]$Since).ToUnixTimeSeconds() } else { ([DateTimeOffset]$Now).ToUnixTimeSeconds() - 60 }
    try { $windows = & $Reader $Account $notBefore }
    catch {
        $failures++
        $next = $Now.AddMinutes([Math]::Min(60.0, $IntervalMinutes * [Math]::Pow(2, $failures)))
        $null = & $update { param($entry) [pscustomobject]@{ Entry = @{ nextAt = $next.ToString('o'); failures = $failures; probedAt = $Now.ToString('o') } } }
        return [pscustomobject]@{ Probed = $true; Windows = $null; Error = $_.Exception.Message; NextAt = $next }
    }
    if ($failures -gt 0) { $null = & $update { param($entry) [pscustomobject]@{ Entry = @{ nextAt = $claim.NextAt.ToString('o'); failures = 0; probedAt = $Now.ToString('o') } } } }
    return [pscustomobject]@{ Probed = $true; Windows = $windows; Error = ''; NextAt = $claim.NextAt }
}

function Clear-QueueStaleQuotaCooldown {
    <# Ends one account's cooldown, only if it is still the one that was rechecked (same until and reason):
       a cooldown another run set meanwhile is kept. Touches no other account. Returns whether it cleared. #>
    param([Parameter(Mandatory)][string]$RunRoot, [Parameter(Mandatory)]$Account, [Parameter(Mandatory)][AllowEmptyString()][string]$Until,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Reason)
    return [bool](Invoke-QueueStateLocked -Name (Join-Path (Get-QueueAccountStateRoot -RunRoot $RunRoot) 'account-state.json') -Action {
            $state = Get-QueueAccountState -RunRoot $RunRoot
            if (-not $state.ContainsKey($Account.Key) -or $state[$Account.Key].until -ne $Until -or $state[$Account.Key].reason -ne $Reason) { return $false }
            $state[$Account.Key].until = ''; $state[$Account.Key].reason = ''; $state[$Account.Key].since = ''
            $null = Save-QueueAccountState -RunRoot $RunRoot -State $state
            return $true
        })
}

function Clear-QueueContradictedCooldown {
    <# Ends an account's quota cooldown when a fresh reading contradicts it, under the rules of
       Test-QueueQuotaCooldownStale. The caller leaves an account with a run in flight alone. Returns the line
       to log, '' when nothing changed. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$RunRoot, [Parameter(Mandatory)]$Account,
        [AllowNull()]$Windows, [datetime]$Now = (Get-Date))
    $state = Get-QueueAccountState -RunRoot $RunRoot
    if (-not (Test-QueueAccountCoolingDown -State $state -Key $Account.Key -Now $Now)) { return '' }
    $entry = $state[$Account.Key]
    $since = $null
    if ($entry.since) { try { $since = [datetime]$entry.since } catch { } }
    $reserve = if ([bool](Get-QueueConfigValue -Config $Config -Name 'Drain' -Default $false)) { [double](Get-QueueConfigValue -Config $Config -Name 'DrainReservePercent' -Default 1.0) }
    else { [double](Get-QueueConfigValue -Config $Config -Name 'MandatoryReservePercent' -Default 10.0) }
    $verdict = Test-QueueQuotaCooldownStale -Windows $Windows -Reason ([string]$entry.reason) -Since $since -Now $Now -Reserve $reserve
    if (-not $verdict.Stale -or -not (Clear-QueueStaleQuotaCooldown -RunRoot $RunRoot -Account $Account -Until ([string]$entry.until) -Reason ([string]$entry.reason))) { return '' }
    return ('QUEUE_QUOTA_COOLDOWN_CLEARED account={0}: {1} contradicted by a fresh {2}' -f $Account.Key, (Format-QueueCooldownSkip -Entry $entry), (Format-QueueUsageReading -Windows $Windows))
}

function Update-QueueHourlyUsage {
    <# The watcher's own usage check, whether or not a task is waiting: a provider can reset an account early
       and a reading can be wrong, and otherwise usage is only read when a task needs an account. Reads at
       most one account per call, the one with the oldest reading, when that is older than MaxAgeMinutes, so a
       slow CLI never holds up the watcher for long. The reading goes to the shared usage cache, so watchers of
       several projects share it; the probe is claimed and backs off as Invoke-QueueQuotaRecheck does. Ends a
       quota cooldown under the usual rules. Returns $null when nothing was read, otherwise
       @{ Account; Freed (a cooldown ended or usage fell); Line (what to log, '' when nothing notable) }. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$RunRoot, [Parameter(Mandatory)][string]$RepoRoot,
        [double]$MaxAgeMinutes = 60, [datetime]$Now = (Get-Date))
    if (Get-QueueFakeGitHubRoot) { return $null }
    $cache = Read-QueueJson -Path (Join-Path (Get-QueueAccountStateRoot -RunRoot $RunRoot) 'usage-cache.json')
    $nowUnix = ([DateTimeOffset]$Now).ToUnixTimeSeconds()
    $due = @(foreach ($account in @(Get-QueueAccounts -Config $Config)) {
            if ($account.Provider -notin $script:QueueMeteredProviders -or (Test-QueueApiAccount $account)) { continue }
            $old = if ($null -ne $cache -and $cache.PSObject.Properties.Name -contains $account.Key) { $cache.($account.Key) } else { $null }
            $at = if ($null -ne $old) { [long]$old.at } else { [long]0 }
            if ($nowUnix - $at -ge $MaxAgeMinutes * 60) { [pscustomobject]@{ Account = $account; At = $at; Windows = $(if ($null -ne $old) { $old.windows } else { $null }) } }
        })
    if ($due.Count -eq 0) { return $null }
    $inFlight = Get-QueueInFlightAccounts -StateRoot $RunRoot
    $state = Get-QueueAccountState -RunRoot $RunRoot
    $reader = { param($account, $notBefore) Get-QueueAccountUsageWindows -Account $account -RunRoot $RunRoot -RepoRoot $RepoRoot -CacheSeconds 60 -NotBefore $notBefore }
    foreach ($item in @($due | Sort-Object At)) {
        $account = $item.Account
        $busy = $inFlight.ContainsKey($account.Key) -and [int]$inFlight[$account.Key] -gt 0
        # As when choosing an account: the Antigravity CLI is left alone while its one run is in flight.
        if ($busy -and $account.Provider -eq 'antigravity') { continue }
        $entry = if (Test-QueueAccountCoolingDown -State $state -Key $account.Key -Now $Now) { $state[$account.Key] } else { $null }
        $since = $null
        if ($null -ne $entry -and $entry.since) { try { $since = [datetime]$entry.since } catch { } }
        $check = Invoke-QueueQuotaRecheck -RunRoot $RunRoot -Account $account -Reader $reader -Since $since -Now $Now `
            -IntervalMinutes ([double](Get-QueueConfigValue -Config $Config -Name 'QuotaRecheckMinutes' -Default 5))
        if (-not $check.Probed) { continue }   # another watcher is reading it, or a failed read backs off
        if ($check.Error) {
            return [pscustomobject]@{ Account = $account.Key; Freed = $false; Line = ('Usage check: {0} could not be read, next try {1:HH:mm}: {2}' -f $account.Key, $check.NextAt, $check.Error) }
        }
        if ($null -ne $entry -and -not $busy) {
            $line = Clear-QueueContradictedCooldown -Config $Config -RunRoot $RunRoot -Account $account -Windows $check.Windows -Now $Now
            if ($line) { return [pscustomobject]@{ Account = $account.Key; Freed = $true; Line = $line } }
        }
        # Usage only falls when a window was reset (or an earlier reading was wrong).
        $fell = $false
        foreach ($name in @('FiveHour', 'Weekly')) {
            $before = if ($null -ne $item.Windows) { $item.Windows.$name } else { $null }
            $after = if ($null -ne $check.Windows) { $check.Windows.$name } else { $null }
            if ($null -ne $before -and $null -ne $after -and $null -ne $before.UsedPercent -and $null -ne $after.UsedPercent -and
                [double]$after.UsedPercent -le [double]$before.UsedPercent - 1) { $fell = $true }
        }
        return [pscustomobject]@{ Account = $account.Key; Freed = $fell; Line = $(if ($fell) { 'Usage check: {0} has more quota than last recorded; {1}' -f $account.Key, (Format-QueueUsageReading -Windows $check.Windows) } else { '' }) }
    }
    return $null
}

function Format-QueueCooldownSkip {
    param([Parameter(Mandatory)][hashtable]$Entry, [string]$Note = '')
    $until = [DateTimeOffset]::Parse([string]$Entry.until, [Globalization.CultureInfo]::InvariantCulture).ToLocalTime()
    $since = ''
    if ($Entry.since) { try { $since = ', set {0:MM-dd HH:mm}' -f [DateTimeOffset]::Parse([string]$Entry.since, [Globalization.CultureInfo]::InvariantCulture).ToLocalTime() } catch { } }
    return ('persisted cooldown until {0:yyyy-MM-dd HH:mm zzz} ({1}{2}){3}' -f $until, $Entry.reason, $since, $Note)
}

function Get-QueueConfigValue {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Name, $Default)
    if ($Config -is [hashtable] -and $Config.ContainsKey($Name) -and $null -ne $Config[$Name]) { return $Config[$Name] }
    return $Default
}

function Get-QueueAccountLastUsed {
    param([hashtable]$State, [string]$Key)
    if ($State.ContainsKey($Key) -and -not [string]::IsNullOrWhiteSpace([string]$State[$Key].lastUsed)) {
        return [datetime]::Parse([string]$State[$Key].lastUsed)
    }
    return [datetime]::MinValue
}

function Select-QueueBest {
    param([object[]]$Items, [scriptblock]$Better)
    $best = $null
    foreach ($item in $Items) { if ($null -eq $best -or (& $Better $item $best)) { $best = $item } }
    return $best
}

function Select-QueueAgentAccount {
    <#
        Picks the account for the next task (quota-aware ranking).

        Only providers allowed by the runner agent and the task's own `agent:` affinity compete. An
        account is skipped while cooling down, when its login is rejected, when a usage window is
        exhausted, or when it is below the hard reserve. Among the rest, in tiers:
          1. whole-task: both windows above the headroom floors. Prefer fewer in flight, then the
             greatest weekly target deficit per hour until reset. If all of those accounts are at
             target, compare actual weekly headroom per hour instead.
          2. blind: usage could not be read (CLI changed, timeout). Provider order, then least recently used.
          3. unmetered: local models (qwen). Used before idling.
        Antigravity accounts (opt-in: listed in AutoOrder or pinned) are metered like Claude and Codex.
          4. wait: no whole-task account now, but one refills within MaxReadyWaitSeconds -> RetryAt.
          5. fallback: the least-short account runs rather than idling for hours.
        A pinned account still has to clear login and hard reserves. Returns Account = $null with
        RetryAt when nothing can run. -QuotaReader {param($account)} returns @{FiveHour;Weekly} or throws.

        -TaskAccount is the issue's own `account: provider:name` pin (Get-QueueTaskAccount). It intersects
        with the watcher's -PinnedAccount and the agent filters, and it is strict: only that account
        competes, so a busy, cooling-down or spent pinned account gives Account = $null with RetryAt
        (the issue waits; nothing falls back to another subscription or to API credits).
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$RunRoot,
        [string]$RunnerAgent = 'auto',
        [string]$TaskAgent = 'any',

        # 'high' keeps the local Qwen model off the task unless the owner pinned it (task or watcher).
        [string]$Difficulty = '',
        [string]$PinnedAccount = 'auto',
        [string]$TaskAccount = 'auto',
        [datetime]$Now = (Get-Date),
        [AllowNull()][scriptblock]$QuotaReader = $null,
        # Parallel slots: account key -> runs already in flight on it. Within every tier the account
        # with fewer runs in flight goes first, so slots spread over the accounts before any one takes
        # a second task; each run is also charged InFlightCost (5h and weekly percent) for the floors.
        [hashtable]$InFlight = @{},
        [switch]$ForReview,
        [switch]$Preflight,
        [int]$AdmittedIssueNumber,
        [scriptblock]$ResetInvoker,
        [scriptblock]$ConfirmResetAdmission
    )
    $nowUtc = [DateTimeOffset]$Now
    $allowed = @($Config.AutoOrder)
    if ($RunnerAgent -ne 'auto') { $allowed = @($RunnerAgent) }
    elseif ($TaskAgent -eq 'antigravity') { $allowed = @('antigravity') }
    # An explicit task account pin names its provider even when AutoOrder leaves that provider out.
    elseif ($TaskAccount -and $TaskAccount -ne 'auto' -and $TaskAccount.Contains(':')) { $allowed = @(($TaskAccount -split ':', 2)[0]) }
    if ($TaskAgent -ne 'any') { $allowed = @($allowed | Where-Object { $_ -eq $TaskAgent }) }
    if ($ForReview) { $allowed = @($allowed | Where-Object { $_ -ne 'antigravity' }) }
    # Complex and modeling work runs on Claude or Codex. Modeling also runs on Antigravity, but only when the
    # task or the watcher asks for it (agent, account pin or -Agent), never from AutoOrder.
    $tierProviders = @('claude', 'codex')
    if ($Difficulty -eq 'modeling' -and ($RunnerAgent -eq 'antigravity' -or $TaskAgent -eq 'antigravity' -or
            ($TaskAccount -and $TaskAccount.StartsWith('antigravity:')))) { $tierProviders += 'antigravity' }
    if ($Difficulty -in @('complex', 'modeling')) { $allowed = @($allowed | Where-Object { $_ -in $tierProviders }) }
    # Qwen runs only genuinely simple work, one local run at a time: never a
    # high-difficulty task or a review unless pinned to it, and never beside another Qwen run.
    $qwenPinned = $RunnerAgent -eq 'qwen' -or $TaskAgent -eq 'qwen'
    if (-not $qwenPinned -and $Difficulty -ne 'low') { $allowed = @($allowed | Where-Object { $_ -ne 'qwen' }) }
    if (@($InFlight.Keys | Where-Object { ([string]$_).StartsWith('qwen:') -and [int]$InFlight[$_] -gt 0 }).Count -gt 0) {
        $allowed = @($allowed | Where-Object { $_ -ne 'qwen' })
    }
    $accounts = @(Get-QueueAccounts -Config $Config)
    # The unelevated Windows backend does not provision shared sandbox users.
    # All paid Codex homes may compete; quota and cooldown still apply per account.
    $candidates = @($accounts | Where-Object { $allowed -contains $_.Provider })
    if ($PinnedAccount -ne 'auto') {
        $candidates = @($candidates | Where-Object { $_.Name -eq $PinnedAccount -or $_.Key -eq $PinnedAccount })
    }
    $taskPinned = $TaskAccount -and $TaskAccount -ne 'auto'
    if ($taskPinned) {
        $candidates = @($candidates | Where-Object { $_.Key -eq $TaskAccount })
        if ($candidates.Count -eq 0) {
            # Admission (Get-QueueTaskAccountProblem, Get-QueueTaskRunnerConflict) normally refuses these
            # first; this is the selector's own word on why the pin cannot be honoured here.
            $pinned = @($accounts | Where-Object { $_.Key -eq $TaskAccount }) | Select-Object -First 1
            $why = if ($null -eq $pinned) { 'it is not an enabled account of this queue' }
            elseif (-not (Test-QueueAccountPinMatch -RunnerAccount $PinnedAccount -Key $TaskAccount)) { "this watcher is pinned to account '$PinnedAccount'" }
            elseif ($RunnerAgent -ne 'auto' -and $RunnerAgent -ne $pinned.Provider) { "this watcher runs only '$RunnerAgent'" }
            elseif ($TaskAgent -ne 'any' -and $TaskAgent -ne $pinned.Provider) { "the task's agent is '$TaskAgent'" }
            elseif ($pinned.Provider -eq 'qwen' -and $Difficulty -in @('complex', 'modeling')) { "difficulty $Difficulty does not run on Qwen" }
            elseif ($pinned.Provider -eq 'antigravity' -and $Difficulty -eq 'complex') { 'difficulty complex runs only on Claude or Codex' }
            elseif ($pinned.Provider -eq 'qwen' -and @($InFlight.Keys | Where-Object { ([string]$_).StartsWith('qwen:') -and [int]$InFlight[$_] -gt 0 }).Count -gt 0) { $null }
            elseif ($ForReview) { 'reviews do not use task pins' }
            else { 'the runner or difficulty excludes it' }
            if ($null -eq $why) {
                # One local Qwen run at a time: the pinned Qwen account is busy, a wait.
                return [pscustomobject]@{ Account = $null; RetryAt = $Now.AddMinutes(5); Reason = "Pinned account '$TaskAccount' (no fallback): another Qwen run is in flight."
                    Tier = 'none'; Skipped = @([pscustomobject]@{ Name = $TaskAccount; Kind = 'temporary'; Reason = 'in flight' }); Candidates = @() }
            }
            return [pscustomobject]@{ Account = $null; RetryAt = $null; Reason = "Pinned account '$TaskAccount' cannot run this task: $why."; Tier = 'none'; Skipped = @(); Candidates = @() }
        }
    }
    # Console API credits are the last resort, after every subscription (and Qwen for low
    # work): only a high-difficulty task may spend them (a pin to the account still needs high), never
    # a review, judgment or check-in (they pass no difficulty), and only while the free-only setup holds.
    $apiAccounts = @($candidates | Where-Object { -not $ForReview -and (Test-QueueApiAccount $_) })
    $candidates = @($candidates | Where-Object { -not (Test-QueueApiAccount $_) })
    $none = { param($reason, $retry, $skipped)
        if ($taskPinned) {
            # Say what holds the pinned account itself back: that is what the issue waits for.
            $detail = @(@($skipped) | Where-Object { $null -ne $_ -and [string]$_.Name -eq $TaskAccount } | ForEach-Object { [string]$_.Reason })
            $reason = "Pinned account '$TaskAccount' (no fallback): " + $(if ($detail.Count) { $detail -join '; ' } else { $reason })
        }
        [pscustomobject]@{ Account = $null; RetryAt = $retry; Reason = $reason; Tier = 'none'; Skipped = @($skipped); Candidates = @() } }
    if ($candidates.Count -eq 0 -and $apiAccounts.Count -eq 0) {
        $reason = 'No configured account matches this runner/task.'
        return (& $none $reason $null @())
    }

    $skipped = [Collections.Generic.List[object]]::new()
    $retryTimes = [Collections.Generic.List[datetime]]::new()
    $tryApi = {
        foreach ($api in $apiAccounts) {
            if ($Difficulty -notin @('high', 'complex', 'modeling')) { $skipped.Add([pscustomobject]@{ Name = $api.Key; Reason = 'API credits are kept for high-difficulty tasks' }); continue }
            if (Test-QueueAccountCoolingDown -State $state -Key $api.Key -Now $Now) {
                $skipped.Add([pscustomobject]@{ Name = $api.Key; Reason = ("cooling down until {0:HH:mm} ({1})" -f ([datetime]$state[$api.Key].until), $state[$api.Key].reason) })
                continue
            }
            $status = Get-QueueApiStatus -Account $api -Now $Now
            if (-not $status.Eligible) { $skipped.Add([pscustomobject]@{ Name = $api.Key; Reason = "API credits unavailable: $($status.Reason)" }); continue }
            return [pscustomobject]@{ Account = $api; RetryAt = $null; Reason = "no subscription can run it; API credits: $($status.Reason)"; Tier = 'api-credits'; Skipped = @($skipped); Candidates = @() }
        }
        return $null
    }
    $state = Get-QueueAccountState -RunRoot $RunRoot
    $resetEnabled = $AdmittedIssueNumber -gt 0 -and -not $ForReview -and
        (Get-QueueConfigValue -Config $Config -Name 'RedeemBankedResets' -Default $false) -and
        (@(Get-QueueResetCommand -Config $Config).Count -gt 0 -or $null -ne $ResetInvoker) -and
        ($null -ne $ResetInvoker -or -not (Get-QueueFakeGitHubRoot))
    if ($candidates.Count -eq 0) {
        $pick = & $tryApi
        if ($null -ne $pick) { return $pick }
        return (& $none 'No subscription account matches this runner/task and the API credits account cannot run it.' $null $skipped)
    }
    # The usage reader is set before the cooldown pass: a quota cooldown is rechecked from fresh usage.
    $canRecheck = $true
    if ($null -eq $QuotaReader) {
        $repoRoot = Get-QueueRepoRoot
        # notBefore (unix s): a fresh read for a recheck; a cached reading counts only if taken since then.
        $QuotaReader = { param($account, $notBefore = 0)
            if ($notBefore -gt 0) { Get-QueueAccountUsageWindows -Account $account -RunRoot $RunRoot -RepoRoot $repoRoot -CacheSeconds 60 -NotBefore $notBefore }
            else { Get-QueueAccountUsageWindows -Account $account -RunRoot $RunRoot -RepoRoot $repoRoot } }
    }
    $reserve = [double](Get-QueueConfigValue -Config $Config -Name 'MandatoryReservePercent' -Default 10.0)
    # The watcher and its slots opt in through their run config. Gates start with ordinary ranking.
    $drain = [bool](Get-QueueConfigValue -Config $Config -Name 'Drain' -Default $false)
    if ($drain) {
        $reserve = [double](Get-QueueConfigValue -Config $Config -Name 'DrainReservePercent' -Default 1.0)
    }
    $recheckMinutes = [double](Get-QueueConfigValue -Config $Config -Name 'QuotaRecheckMinutes' -Default 5)

    $live = [Collections.Generic.List[object]]::new()
    $resetCandidates = [Collections.Generic.List[object]]::new()
    foreach ($account in $candidates) {
        if (Test-QueueAccountCoolingDown -State $state -Key $account.Key -Now $Now) {
            $entry = $state[$account.Key]
            $until = [datetime]$entry.until
            $reason = [string]$entry.reason
            $note = ''
            $retry = $until
            # Signing in again ends a login cooldown, instead of waiting it out.
            if ($reason -eq 'login' -and (Test-QueueCredentialsRenewed -Account $account -Since ([string]$entry.since)) -and
                (Clear-QueueStaleQuotaCooldown -RunRoot $RunRoot -Account $account -Until ([string]$entry.until) -Reason $reason)) {
                Write-Host ("QUEUE_LOGIN_COOLDOWN_CLEARED account={0}: signed in again since the failed run" -f $account.Key)
                $entry.until = ''; $entry.reason = ''; $entry.since = ''
            }
            # A quota cooldown may rest on a wrong reading or a limit that recovered early: recheck it from
            # fresh usage (bounded, shared), unless a run is still in flight on the account.
            if ($canRecheck -and $account.Provider -in $script:QueueMeteredProviders -and (Get-QueueQuotaCooldownKind -Reason $reason) -and
                -not ($InFlight.ContainsKey($account.Key) -and [int]$InFlight[$account.Key] -gt 0)) {
                $since = $null
                if ($entry.since) { try { $since = [datetime]$entry.since } catch { } }
                $recheck = Invoke-QueueQuotaRecheck -RunRoot $RunRoot -Account $account -Reader $QuotaReader -Since $since -Now $Now -IntervalMinutes $recheckMinutes
                if ($recheck.Probed -and -not $recheck.Error) {
                    $verdict = Test-QueueQuotaCooldownStale -Windows $recheck.Windows -Reason $reason -Since $since -Now $Now -Reserve $reserve
                    if ($verdict.Stale -and (Clear-QueueStaleQuotaCooldown -RunRoot $RunRoot -Account $account -Until ([string]$entry.until) -Reason $reason)) {
                        Write-Host ("QUEUE_QUOTA_COOLDOWN_CLEARED account={0}: {1} contradicted by a fresh {2}" -f $account.Key,
                            (Format-QueueCooldownSkip -Entry $entry), (Format-QueueUsageReading -Windows $recheck.Windows -NowUtc $nowUtc))
                        $entry.until = ''; $entry.reason = ''; $entry.since = ''
                    }
                    else { $note = "; fresh recheck kept it: $($verdict.Why) ($(Format-QueueUsageReading -Windows $recheck.Windows -NowUtc $nowUtc))" }
                }
                elseif ($recheck.Error) { $note = "; recheck failed: $($recheck.Error)" }
                if ($entry.until) {
                    $note += ('; next quota recheck {0:HH:mm}' -f $recheck.NextAt)
                    if ($recheck.NextAt -lt $retry) { $retry = $recheck.NextAt }
                }
            }
            if ($entry.until) {
                $retryTimes.Add($retry)
                $kind = if ($reason -match '^model\b') { 'model' } elseif ($reason -eq 'login') { 'login' } else { 'temporary' }
                $prefix = if ($kind -eq 'login') { 'SIGN IN NEEDED - run PING_ALL_ACCOUNTS.cmd; ' } else { '' }
                $skipped.Add([pscustomobject]@{ Name = $account.Key; Kind = $kind; Reason = ($prefix + (Format-QueueCooldownSkip -Entry $entry -Note $note)) })
                if ($resetEnabled -and $account.Provider -eq 'codex' -and $reason -in @('capacity stop', 'quota window exhausted') -and
                    -not $InFlight[$account.Key]) { $resetCandidates.Add($account) }
                continue
            }
        }
        if (($ForReview -or $account.Provider -eq 'antigravity') -and $InFlight.ContainsKey($account.Key) -and [int]$InFlight[$account.Key] -gt 0) {
            $retryTimes.Add($Now.AddMinutes(1))
            $skipped.Add([pscustomobject]@{ Name = $account.Key; Kind = 'temporary'; Reason = 'in flight' })
            continue
        }
        $live.Add($account)
    }

    $defaultFloor = Get-QueueConfigValue -Config $Config -Name 'HeadroomFloor' -Default @{ FiveHour = 40.0; Weekly = 15.0 }
    $floors = @{}
    $maxWait = [int](Get-QueueConfigValue -Config $Config -Name 'MaxReadyWaitSeconds' -Default 1800)
    $order = @($Config.AutoOrder)

    $known = [Collections.Generic.List[object]]::new()
    $blind = [Collections.Generic.List[object]]::new()
    $unmetered = [Collections.Generic.List[object]]::new()
    $index = -1
    foreach ($account in $live) {
        $index++
        $record = [pscustomobject]@{
            Account = $account; Index = $index; LastUsed = (Get-QueueAccountLastUsed -State $state -Key $account.Key)
            Busy = $(if ($InFlight.ContainsKey($account.Key)) { [int]$InFlight[$account.Key] } else { 0 })
            ProviderRank = $(if ([Array]::IndexOf([string[]]$order, [string]$account.Provider) -ge 0) { [Array]::IndexOf([string[]]$order, [string]$account.Provider) } else { $order.Count })
        }
        if ($account.Provider -notin $script:QueueMeteredProviders) { $unmetered.Add($record); continue }
        if (-not $floors.ContainsKey($account.Provider)) {
            $samples = @((Read-QueueJson -Path (Get-QueueTaskCostPath -RunRoot $RunRoot -Provider $account.Provider)) | Where-Object { $null -ne $_ })
            $floors[$account.Provider] = Get-QueueAdaptiveHeadroomFloor -Samples $samples -Default $defaultFloor
        }
        $floor = if ($drain) { @{ FiveHour = 0.0; Weekly = 0.0 } } else { $floors[$account.Provider] }

        $windows = $null
        $readError = ''
        try { $windows = & $QuotaReader $account }
        catch { $readError = $_.Exception.Message }
        if ($readError -or $null -eq $windows -or $null -eq $windows.FiveHour -or $null -eq $windows.Weekly -or
            $null -eq $windows.FiveHour.UsedPercent -or $null -eq $windows.Weekly.UsedPercent) {
            # A signed-out CLI can answer with no numbers and no error, so ask it directly.
            $rejected = $readError -match $script:QueueLoginRejectedPattern
            $signIn = if ($rejected) { 'signed-out' } else { Get-QueueAccountSignInStatus -Account $account }
            if ($signIn -eq 'signed-out') {
                $retryTimes.Add($Now.AddMinutes($recheckMinutes))
                $detail = if ($readError) { " ($readError)" } else { '' }
                $skipped.Add([pscustomobject]@{ Name = $account.Key; Kind = 'login'; Reason = "SIGN IN NEEDED - run PING_ALL_ACCOUNTS.cmd$detail" })
                Write-Warning ("QUEUE_ACCOUNT_LOGIN_EXPIRED account={0}: SIGN IN NEEDED. Run PING_ALL_ACCOUNTS.cmd; the account is skipped until then." -f $account.Key)
                Show-QueueSignInNeeded -RunRoot $RunRoot -Account $account
                continue
            }
            if ($signIn -eq 'signed-in') { Clear-QueueSignInNeeded -RunRoot $RunRoot -Account $account }
            $problem = if ($readError) { "usage unreadable: $readError" } else { 'usage windows unavailable' }
            if ($account.Provider -eq 'antigravity') {
                $retryTimes.Add($Now.AddMinutes($recheckMinutes))
                $skipped.Add([pscustomobject]@{ Name = $account.Key; Kind = 'temporary'; Reason = $problem })
            }
            else {
                # Usage could not be read (CLI changed, timeout, offline). Not a reason to stall the queue.
                $blind.Add($record)
                $skipped.Add([pscustomobject]@{ Name = $account.Key; Reason = "$problem, ranked blind" })
            }
            continue
        }
        Clear-QueueSignInNeeded -RunRoot $RunRoot -Account $account
        $busy = $record.Busy
        if ($resetEnabled -and $account.Provider -eq 'codex' -and $busy -eq 0 -and
            [double]$windows.Weekly.UsedPercent -ge 95 -and
            [double]$windows.FiveHour.UsedPercent -lt (100 - $reserve) -and
            ([double]$windows.Weekly.UsedPercent -gt (100 - $reserve) -or $PinnedAccount -ne 'auto')) {
            $resetCandidates.Add($account)
            continue
        }
        if ($busy -gt 0) {
            $cost = Get-QueueConfigValue -Config $Config -Name 'InFlightCost' -Default @{ FiveHour = 15.0; Weekly = 3.0 }
            $windows = [pscustomobject]@{
                FiveHour = [pscustomobject]@{ UsedPercent = [Math]::Min(99.9, [double]$windows.FiveHour.UsedPercent + $busy * [double]$cost.FiveHour); ResetsAt = $windows.FiveHour.ResetsAt }
                Weekly   = [pscustomobject]@{ UsedPercent = [Math]::Min(99.9, [double]$windows.Weekly.UsedPercent + $busy * [double]$cost.Weekly); ResetsAt = $windows.Weekly.ResetsAt }
            }
        }

        $exhausted = @(@($windows.FiveHour, $windows.Weekly) | Where-Object { [double]$_.UsedPercent -ge 100 })
        if ($exhausted.Count -gt 0) {
            $resets = @($exhausted | Where-Object { $null -ne $_.ResetsAt } | ForEach-Object { [long]$_.ResetsAt } | Sort-Object -Descending)
            $resumeAt = if ($resets.Count -gt 0) { [DateTimeOffset]::FromUnixTimeSeconds($resets[0]).AddMinutes(1).LocalDateTime } else { $Now.AddMinutes(30) }
            Set-QueueAccountCooldown -RunRoot $RunRoot -Account $account -Until $resumeAt -Reason 'quota window exhausted'
            # The cooldown is rechecked from fresh usage, so the task is reconsidered at the next recheck.
            $retryTimes.Add($(if ($canRecheck) { @($resumeAt, $Now.AddMinutes($recheckMinutes)) | Sort-Object | Select-Object -First 1 } else { $resumeAt }))
            $skipped.Add([pscustomobject]@{ Name = $account.Key; Kind = 'temporary'; Reason = ("quota exhausted now ({0}); cooling down until {1:yyyy-MM-dd HH:mm zzz}, rechecked every {2} min" -f
                        (Format-QueueUsageReading -Windows $windows -NowUtc $nowUtc), [DateTimeOffset]$resumeAt, $recheckMinutes) })
            continue
        }

        $readiness = Get-QueueAgentAccountReadiness -Windows $windows -Floor $floor -ReservePercent $reserve -NowUtc $nowUtc
        if ($readiness.BelowReserve) {
            $clears = if ($null -ne $readiness.ReserveClearsAtUtc) { ([DateTimeOffset]$readiness.ReserveClearsAtUtc).LocalDateTime } else { $Now.AddMinutes(30) }
            $retryTimes.Add($clears)
            $skipped.Add([pscustomobject]@{ Name = $account.Key; Kind = 'temporary'; Reason = ("{0} headroom below the {1}% hard reserve ({2})" -f ($readiness.ReserveWindows -join ' and '), $reserve, (Format-QueueAgentHeadroom -Readiness $readiness)) })
            continue
        }
        $weekly = Get-QueueWeeklyUsageScore -UsedPercent $windows.Weekly.UsedPercent -TargetPercent $account.WeeklyUsageTargetPercent -ResetsAt $windows.Weekly.ResetsAt -NowUtc $nowUtc
        $record | Add-Member -NotePropertyName Windows -NotePropertyValue $windows
        $record | Add-Member -NotePropertyName Readiness -NotePropertyValue $readiness
        $record | Add-Member -NotePropertyName Weekly -NotePropertyValue $weekly
        $record | Add-Member -NotePropertyName FiveHourUsed -NotePropertyValue ([double]$windows.FiveHour.UsedPercent)
        $known.Add($record)
    }

    $result = { param($record, $tier, $reason)
        [pscustomobject]@{ Account = $record.Account; RetryAt = $null; Reason = $reason; Tier = $tier; Skipped = @($skipped); Candidates = @($known) } }

    $whole = @($known | Where-Object { $_.Readiness.Ready })
    if ($whole.Count -gt 0) {
        $better = { param($a, $b) Test-QueueCandidateBetter -A $a -B $b }
        if ($drain) {
            # Fewest in flight first (spread over accounts), then the least weekly, then rolling, headroom left.
            $better = { param($a, $b)
                if ($a.Busy -ne $b.Busy) { return ($a.Busy -lt $b.Busy) }
                if ($a.Readiness.WeeklyHeadroom -ne $b.Readiness.WeeklyHeadroom) { return ($a.Readiness.WeeklyHeadroom -lt $b.Readiness.WeeklyHeadroom) }
                if ($a.Readiness.FiveHourHeadroom -ne $b.Readiness.FiveHourHeadroom) { return ($a.Readiness.FiveHourHeadroom -lt $b.Readiness.FiveHourHeadroom) }
                return (Test-QueueCandidateBetter -A $a -B $b -UseHeadroom) }
        }
        $best = Select-QueueBest -Items $whole -Better $better
        $ranking = if ($drain) { 'drain: fewest in flight, then least weekly and rolling headroom' }
        elseif ($best.Weekly.TargetDeficit -gt 0) { 'fewest in flight, then highest weekly target score' }
        else { 'fewest in flight; all whole-task accounts in that group met their targets; ranked by weekly headroom score' }
        return (& $result $best 'whole-task' ("{0}; {1}" -f $ranking, (Format-QueueCandidateUsage -Record $best)))
    }
    if ($blind.Count -gt 0) {
        $best = Select-QueueBest -Items $blind -Better { param($a, $b)
            if ($a.Busy -ne $b.Busy) { return ($a.Busy -lt $b.Busy) }
            if ($a.ProviderRank -ne $b.ProviderRank) { return ($a.ProviderRank -lt $b.ProviderRank) }
            if ($a.LastUsed -ne $b.LastUsed) { return ($a.LastUsed -lt $b.LastUsed) }
            return ($a.Index -lt $b.Index) }
        return (& $result $best 'blind' 'usage unknown for every metered account; provider order, then least recently used')
    }
    if ($unmetered.Count -gt 0) {
        $best = Select-QueueBest -Items $unmetered -Better { param($a, $b)
            if ($a.Busy -ne $b.Busy) { return ($a.Busy -lt $b.Busy) }
            if ($a.LastUsed -ne $b.LastUsed) { return ($a.LastUsed -lt $b.LastUsed) }
            return ($a.Index -lt $b.Index) }
        return (& $result $best 'unmetered' 'no metered account holds a whole task; using a local model')
    }
    if ($known.Count -gt 0) {
        # Nothing can finish a task now. A window that refills soon is worth waiting for; a distant one is not.
        $readyTimes = @($known | Where-Object { $null -ne $_.Readiness.ReadyAtUtc } | ForEach-Object { ([DateTimeOffset]$_.Readiness.ReadyAtUtc).LocalDateTime } | Sort-Object)
        if ($readyTimes.Count -gt 0 -and ($readyTimes[0] - $Now).TotalSeconds -le $maxWait) {
            foreach ($record in $known) {
                $skipped.Add([pscustomobject]@{ Name = $record.Account.Key; Kind = 'temporary'; Reason = ("{0} headroom below the floor ({1})" -f ($record.Readiness.ShortWindows -join ' and '), (Format-QueueAgentHeadroom -Readiness $record.Readiness)) })
            }
            $retry = @($retryTimes.ToArray() + $readyTimes[0] | Sort-Object)[0]
            return (& $none 'No account holds a whole task yet; the soonest window refill is close enough to wait for.' $retry $skipped)
        }
        $best = Select-QueueBest -Items $known -Better { param($a, $b)
            if ($a.Busy -ne $b.Busy) { return ($a.Busy -lt $b.Busy) }
            if ($a.Readiness.Shortfall -ne $b.Readiness.Shortfall) { return ($a.Readiness.Shortfall -lt $b.Readiness.Shortfall) }
            return (Test-QueueCandidateBetter -A $a -B $b -UseHeadroom) }
        return (& $result $best 'fallback' ("every account is below its floor; fewest in flight, then least short (weekly headroom score breaks ties); {0}" -f (Format-QueueCandidateUsage -Record $best)))
    }
    foreach ($candidate in $resetCandidates) {
        # Only the locked child may confirm live admission and contact the reset service.
        if ($Preflight) { return (& $result ([pscustomobject]@{ Account = $candidate }) 'pending-reset' 'Requires admission and a banked reset.') }
        try {
            # Cooling-down accounts bypass normal ranking. The configured redeem command checks live eligibility.
            $reset = Invoke-QueueBankedReset -Config $Config -Account $candidate -StateRoot $RunRoot -IssueNumber $AdmittedIssueNumber `
                -RollingReserve $reserve -Invoker $ResetInvoker -ConfirmAdmission $ConfirmResetAdmission
            if ($null -eq $ResetInvoker) {
                try { Sync-QueueResetAudit -RunRoot $RunRoot -MasterIssue ([string]$Config.MasterIssue) }
                catch { Write-Warning "Banked reset audit pending: $($_.Exception.Message)" }
            }
            $refreshed = if ($null -ne $reset.limits) { ConvertTo-CodexUsageWindows -RateLimitResponse $reset.limits } else { $null }
            if ($reset.outcome -in @('reset', 'alreadyRedeemed', 'nothingToReset', 'belowThreshold') -and
                $null -ne $refreshed -and $null -ne $refreshed.FiveHour -and $null -ne $refreshed.Weekly) {
                $ready = Get-QueueAgentAccountReadiness -Windows $refreshed -Floor @{ FiveHour = 0; Weekly = 0 } -ReservePercent $reserve -NowUtc $nowUtc
                if (-not $ready.BelowReserve -and $ready.FiveHourHeadroom -gt 0 -and $ready.WeeklyHeadroom -gt 0) {
                    Set-QueueAccountCooldown -RunRoot $RunRoot -Account $candidate -Until $Now -Reason ''
                    if ($null -eq $ResetInvoker) { Set-QueueCachedUsage -RunRoot $RunRoot -Key $candidate.Key -Windows $refreshed }
                    return (& $result ([pscustomobject]@{ Account = $candidate }) 'banked-reset' "Fresh Codex capacity after $($reset.outcome).")
                }
            }
        }
        catch { Write-Warning "Banked reset unavailable for $($candidate.Key): $($_.Exception.Message)" }
        $retryTimes.Add($Now.AddMinutes(10))
    }
    $pick = & $tryApi
    if ($null -ne $pick) { return $pick }
    $retry = @($retryTimes | Sort-Object | Select-Object -First 1)
    $retryAt = if ($retry.Count -gt 0) { $retry[0] } else { $Now.AddMinutes(5) }
    # Say what actually holds the accounts back: a cooling-down account is not a login failure.
    $kinds = @($skipped | ForEach-Object { if ($_.PSObject.Properties.Name -contains 'Kind') { [string]$_.Kind } else { '' } })
    $reason = if ($kinds.Count -gt 0 -and @($kinds | Where-Object { $_ -ne 'login' }).Count -eq 0) { 'No account is logged in: sign in again to the accounts listed.' }
    else { 'No account can take the task now: each matching account is cooling down, exhausted, below its hard reserve or logged out.' }
    return (& $none $reason $retryAt $skipped)
}

function Format-QueueCandidateUsage {
    param([Parameter(Mandatory)]$Record)
    $weekly = $Record.Weekly
    return ('{0}; weekly used {1:0.##}% (target {2:0.##}%, deficit {3:0.####} pp); reset-aware scores {4:G4} target, {5:G4} headroom (pp/h); {6} in flight' -f
        (Format-QueueAgentHeadroom -Readiness $Record.Readiness), $weekly.UsedPercent, $weekly.TargetPercent,
        $weekly.TargetDeficit, $weekly.TargetScore, $weekly.HeadroomScore, $Record.Busy)
}

function Format-QueueAccountSelection {
    <# Human-readable lines for the console and the dry run. #>
    param([Parameter(Mandatory)]$Selection)
    $lines = @()
    foreach ($skip in @($Selection.Skipped)) { $lines += ("  skipped {0}: {1}" -f $skip.Name, $skip.Reason) }
    foreach ($record in @($Selection.Candidates)) {
        if ($null -ne $Selection.Account -and $record.Account.Key -eq $Selection.Account.Key) { continue }
        $lines += ("  passed over {0}: {1}" -f $record.Account.Key, (Format-QueueCandidateUsage -Record $record))
    }
    if ($null -ne $Selection.Account) { $lines += ("  chose {0} [{1}] {2}" -f $Selection.Account.Key, $Selection.Tier, $Selection.Reason) }
    return $lines
}

function Set-QueueAgentAccountEnvironment {
    param([Parameter(Mandatory)]$Account)
    # An ambient API key would bill a subscription run to API credits (claude -p prefers the key), and
    # the API account gets its key through a per-run apiKeyHelper, never the environment.
    foreach ($name in @('ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN')) { Set-QueueEnvironmentValue -Name $name -Value $null }
    switch ($Account.Provider) {
        'claude' { if ($Account.Home) { $env:CLAUDE_CONFIG_DIR = $Account.Home } }
        'codex' {
            $env:CODEX_HOME = $Account.Home
            $env:AGENT_QUEUE_WINDOWS_SANDBOX = $Account.WindowsSandbox
        }
    }
}

function Register-QueueAccountUse {
    param([Parameter(Mandatory)][string]$RunRoot, [Parameter(Mandatory)]$Account)
    # Parallel slots share this file: read-modify-write under the state lock.
    Invoke-QueueStateLocked -Name (Join-Path (Get-QueueAccountStateRoot -RunRoot $RunRoot) 'account-state.json') -Action {
        $state = Get-QueueAccountState -RunRoot $RunRoot
        if (-not (Test-QueueAccountCoolingDown -State $state -Key $Account.Key)) {
            $state[$Account.Key] = @{ lastUsed = ''; until = ''; reason = ''; since = '' }
        }
        $state[$Account.Key].lastUsed = (Get-Date).ToString('o')
        Save-QueueAccountState -RunRoot $RunRoot -State $state
    }
}

function Set-QueueAccountCooldown {
    param([Parameter(Mandatory)][string]$RunRoot, [Parameter(Mandatory)]$Account, [int]$Minutes = 60,
        [string]$Reason = '', [datetime]$Until = (Get-Date).AddMinutes($Minutes))
    Invoke-QueueStateLocked -Name (Join-Path (Get-QueueAccountStateRoot -RunRoot $RunRoot) 'account-state.json') -Action {
        $state = Get-QueueAccountState -RunRoot $RunRoot
        $last = ''
        if ($state.ContainsKey($Account.Key)) { $last = [string]$state[$Account.Key].lastUsed }
        $since = if ($Reason) { (Get-Date).ToString('o') } else { '' }
        $state[$Account.Key] = @{ lastUsed = $last; until = $Until.ToString('o'); reason = $Reason; since = $since }
        Save-QueueAccountState -RunRoot $RunRoot -State $state
    }
    # A run that failed on its login also tells the owner; API credits have no sign-in.
    if ($Reason -eq 'login' -and -not (Test-QueueApiAccount $Account)) { Show-QueueSignInNeeded -RunRoot $RunRoot -Account $Account }
}

function Get-QueueFailureKind {
    <# Classifies a failed agent run from its stderr/last events: model | capacity | login | other.
       model = the account does not offer the configured model (e.g. 400 model_not_found): the
       account is unusable with this config, not spent, and retrying it with the same model is futile. #>
    param([AllowEmptyString()][string]$Text)
    if ($Text -match $script:QueueModelUnsupportedPattern) { return 'model' }
    if ($Text -match $script:QueueLoginRejectedPattern) { return 'login' }
    if ($Text -match $script:QueueUsageExhaustedPattern) { return 'capacity' }
    return 'other'
}

$script:QueueModelUnsupportedPattern = '(?i)(model_not_found|unknown model|unsupported model|model\W.{0,60}(is not supported|not available|does not exist))'

# Phrases that mean the account itself is spent, not a transient 429: the parallel host puts such an
# account in cooldown the minute one of its runs reports it, without waiting for the run to end.
$script:QueueAccountSpentPattern = '(?i)(out of (credits|usage)|usage limit|limit reached|quota (exceeded|exhausted)|exceeded your (current )?quota|credit balance is too low|insufficient (credits|quota))'

function Get-QueueProviderErrorText {
    <# The error messages a provider CLI wrote as events (Codex `error` / `turn.failed`, a Claude
       `result` with is_error, any event with a string `error`) in the last Tail lines of an events
       file. Tool output is not included, so a worker reading code about quotas is not a quota error. #>
    param([string]$EventsPath, [int]$Tail = 400, [int]$TailBytes = 4MB, [int]$MaxLineChars = 200000)
    if (-not $EventsPath -or -not (Test-Path -LiteralPath $EventsPath)) { return '' }
    $messages = @()
    foreach ($line in @(Read-QueueEventsTail -Path $EventsPath -Tail $Tail -TailBytes $TailBytes -MaxLineChars $MaxLineChars)) {
        # Cheap string checks first: a line is parsed only when it is an error-type event or a failed result.
        if ($line -notmatch '"type"\s*:\s*"(error|turn\.failed)"' -and $line -notmatch '"is_error"\s*:\s*true' -and $line -notmatch '"error"\s*:\s*"') { continue }
        try { $e = $line | ConvertFrom-Json } catch { continue }
        if ($null -eq $e) { continue }
        $names = @($e.PSObject.Properties.Name)
        $type = if ($names -contains 'type') { [string]$e.type } else { '' }
        if ($type -in @('error', 'turn.failed')) {
            if ($names -contains 'message' -and $e.message) { $messages += [string]$e.message }
            if ($names -contains 'error' -and $null -ne $e.error) {
                $messages += $(if ($e.error -is [string]) { $e.error } elseif ($e.error.PSObject.Properties.Name -contains 'message') { [string]$e.error.message } else { ($e.error | ConvertTo-Json -Compress -Depth 4) })
            }
        }
        elseif ($type -eq 'result' -and $names -contains 'is_error' -and [bool]$e.is_error -and $names -contains 'result') { $messages += [string]$e.result }
        elseif ($names -contains 'error' -and $e.error -is [string] -and $e.error) { $messages += [string]$e.error }
    }
    return (($messages | Where-Object { $_ } | Select-Object -Unique) -join "`n")
}

function Resolve-QueueModelAlias {
    <# Short names per runtime; anything else (a full or future model id) passes through untouched. #>
    param([string]$Provider, [string]$Name)
    switch ($Provider) {
        'codex' {
            switch ($Name.ToLowerInvariant()) {
                'luna' { return 'gpt-6-luna' }
                'terra' { return 'gpt-6.1-terra' }
                'sol' { return 'gpt-6.2-sol' }
                'astra' { return 'gpt-6.3-astra' }
            }
        }
        'claude' {
            switch ($Name.ToLowerInvariant()) {
                'opus' { return 'claude-opus-5-6' }
                'sonnet' { return 'claude-sonnet-5-6' }
                'haiku' { return 'claude-haiku-5-5' }
                'fable' { return 'claude-fable-5-2' }
            }
        }
        'qwen' {
            if ($Name.ToLowerInvariant() -in @('qwen', 'next', 'qwennext', 'qwen-next', 'coder-next')) { return 'qwen3-coder-next:q4_K_M' }
        }
    }
    return $Name
}

function Resolve-QueueModel {
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Provider, [Parameter(Mandatory)][string]$Difficulty,
        [string]$ModelOverride = '', [string]$ThinkingOverride = '', $AccountEntry = $null)
    $tiers = $Config.Models[$Provider]
    $entry = if ($tiers.ContainsKey($Difficulty)) { $tiers[$Difficulty] } elseif ($Difficulty -eq 'modeling') { $tiers['high'] } else { $tiers[$Difficulty] }
    $model = [string]$entry.Model
    $effort = [string]$entry.Effort
    # A per-account HighModel (config Accounts entry) replaces the high-difficulty model for that account.
    if ($Difficulty -eq 'high' -and $null -ne $AccountEntry) {
        $accountHigh = ''
        if ($AccountEntry -is [hashtable] -and $AccountEntry.ContainsKey('HighModel')) { $accountHigh = [string]$AccountEntry['HighModel'] }
        elseif ($AccountEntry.PSObject.Properties.Name -contains 'HighModel') { $accountHigh = [string]$AccountEntry.HighModel }
        if ($accountHigh) { $model = $accountHigh }
    }
    # A configured modeling tier takes precedence over a watcher-wide model override.
    $fixed = $Difficulty -eq 'modeling' -and $tiers.ContainsKey('modeling')
    if ($ModelOverride -and -not $fixed) { $model = Resolve-QueueModelAlias -Provider $Provider -Name $ModelOverride }
    if ($ThinkingOverride -and -not $fixed) { $effort = $ThinkingOverride }
    return [pscustomobject]@{ Model = $model; Effort = $effort }
}
