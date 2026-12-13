. (Join-Path $PSScriptRoot '..\queue\AgentQueue.Quota.ps1')

function Select-WorkerUsage {
    param([object[]]$Usage, [DateTimeOffset]$NowUtc = [DateTimeOffset]::UtcNow)

    $best = $null
    $index = -1
    foreach ($row in $Usage) {
        $index++
        # Keep the manual pick's own eligibility criteria. The rows already come from enabled accounts.
        if ($row.Provider -ne 'codex' -or $row.Status -ne 'ok' -or
            $null -eq $row.FiveHourUsedPercent -or $null -eq $row.WeeklyUsedPercent -or
            $row.FiveHourUsedPercent -ge 90 -or $row.WeeklyUsedPercent -ge 97 -or
            $null -eq $row.WeeklyReset -or [DateTimeOffset]$row.WeeklyReset -le $NowUtc) { continue }
        $candidate = [pscustomobject]@{
            Row = $row; Busy = 0; Index = $index; LastUsed = [datetime]::MinValue
            FiveHourUsed = [double]$row.FiveHourUsedPercent
            Weekly = [pscustomobject]@{
                TargetDeficit = $row.WeeklyTargetDeficit
                TargetScore = $row.WeeklyTargetScore
                HeadroomScore = $row.WeeklyHeadroomScore
                Reset = ([DateTimeOffset]$row.WeeklyReset).ToUnixTimeSeconds()
            }
        }
        if ($null -eq $best -or (Test-QueueCandidateBetter -A $candidate -B $best)) { $best = $candidate }
    }
    if ($null -eq $best) { return }
    $best.Row.SelectionReason = if ($best.Weekly.TargetDeficit -gt 0) { 'highest weekly target score' }
    else { 'all eligible accounts met their targets; ranked by weekly headroom score' }
    return $best.Row
}
