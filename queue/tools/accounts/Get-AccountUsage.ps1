[CmdletBinding()]
param(
    [switch]$Json,
    [ValidateSet('codex')][string]$Pick,
    [ValidateRange(1, 120)][int]$TimeoutSeconds = 10
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AccountRegistry.ps1')
. (Join-Path $PSScriptRoot 'UsageRanking.ps1')
. (Join-Path $PSScriptRoot 'UsageReaders.ps1')

$accounts = @(Get-WorkerAccounts)
if ($Pick) { $accounts = @($accounts | Where-Object Provider -eq $Pick) }
$usage = @(foreach ($account in $accounts) {
    $row = [pscustomobject][ordered]@{
        Provider = $account.Provider
        Name = $account.Name
        Plan = $null
        FiveHourUsedPercent = $null
        FiveHourReset = $null
        WeeklyUsedPercent = $null
        WeeklyReset = $null
        WeeklyUsageTargetPercent = $account.WeeklyUsageTargetPercent
        WeeklyTargetDeficit = $null
        WeeklyTargetScore = $null
        WeeklyHeadroomScore = $null
        BankedResetsAvailable = $null
        NextBankedExpiry = $null
        Status = 'unreadable'
        Perishability = $null
        SelectionReason = $null
        Message = $null
    }
    try {
        if ($account.Provider -eq 'codex') { Read-CodexAccountUsage $account $row $TimeoutSeconds }
        else { Read-ClaudeAccountUsage $account $row $TimeoutSeconds }
        if ($null -eq $row.FiveHourUsedPercent -or $null -eq $row.WeeklyUsedPercent) {
            $row.Message = 'The provider did not return both usage windows.'
        }
        else { $row.Status = 'ok' }
    }
    catch {
        $row.Message = $_.Exception.Message
        if ($_.FullyQualifiedErrorId -match 'MethodInvocationNotSupportedInConstrainedLanguage|CannotCreateTypeConstrainedLanguage') {
            $row.Message = 'Constrained Language mode blocks the local usage reader before it can query the provider.'
        }
        if ($row.Message -match '(?i)login required|log in again|authentication expired') {
            $row.Status = 'login-expired'
        }
    }
    $row
})

$now = [DateTimeOffset]::UtcNow
foreach ($row in $usage) {
    if ($null -eq $row.WeeklyUsedPercent) { continue }
    $reset = if ($null -ne $row.WeeklyReset) { ([DateTimeOffset]$row.WeeklyReset).ToUnixTimeSeconds() }
    $score = Get-QueueWeeklyUsageScore -UsedPercent $row.WeeklyUsedPercent -TargetPercent $row.WeeklyUsageTargetPercent -ResetsAt $reset -NowUtc $now
    $row.WeeklyTargetDeficit = $score.TargetDeficit
    $row.WeeklyTargetScore = $score.TargetScore
    $row.WeeklyHeadroomScore = $score.HeadroomScore
    # Keep the field used by existing JSON callers for readings with a future reset.
    if ($null -ne $reset -and [DateTimeOffset]$row.WeeklyReset -gt $now) { $row.Perishability = $score.HeadroomScore }
}
if ($Pick) {
    $result = Select-WorkerUsage $usage $now
    if ($null -eq $result -and -not $Json) {
        $details = ($usage | ForEach-Object { "$($_.Name)=$($_.Status) $($_.Message)".TrimEnd() }) -join '; '
        Write-Warning "No Codex account has both usage windows below the selection thresholds and a future weekly reset. $details"
    }
}
else { $result = $usage }
if ($Json) { ConvertTo-Json -InputObject $result -Depth 5 }
else { $result }
