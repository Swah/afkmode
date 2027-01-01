# The maintenance child owns the machine lock. Only the GitHub phase needs credentials.
param(
    [Parameter(Mandatory)][string]$Shared,
    [Parameter(Mandatory)][string]$StateRoot,
    [Parameter(Mandatory)][string]$Repository,
    [string]$EngineRepository = '',
    [string]$Checkout = '',
    [string]$GitHubUser = ''
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Common.ps1')
. (Join-Path $PSScriptRoot 'AgentQueue.Judgment.ps1')

function Get-AuditIssueStatus([int]$Number) {
    if (Get-QueueFakeGitHubRoot) { return Read-QueueJson (Get-QueueFakeIssuePath $Number) }
    Invoke-Checked gh @('issue', 'view', "$Number", '--repo', $EngineRepository, '--json', 'state,closedAt,stateReason') -Capture -TimeoutSeconds 30 | ConvertFrom-Json
}

function Test-OpenAudit {
    if (Get-QueueFakeGitHubRoot) {
        return @((Get-QueueFakeIssues) | Where-Object { $_.state -eq 'OPEN' -and $_.title -match '^\[agent-task\] Queue audit:' }).Count -gt 0
    }
    # Search by the constant title prefix, including tasks filed by another machine.
    $ids = Invoke-Checked gh @('issue', 'list', '--repo', $EngineRepository, '--state', 'open', '--search', '"Queue audit" in:title', '--json', 'number') -Capture -TimeoutSeconds 30
    return @($ids | ConvertFrom-Json | ForEach-Object { $_.number }).Count -gt 0
}

function Test-AuditFixLoaded($Task, $Status, [datetime]$WeekStart) {
    if (Get-QueueFakeGitHubRoot) {
        return ($Status.PSObject.Properties['fixCommit'] -and $Status.fixCommit -eq $commit)
    }
    if (-not $Checkout -or $Task.commit -cnotmatch '^[a-f0-9]{40}$' -or
        $commit -cnotmatch '^[a-f0-9]{40}$' -or $commit -eq $Task.commit) { return $false }
    # The host appends "Refs #N" to task commits. Search only ancestors of the running snapshot.
    $range = "$($Task.commit)..$commit"
    $ref = '^((refs|fixes|closes|resolves) +)#' + [int]$Task.number + '([^0-9]|$)'
    $match = Invoke-QueueWithoutGitHubCredential {
        Invoke-Native git @('log', '-1', '--format=%H', '--extended-regexp', '--regexp-ignore-case', "--grep=$ref", $range, '--') -WorkingDirectory $Checkout
    }
    if ($match.ExitCode -ne 0 -or $match.Output -cnotmatch '^[a-f0-9]{40}$') {
        $Task.loaded = $null
        return $false
    }
    # A later engine upgrade must not restart the clock for the same fix.
    if ($Task.fix -ne $match.Output -or -not $Task.loaded) {
        $Task.fix = $match.Output
        $Task.loaded = if ($snapshot) { (Get-Item -LiteralPath $snapshotPath).LastWriteTimeUtc.ToString('o') }
            else { [datetime]::UtcNow.ToString('o') }
    }
    return ([datetimeoffset]$Task.loaded).UtcDateTime -le $WeekStart
}

function New-AuditTask($Report, [int]$Previous) {
    # No local labels, prose, filenames or model fields cross this boundary.
    $files = @{
        'low disk space' = 'AgentQueue.Disk.ps1, AgentQueue.Task.ps1'
        'leftover work folder' = 'AgentQueue.Worktree.ps1, AgentQueue.Task.ps1'
        'crashed' = 'Invoke-QueueSlot.ps1, AgentQueue.Host.ps1'
    }
    $type = [string]$Report.candidate
    if ($files.Keys -cnotcontains $type -or $commit -cnotmatch '^[0-9a-f]{40}$') { throw 'Unknown audit type or engine commit.' }
    $body = @(
        '```yaml', 'queue_schema: 1', 'priority: 1', 'difficulty: high', 'agent: any', 'run_tests: true',
        'depends_on: []', 'target_branch: main', 'origin: infra', 'kind: repair', '```', '',
        '<!-- agent-queue-audit -->', '', '## Summary', '',
        "Reduce weekly seconds lost to **$type** in the shared queue engine.",
        "Engine commit: $commit", "Engine files: $($files[$type])", ''
        foreach ($week in $Report.weeks) {
            $from = ([datetimeoffset]$week.start).UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss')
            $to = ([datetimeoffset]$week.end).UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss')
            $m = $week.waste.$type
            "- $from to $to UTC | Seconds lost $([long]$m.seconds) | Records $([int]$m.count) | Wait stretches $([int]$m.stretches)"
        }
        if ($Previous) { ""; "An earlier fix did not work. See #$Previous." }
        '', '## Scope', '', 'Investigate the cause, reduce the loss and check the change. Preserve existing work and safety checks.'
    ) -join "`n"
    $url = New-QueueFindingIssue -Repository $EngineRepository -Title "[agent-task] Queue audit: $type" -Body $body -Labels @() -TimeoutSeconds 45
    if ($url -notmatch '/issues/(\d+)\s*$') { throw 'Missing audit issue number.' }
    return [int]$Matches[1]
}

function Update-AuditTasks($Report) {
    $open = $false
    $weekStart = ([datetimeoffset]$Report.weeks[1].start).UtcDateTime
    foreach ($task in $Report.tasks) {
        if ($task.verdict) { continue }
        if ($task.repository -ne $EngineRepository) { $open = $true; continue }
        $status = Get-AuditIssueStatus $task.number
        if (-not $status -or $status.state -ne 'CLOSED') { $open = $true; continue }
        if ($status.PSObject.Properties['stateReason'] -and $status.stateReason -eq 'NOT_PLANNED') {
            $task.verdict = 'not planned'
            continue
        }
        if (-not (Test-AuditFixLoaded $task $status $weekStart) -or -not $Report.enough -or
            -not $status.PSObject.Properties['closedAt'] -or -not $status.closedAt -or
            ([datetimeoffset]$status.closedAt).UtcDateTime -gt $weekStart) { continue }
        $task.after = [long]$Report.weeks[1].waste.($task.type).seconds
        $task.verdict = if ($task.after -lt $task.baseline) { 'better' } elseif ($task.after -gt $task.baseline) { 'worse' } else { 'no change' }
        $Report.lastVerdict = $task
    }
    if ($open -or -not $Report.candidate) { return }
    $type = $Report.candidate
    $last = $Report.tasks | Where-Object { $_.type -eq $type -and $_.repository -eq $EngineRepository } | Select-Object -Last 1
    if (($last -and -not $last.verdict) -or (Test-OpenAudit)) { return }
    $previous = if ($last -and $last.verdict -in 'no change', 'worse') { $last.number } else { 0 }
    $number = New-AuditTask $Report $previous
    $Report.tasks += @([pscustomobject]@{ type = $type; repository = $EngineRepository; number = $number
        baseline = [long]$Report.weeks[1].waste.$type.seconds; commit = $commit; fix = ''; loaded = $null; after = $null; verdict = '' })
    $Report.filed = $number
}

$folder = Join-Path $Shared 'audit'
$null = [IO.Directory]::CreateDirectory($folder)
$stamp = Join-Path $folder 'last-run'
$latest = Join-Path $folder 'latest.json'
Invoke-QueueStateLocked -Name $stamp -Action {
    if ([IO.File]::GetLastWriteTimeUtc($stamp) -gt [datetime]::UtcNow.AddDays(-7)) { return }
    [IO.File]::WriteAllText($stamp, [datetime]::UtcNow.ToString('o'))
    $warning = Join-Path $folder 'warning.txt'
    try {
        $json = Invoke-QueueWithoutGitHubCredential {
            & python -E -s -B (Join-Path $PSScriptRoot 'queue_stats.py') $Shared $StateRoot $Repository --audit --json
            if ($LASTEXITCODE) { throw 'Audit calculation failed.' }
        }
        $report = $json | ConvertFrom-Json
        $prior = Read-QueueJson $latest
        if (-not $prior -and [IO.File]::Exists($latest)) { throw 'Cannot read previous audit.' }
        $report | Add-Member tasks @()
        $report | Add-Member lastVerdict $null
        $report | Add-Member filed $null
        if ($prior) { $report.tasks = @($prior.tasks); $report.lastVerdict = $prior.lastVerdict }
        $snapshotPath = Join-Path (Get-QueueEngineRoot) 'engine-snapshot.json'
        $snapshot = Read-QueueJson $snapshotPath
        $commit = if ($snapshot) { $snapshot.commit } else { (Invoke-Native git @('rev-parse', 'HEAD') -WorkingDirectory $PSScriptRoot).Output }
        try {
            if ($EngineRepository -and ($report.candidate -or ($report.tasks | Where-Object { -not $_.verdict }))) {
                if ($EngineRepository -notmatch '^[\w.-]+/[\w.-]+$') { throw 'Invalid engine repository.' }
                $null = Initialize-QueueGitHubAuth -Config @{} -GitHubUser $GitHubUser
                Invoke-QueueInRepository -Repository $EngineRepository -HomeRepository $Repository -Action { Update-AuditTasks $report }
            }
        }
        finally {
            Restore-QueueGitHubAuth
            Write-QueueJson $latest $report
            Write-QueueJson (Join-Path $folder ([datetime]::UtcNow.ToString('yyyyMMdd-HHmmss') + '.json')) $report
        }
        [IO.File]::WriteAllText($warning, '')
    }
    catch {
        [IO.File]::WriteAllText($warning, "Weekly queue audit failed: $($_.Exception.Message)")
        throw
    }
}
