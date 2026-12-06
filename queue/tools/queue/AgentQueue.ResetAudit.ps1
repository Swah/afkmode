# Banked usage resets. The decision of WHEN to spend one is generic and lives in Select-QueueAgentAccount
# (AgentQueue.Accounts.ps1: RedeemBankedResets, an admitted task, a cooling-down account at its limit). HOW a
# reset is redeemed is provider-specific, so the engine does not contain it: it runs the argv in
# Resets.RedeemCommand (config). The command receives these arguments after its own:
#   --provider <name> --home <account home> --state-root <run root> --issue <admitted task number>
#   --account <provider:name> --rolling-reserve <percent> --idempotency-key <key>
# and prints, as its WHOLE stdout, one JSON object: { "outcome": "<reset|alreadyRedeemed|nothingToReset|
# belowThreshold|noCredit|rollingUnavailable|guarded|...>", "limits": <the provider's rate-limit reply after the
# attempt, or null> }. `limits` has the shape of the Codex app-server reply to `account/rateLimits/read`: it is
# fed to ConvertTo-CodexUsageWindows (AgentQueue.Accounts.ps1). A non-zero exit is a failure.
# The engine holds one machine-wide lock per account home ("reset <sha of the home>") around the admission check
# and the command, so two watchers never spend one reset twice at the same moment. The command still owns its
# own guard against a double spend, and must be IDEMPOTENT for one --idempotency-key: the engine ends it after
# a timeout, possibly in the middle of consuming a reset, and the next attempt for the same task and account
# passes the same key. It writes one audit file per attempt,
# <run root>\banked-resets\audit-<id>.json = { id, at, account, issue, outcome, weekly };
# Sync-QueueResetAudit below turns those files into ledger records and one comment on Config.MasterIssue.

function Get-QueueResetCommand {
    <# The configured redeem command as an argv array, or an empty array. #>
    param([Parameter(Mandatory)]$Config)
    $resets = Get-QueueConfigValue -Config $Config -Name 'Resets' -Default @{}
    if ($resets -is [System.Collections.IDictionary] -and $resets.Contains('RedeemCommand') -and $null -ne $resets['RedeemCommand']) {
        return @(@($resets['RedeemCommand']) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
    }
    return @()
}

function Invoke-QueueBankedReset {
    <# Asks the configured command to redeem one banked reset for Account, after the caller's admission
       check. Returns { outcome; limits }. -Invoker replaces the command (the self-tests): it receives the
       account and the argument list and returns the same object. A failing command throws. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)]$Account, [Parameter(Mandatory)][string]$StateRoot,
        [Parameter(Mandatory)][int]$IssueNumber, [double]$RollingReserve = 0, [scriptblock]$Invoker = $null, [scriptblock]$ConfirmAdmission = $null,
        [int]$TimeoutSeconds = 120)
    $hash = [Security.Cryptography.SHA1]::Create()
    try {
        $homeHash = -join ($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes(([string]$Account.Home).ToLowerInvariant())) | Select-Object -First 8 | ForEach-Object { $_.ToString('x2') })
        $idempotencyKey = -join ($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes(("{0}|{1}" -f [string]$Account.Key, $IssueNumber))) | Select-Object -First 8 | ForEach-Object { $_.ToString('x2') })
    }
    finally { $hash.Dispose() }
    $arguments = @('--provider', [string]$Account.Provider, '--home', [string]$Account.Home, '--state-root', $StateRoot,
        '--issue', [string]$IssueNumber, '--account', [string]$Account.Key, '--rolling-reserve', ([string]$RollingReserve),
        '--idempotency-key', $idempotencyKey)
    # One lock per account home around the admission check and the command: whoever gets it second finds the
    # first one's outcome (and the command's own guard) instead of racing it.
    return (Invoke-QueueStateLocked -Name "reset $homeHash" -TimeoutSeconds ($TimeoutSeconds + 60) -Action {
        if ($null -ne $ConfirmAdmission -and -not (& $ConfirmAdmission)) { return [pscustomobject]@{ outcome = 'taskUnavailable'; limits = $null } }
        if ($null -ne $Invoker) { return (& $Invoker $Account $arguments) }
        $command = @(Get-QueueResetCommand -Config $Config)
        if ($command.Count -eq 0) { throw 'RedeemBankedResets is on but Resets.RedeemCommand is not configured.' }
        $result = Invoke-QueueBoundedNative -File $command[0] -Arguments (@($command | Select-Object -Skip 1) + $arguments) -TimeoutSeconds $TimeoutSeconds
        if ($result.ExitCode -ne 0) { throw "The reset command failed with exit code $($result.ExitCode): $($result.Output)" }
        if ([string]::IsNullOrWhiteSpace($result.Output)) { throw 'The reset command printed nothing.' }
        try { $reply = ConvertFrom-Json -InputObject $result.Output } catch { throw "The reset command must print exactly one JSON object as its whole stdout: $($_.Exception.Message)" }
        if ($null -eq $reply -or $null -eq $reply.PSObject.Properties['outcome']) { throw 'The reset command did not print a JSON object with an outcome.' }
        return [pscustomobject]@{ outcome = [string]$reply.outcome; limits = $(if ($null -ne $reply.PSObject.Properties['limits']) { $reply.limits } else { $null }) }
    })
}

function Sync-QueueResetAudit {
    param([string]$RunRoot, [string]$MasterIssue)
    if ($MasterIssue -notmatch '^([\w.-]+/[\w.-]+)#([1-9]\d*)$') { throw 'MasterIssue must be owner/repo#number.' }
    $repo = $Matches[1]
    $number = [int]$Matches[2]
    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $RunRoot 'banked-resets') -Filter 'audit-*.json' -File -ErrorAction SilentlyContinue)) {
        Invoke-QueueStateLocked -Name $file.FullName -Action {
            $record = Read-QueueJson -Path $file.FullName
            if ($null -eq $record -or $record.PSObject.Properties['reported']) { return }
            if ($record.outcome -eq 'pending' -and ([datetimeoffset]$record.at).AddMinutes(10) -gt [datetimeoffset]::UtcNow) { return }
            $eventKey = "$($record.id):$($record.outcome)"
            $ledgerPath = Join-Path $RunRoot 'queue-ledger.jsonl'
            Invoke-QueueStateLocked -Name $ledgerPath -Action {
                if (-not (Test-Path -LiteralPath $ledgerPath) -or
                    -not (Select-String -LiteralPath $ledgerPath -SimpleMatch -Pattern $eventKey -Quiet)) {
                    Add-QueueLedger -StateRoot $RunRoot -Record ([ordered]@{
                        kind = 'banked-reset'; id = $record.id; audit_event = $eventKey; at = $record.at; issue = $record.issue
                        account = $record.account; outcome = $record.outcome; weekly_used = $record.weekly
                    })
                }
            }
            if ($record.outcome -in @('reset', 'alreadyRedeemed', 'pending')) {
                $status = if ($record.outcome -eq 'pending') { 'The provider response is still unconfirmed.' }
                    else { "Provider outcome is $($record.outcome)." }
                Add-QueueMarkedComment -Repository $repo -Number $number -Marker "<!-- $($script:QueueMarkerPrefix)-reset:$eventKey -->" `
                    -Body "Banked reset request for $($record.account) at $($record.weekly)% weekly usage while task #$($record.issue) was waiting. $status"
            }
            $record | Add-Member -NotePropertyName reported -NotePropertyValue $true
            Write-QueueJson -Path $file.FullName -Value $record
        }
    }
}
