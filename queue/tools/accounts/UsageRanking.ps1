function Get-UsagePerishability {
    param($Usage, [datetime]$NowUtc)

    if ($null -eq $Usage.WeeklyUsedPercent -or $null -eq $Usage.WeeklyReset) { return }
    $reset = ([datetime]$Usage.WeeklyReset).ToUniversalTime()
    $hours = ($reset - $NowUtc).TotalHours
    if ($hours -gt 0) {
        return ([Math]::Max(0.0, (100.0 - [double]$Usage.WeeklyUsedPercent)) / $hours)
    }
}

function Select-WorkerUsage {
    param([object[]]$Usage, [datetime]$NowUtc = [datetime]::UtcNow)

    $enabled = @(Get-WorkerAccounts | Where-Object Provider -eq 'codex' | ForEach-Object Name)
    $best = $null
    $bestScore = -1.0
    foreach ($row in $Usage) {
        if ($row.Provider -ne 'codex' -or $row.Name -notin $enabled -or $row.Status -ne 'ok' -or
            $null -eq $row.FiveHourUsedPercent -or $null -eq $row.WeeklyUsedPercent -or
            $row.FiveHourUsedPercent -ge 90 -or $row.WeeklyUsedPercent -ge 97) { continue }
        $score = Get-UsagePerishability $row $NowUtc
        if ($null -ne $score -and ($score -gt $bestScore -or
            ($score -eq $bestScore -and $row.Name -lt $best.Name))) {
            $best = $row
            $bestScore = $score
        }
    }
    return $best
}
