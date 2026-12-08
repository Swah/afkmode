Set-StrictMode -Version Latest

# Claude Console API credits as a free-only, last-resort queue account (README.md,
# "API credits account").
#
# A Max plan includes monthly Claude API credits in a linked Console organization. `claude -p`
# spends them when it authenticates with an API key from that organization (not with the plan's own
# login). The queue uses them only for a high-difficulty task when no subscription account can run
# it (after Qwen for low-difficulty work), and never for reviews, judgment or check-ins.
#
# Free-only is the provider's stop, not a local count: with auto-reload off, no purchased credits
# and no invoicing (the owner confirms it once per key and again if billing changes), Anthropic refuses requests once the
# included credits are gone ("credit balance is too low"). The queue just tries; when a run reports
# that refusal the account is marked used up until the credits renew. Nothing is counted locally,
# so the credits are spent to the last cent.
#
# Local files live in the account's Home (outside the repository): api-account.json (setup state,
# never the key) and api-key.dpapi (the key, encrypted for this Windows user).

$script:QueueApiAttestation = @('autoReloadOff', 'noPurchasedCredits', 'notInvoiced', 'linkedToMaxPlan')
# Anthropic's refusal when the organization has no credit left (and the queue's own wording).
$script:QueueApiCreditsGonePattern = '(?i)(credit balance is too low|out of credits|insufficient credits)'

function Test-QueueApiAccount {
    param($Account)
    return ($null -ne $Account -and $Account.PSObject.Properties.Name -contains 'Kind' -and [string]$Account.Kind -eq 'api')
}

function Get-QueueApiPaths {
    param([Parameter(Mandatory)]$Account)
    return @{ StatePath = (Join-Path $Account.Home 'api-account.json'); KeyPath = (Join-Path $Account.Home 'api-key.dpapi') }
}

function Get-QueueApiCycleStart {
    <# Start of the current credit cycle: the latest CycleDay (1-31, clamped to the month) not after Now. #>
    param([Parameter(Mandatory)][int]$CycleDay, [datetime]$Now = (Get-Date))
    $at = { param([datetime]$month) [datetime]::new($month.Year, $month.Month, [Math]::Min($CycleDay, [datetime]::DaysInMonth($month.Year, $month.Month))) }
    $this = & $at $Now.Date
    if ($this -le $Now) { return $this }
    return (& $at $Now.Date.AddMonths(-1))
}

function Get-QueueApiStatus {
    <#
        Whether the API account may start a run now. Eligible is true only when every check passes;
        Reason names the first one that failed (or, when eligible, the renewal date).
    #>
    param([Parameter(Mandatory)]$Account, [datetime]$Now = (Get-Date))
    $paths = Get-QueueApiPaths -Account $Account
    $b = [ordered]@{ Eligible = $false; Reason = ''; CycleStart = $null; RenewsAt = $null; ExhaustedUntil = $null }
    $fail = { param($why) $b.Reason = $why; return [pscustomobject]$b }

    if (-not $Account.Home -or -not (Test-Path -LiteralPath $Account.Home)) { return (& $fail 'not set up (run tools\queue\Set-QueueApiAccount.ps1)') }
    if (Test-Path -LiteralPath (Join-Path $Account.Home '.credentials.json')) {
        return (& $fail 'its home holds a subscription login; the API home must hold only the API key')
    }
    $state = Read-QueueJson -Path $paths.StatePath
    if ($null -eq $state) { return (& $fail 'not set up (run tools\queue\Set-QueueApiAccount.ps1)') }
    $names = @($state.PSObject.Properties.Name)
    $cycleDay = if ($names -contains 'cycleDay') { [int]$state.cycleDay } else { 0 }
    if ($cycleDay -lt 1 -or $cycleDay -gt 31) { return (& $fail 'credit renewal day unknown') }
    $b.CycleStart = Get-QueueApiCycleStart -CycleDay $cycleDay -Now $Now
    $b.RenewsAt = Get-QueueApiCycleStart -CycleDay $cycleDay -Now $b.CycleStart.AddMonths(1).AddDays(3)

    if (-not ($names -contains 'enabled' -and [bool]$state.enabled)) { return (& $fail 'set up but not enabled (owner: Set-QueueApiAccount.ps1 -Enable)') }
    $attested = $names -contains 'attestation' -and $null -ne $state.attestation
    foreach ($k in $script:QueueApiAttestation) {
        if (-not $attested -or $state.attestation.PSObject.Properties.Name -notcontains $k -or -not [bool]$state.attestation.$k) {
            return (& $fail "free-only protection unverified ($k not confirmed)")
        }
    }
    $attestedAt = [datetime]::MinValue
    if (-not ($names -contains 'attestedAt') -or -not [datetime]::TryParse([string]$state.attestedAt, [ref]$attestedAt) -or $attestedAt -eq [datetime]::MinValue) {
        return (& $fail 'the free-only Console check has not been recorded; confirm it (Set-QueueApiAccount.ps1 -Attest)')
    }
    if (-not ($names -contains 'testedAt') -or -not [string]$state.testedAt) { return (& $fail 'the bounded API test has not passed (Set-QueueApiAccount.ps1 -Test)') }
    if (-not (Test-Path -LiteralPath $paths.KeyPath)) { return (& $fail 'no API key stored') }
    $until = [datetime]::MinValue
    if ($names -contains 'exhaustedUntil' -and [datetime]::TryParse([string]$state.exhaustedUntil, [ref]$until) -and $until -gt $Now) {
        $b.ExhaustedUntil = $until
        return (& $fail ('this month''s credits are used up (Anthropic refused a run); they renew {0:yyyy-MM-dd}' -f $until))
    }
    $b.Eligible = $true
    $b.Reason = ('free-only stop confirmed; credits renew {0:yyyy-MM-dd}' -f $b.RenewsAt)
    return [pscustomobject]$b
}

function Update-QueueApiAfterRun {
    <# After an API run: when Anthropic refused it for lack of credit, mark the account used up until the
       credits renew, so no further API run starts this cycle. Returns true when it did. #>
    param([Parameter(Mandatory)]$Account, [AllowEmptyString()][string]$ErrorText = '')
    if ($ErrorText -notmatch $script:QueueApiCreditsGonePattern) { return $false }
    $paths = Get-QueueApiPaths -Account $Account
    $status = Get-QueueApiStatus -Account $Account
    $until = if ($null -ne $status.RenewsAt) { $status.RenewsAt } else { (Get-Date).AddDays(1) }
    Invoke-QueueStateLocked -Name $paths.StatePath -Action {
        $state = Read-QueueJson -Path $paths.StatePath
        if ($null -eq $state) { return }
        $state | Add-Member -NotePropertyName exhaustedUntil -NotePropertyValue $until.ToString('o') -Force
        Write-QueueJson -Path $paths.StatePath -Value $state
    }
    Write-Host ("[{0}] Anthropic reports the credits are used up; the account rests until {1:yyyy-MM-dd}." -f $Account.Key, $until)
    return $true
}

function Format-QueueApiStatus {
    param([Parameter(Mandatory)]$Status)
    $lines = @(('   status   {0}: {1}' -f $(if ($Status.Eligible) { 'available' } else { 'UNAVAILABLE' }), $Status.Reason))
    $lines += ('   cycle    {0}; renews {1} (unused credits expire then)' -f $(if ($Status.CycleStart) { 'since ' + $Status.CycleStart.ToString('yyyy-MM-dd') } else { 'unknown' }),
        $(if ($Status.RenewsAt) { $Status.RenewsAt.ToString('yyyy-MM-dd') } else { 'unknown' }))
    $lines += '   No local count: Anthropic refuses requests when the credits are gone. The Console shows the balance.'
    return $lines
}
