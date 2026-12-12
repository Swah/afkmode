[CmdletBinding()]
param(
    # Store (or replace) the API key. Prompts for it; never pass it as an argument.
    [switch]$SetKey,
    # Record the owner's Console check that only the included monthly credits can be spent.
    [switch]$Attest,
    # Explicitly revoke the billing attestation and disable API usage.
    [switch]$RevokeAttestation,
    # One tiny bounded API request (Haiku, at most $0.05) that proves the key bills the API credits.
    [switch]$Test,
    # Turn the account on or off for the queue. Enable needs a stored key, a valid attestation and a passed test.
    [switch]$Enable,
    [switch]$Disable,
    # Print the account's state and budget (the default when no other switch is given).
    [switch]$Status,
    [string]$Account = 'claude:api'
)

# Owner-only setup of the queue's Claude Console API-credits account (README.md,
# "API credits account"). Interactive by design: it asks for the key and for what you saw in the
# Console. Nothing here runs a queue task, and only -Test spends money (a few cents of credits).
#
# Order: -SetKey, -Attest, -Test (check the Console balance before and after), then -Enable.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Common.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Process.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Accounts.ps1')

if ($null -eq [Environment]::UserInteractive -or -not [Environment]::UserInteractive -or $env:AGENT_QUEUE_UNATTENDED -eq '1') {
    throw 'Set-QueueApiAccount.ps1 is for the owner at a console, never for an unattended run.'
}
$config = Get-QueueConfig
$entry = @(Get-QueueAccounts -Config $config | Where-Object { (Test-QueueApiAccount $_) -and ($_.Key -eq $Account -or $_.Name -eq $Account) }) | Select-Object -First 1
if ($null -eq $entry) { throw "No API-credits account '$Account' in the queue settings (an Accounts entry with Kind = 'api')." }
$s = Get-QueueApiPaths -Account $entry
New-Item -ItemType Directory -Force -Path $entry.Home | Out-Null

function Read-State {
    $state = Read-QueueJson -Path $s.StatePath
    $h = [ordered]@{ enabled = $false; cycleDay = 0; attestedAt = ''; attestation = $null; testedAt = ''; testCostUsd = $null; keyStoredAt = '' }
    if ($null -ne $state) { foreach ($p in $state.PSObject.Properties) { $h[$p.Name] = $p.Value } }
    return $h
}
function Save-State { param($State) Write-QueueJson -Path $s.StatePath -Value $State }
function Ask-Yes {
    param([string]$Question)
    while ($true) {
        $a = (Read-Host "$Question [y/n]").Trim().ToLowerInvariant()
        if ($a -in @('y', 'yes')) { return $true }
        if ($a -in @('n', 'no')) { return $false }
    }
}

$any = $SetKey -or $Attest -or $Test -or $Enable -or $Disable -or $RevokeAttestation
if ($Disable) {
    $state = Read-State; $state.enabled = $false; Save-State $state
    Write-Host "$($entry.Key) is disabled; the queue will not start API runs."
}

if ($RevokeAttestation) {
    $state = Read-State; $state.attestedAt = ''; $state.attestation = $null; $state.enabled = $false; Save-State $state
    Write-Host "$($entry.Key) billing attestation revoked; run -Attest before enabling again."
}

if ($SetKey) {
    if (Test-Path -LiteralPath (Join-Path $entry.Home '.credentials.json')) {
        throw "$($entry.Home) holds a subscription login. Use a home that only this API account uses."
    }
    Write-Host 'Paste an API key from the Console organization linked to your Max plan (input is hidden).'
    $secure = Read-Host -AsSecureString 'API key'
    if ($secure.Length -lt 20) { throw 'That does not look like an API key; nothing was stored.' }
    # Invalidate the old key's approval before replacing the key, even if the write fails.
    $state = Read-State; $state.enabled = $false; $state.testedAt = ''; $state.attestedAt = ''; $state.attestation = $null; Save-State $state
    [IO.File]::WriteAllText($s.KeyPath, (ConvertFrom-SecureString -SecureString $secure), [Text.UTF8Encoding]::new($false))
    $state.keyStoredAt = (Get-Date).ToString('o'); Save-State $state
    Write-Host "Key stored encrypted for this Windows user in $($s.KeyPath). The account stays disabled until -Attest, -Test and -Enable."
}

if ($Attest) {
    Write-Host ''
    Write-Host 'Open the Claude Console for the organization linked to your Max plan and check each point there.'
    Write-Host 'Anthropic spends the included monthly credits first; once they are gone, an organization with no'
    Write-Host 'other credits and no auto-reload has its API requests refused. That refusal is the free-only stop.'
    $answers = [ordered]@{
        linkedToMaxPlan    = (Ask-Yes 'Is this key from the Console organization linked to your Max plan (claude.ai Settings > Billing > API credits)?')
        autoReloadOff      = (Ask-Yes 'Console Billing: is auto-reload OFF?')
        noPurchasedCredits = (Ask-Yes 'Console Billing: does the organization hold NO purchased credits (only the included monthly credits)?')
        notInvoiced        = (Ask-Yes 'Is the organization NOT billed by invoice (no sales contract)?')
    }
    $day = 0
    while ($day -lt 1 -or $day -gt 31) { [int]::TryParse((Read-Host 'Day of the month your Max billing cycle (and the credits) renews, 1-31'), [ref]$day) | Out-Null }
    $state = Read-State
    $state.attestation = $answers; $state.cycleDay = $day
    if (@($answers.Values | Where-Object { -not $_ }).Count -gt 0) {
        $state.attestedAt = ''; $state.enabled = $false; Save-State $state
        Write-Host 'Not every point holds, so paid usage is possible: the account stays disabled. Fix the Console settings and run -Attest again.' -ForegroundColor Yellow
    }
    else {
        $state.attestedAt = (Get-Date).ToString('o'); Save-State $state
        Write-Host 'Recorded. This check survives credit renewals. If billing settings change, run -RevokeAttestation before using the account again; replacing the key also requires a new -Attest.'
    }
}

if ($Test) {
    if (-not (Test-Path -LiteralPath $s.KeyPath)) { throw 'No key stored yet (run -SetKey).' }
    Write-Host ''
    Write-Host 'Note the Console credit balance now (Billing). This test spends at most $0.05 of the credits.'
    if (-not (Ask-Yes 'Run the bounded test request now?')) { Write-Host 'Test skipped.'; exit 0 }
    $settingsPath = Join-Path $entry.Home 'api-test-settings.json'
    $helper = ('powershell.exe -NoProfile -ExecutionPolicy Bypass -File "{0}" -KeyFile "{1}"' -f (Join-Path $PSScriptRoot 'Get-QueueApiKey.ps1').Replace('\', '/'), $s.KeyPath.Replace('\', '/'))
    Write-QueueJson -Path $settingsPath -Value @{ apiKeyHelper = $helper }
    $claudeArgs = @('--print', 'Reply with the single word OK.', '--output-format', 'stream-json', '--verbose', '--model', 'claude-haiku-5-5',
        '--max-turns', '1', '--max-budget-usd', '0.05', '--settings', $settingsPath)
    $psi = New-Object Diagnostics.ProcessStartInfo (Get-ClaudeRateLimitExecutable), ((@($claudeArgs) | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' ')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.WorkingDirectory = $entry.Home
    foreach ($k in @('ANTHROPIC_API_KEY', 'ANTHROPIC_AUTH_TOKEN', 'CLAUDE_CODE_USE_BEDROCK', 'CLAUDE_CODE_USE_VERTEX', 'CLAUDE_CODE_USE_FOUNDRY')) { $null = $psi.EnvironmentVariables.Remove($k) }
    $psi.EnvironmentVariables['CLAUDE_CONFIG_DIR'] = $entry.Home
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(120000)) { try { $p.Kill() } catch { }; throw 'The test request did not finish within 2 minutes.' }
    $p.WaitForExit()
    $source = ''; $result = $null
    foreach ($line in ($out.Result -split "`r?`n")) {
        if (-not $line.Trim()) { continue }
        try { $e = $line | ConvertFrom-Json } catch { continue }
        if ([string]$e.type -eq 'system' -and [string]$e.subtype -eq 'init' -and $e.PSObject.Properties.Name -contains 'apiKeySource') { $source = [string]$e.apiKeySource }
        if ([string]$e.type -eq 'result') { $result = $e }
    }
    $cost = if ($null -ne $result -and $result.PSObject.Properties.Name -contains 'total_cost_usd') { [double]$result.total_cost_usd } else { $null }
    $ok = $p.ExitCode -eq 0 -and $source -eq 'apiKeyHelper' -and $null -ne $result -and -not [bool]$result.is_error
    Write-Host ("exit {0}; credential source '{1}'; reported cost {2}" -f $p.ExitCode, $source, $(if ($null -ne $cost) { '${0:N4}' -f $cost } else { 'unknown' }))
    if (-not $ok) {
        $why = if ($null -ne $result -and $result.PSObject.Properties.Name -contains 'result') { [string]$result.result } else { ($err.Result -split "`n" | Select-Object -First 3) -join ' ' }
        Write-Host "The test failed: $why" -ForegroundColor Yellow
        $state = Read-State; $state.testedAt = ''; $state.enabled = $false; Save-State $state
        exit 1
    }
    $state = Read-State; $state.testedAt = (Get-Date).ToString('o'); $state.testCostUsd = $cost; Save-State $state
    Write-Host 'Passed. Now check the Console: the balance (or Usage) should show this request against the credits,'
    Write-Host 'and nothing on your card. If it does not, run -Disable and keep the account off.'
}

if ($Enable) {
    $state = Read-State; $state.enabled = $true; Save-State $state
    $check = Get-QueueApiStatus -Account $entry
    if (-not $check.Eligible -and $null -eq $check.ExhaustedUntil) {
        $state.enabled = $false; Save-State $state
        Write-Host "Not enabled: $($check.Reason)" -ForegroundColor Yellow
        exit 1
    }
    Write-Host "$($entry.Key) is enabled. Watchers use it at their next account choice, only for high-difficulty tasks no subscription can run."
}

if ($Status -or -not $any) {
    Write-Host ("== {0}  (home: {1})" -f $entry.Key, $entry.Home)
    foreach ($line in @(Format-QueueApiStatus -Status (Get-QueueApiStatus -Account $entry))) { Write-Host $line }
}
