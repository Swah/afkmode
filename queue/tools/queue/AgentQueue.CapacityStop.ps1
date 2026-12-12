function Test-QueueTaskResultCapacityStop {
    param($Result)
    if ((Get-CodexRateLimitProperty $Result 'status') -ne 'blocked' -or
        (Get-CodexRateLimitProperty $Result 'blocker_class') -notin @('task_blocked', 'infrastructure_blocked')) { return $false }
    $reason = [string](Get-CodexRateLimitProperty $Result 'blocking_reason')
    return ($reason -match '(?i)\baccount_capacity_reserve\b|\b(?:usage|capacity|quota) reserve\b|\bno usage remaining\b' -or
        $reason -match $script:QueueAccountSpentPattern -or
        ($reason -match '(?i)\b(?:account|weekly window|rolling window|five.hour)\b' -and
            $reason -match '(?i)\d+(?:\.\d+)?\s*%[^.\r\n]{0,35}\b(?:remaining|left)\b'))
}

function Get-QueueCapacityResumeTime {
    param([string]$Text, $Windows, [datetime]$Now = (Get-Date), [int]$FallbackMinutes = 60, [double]$Reserve = 10)
    # Prefer the provider's explicit timestamp, then the latest reset of the limiting windows.
    $epochMessage = [regex]::Match($Text, '(?i)\b(?:resets?[-_ ]at|reset[-_ ]time)["'':\s]{1,6}(\d{10})\b')
    if ($epochMessage.Success) {
        $parsed = [datetimeoffset]::FromUnixTimeSeconds([long]$epochMessage.Groups[1].Value)
        if ($parsed -gt [datetimeoffset]$Now) { return $parsed.LocalDateTime }
    }
    $message = [regex]::Match($Text, '(?im)\b(?:try again at|resets? at|available again at)\s+([^\r\n"]+)')
    $parsed = [datetimeoffset]::MinValue
    if ($message.Success) {
        $date = ($message.Groups[1].Value -split '\.\s+(?=[A-Z])|[!?]')[0].Trim().TrimEnd('.') -replace '(?i)\b(\d{1,2})(st|nd|rd|th)\b', '$1'
        if ($date -match '^\d{1,2}(?::\d{2})?\s*(?:am|pm)(?:\s+\([^)]+\))?$') {
            $epoch = ConvertTo-ClaudeRateLimitResetEpoch -ResetText $date -NowUtc ([datetimeoffset]$Now)
            if ($null -ne $epoch) { return [datetimeoffset]::FromUnixTimeSeconds($epoch).LocalDateTime }
        }
        if ([datetimeoffset]::TryParse($date, [Globalization.CultureInfo]::GetCultureInfo('en-US'),
                [Globalization.DateTimeStyles]::AssumeLocal, [ref]$parsed) -and $parsed -gt [datetimeoffset]$Now) {
            return $parsed.LocalDateTime
        }
    }
    if ($null -ne $Windows) {
        $limiting = @(@($Windows.FiveHour, $Windows.Weekly) | Where-Object {
            $null -ne $_ -and $null -ne $_.UsedPercent -and [double]$_.UsedPercent -ge (100 - $Reserve)
        })
        if ($limiting.Count -gt 0 -and @($limiting | Where-Object { $null -eq $_.ResetsAt }).Count -eq 0) {
            $epoch = ($limiting | ForEach-Object { [long]$_.ResetsAt } | Measure-Object -Maximum).Maximum
            $reset = [datetimeoffset]::FromUnixTimeSeconds([long]$epoch).LocalDateTime
            if ($reset -gt $Now) { return $reset }
        }
    }
    return $Now.AddMinutes($FallbackMinutes)
}

function Set-QueueCapacityStopCooldown {
    param($Account, [string]$RunRoot, $Config, [string]$Text)
    $windows = $null
    if ($Account.Provider -in $script:QueueMeteredProviders -and $env:AGENT_QUEUE_QUOTA_BLIND -ne '1' -and -not (Get-QueueFakeGitHubRoot)) {
        try { $windows = Get-QueueAccountUsageWindows -Account $Account -RunRoot $RunRoot -RepoRoot (Get-QueueRepoRoot) -CacheSeconds 0 }
        catch { Write-Verbose "Could not refresh capacity for $($Account.Key): $($_.Exception.Message)" }
    }
    $until = Get-QueueCapacityResumeTime -Text $Text -Windows $windows `
        -FallbackMinutes (Get-QueueConfigValue -Config $Config -Name 'CapacityCooldownMinutes' -Default 60) `
        -Reserve (Get-QueueConfigValue -Config $Config -Name 'MandatoryReservePercent' -Default 10)
    Set-QueueAccountCooldown -RunRoot $RunRoot -Account $Account -Until $until -Reason 'capacity stop'
    return $until
}
