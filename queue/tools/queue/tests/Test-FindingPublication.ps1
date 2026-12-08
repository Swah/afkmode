param([string]$QueueDir, [Parameter(Mandatory)][string]$Scratch)

# Also runnable by itself when an unrelated queue check prevents the suite from reaching it.
$ErrorActionPreference = 'Stop'
if (-not $QueueDir) { $QueueDir = Split-Path $PSScriptRoot -Parent }
if (-not (Get-Command Assert-That -CommandType Function -ErrorAction SilentlyContinue)) {
    foreach ($module in 'Common', 'Accounts', 'Task', 'Slots', 'Review', 'Judgment') { . (Join-Path $QueueDir "AgentQueue.$module.ps1") }
    function Assert-That($Condition, [string]$Message) {
        if (-not $Condition) { throw $Message }
        Write-Host "  ok   $Message"
    }
}
if (Test-Path -LiteralPath (Join-Path $Scratch 'finding-github')) { throw 'Use a fresh scratch directory for finding publication fixtures.' }

$oldGitHub = $env:AGENT_QUEUE_FAKE_GITHUB
$env:AGENT_QUEUE_FAKE_GITHUB = Join-Path $Scratch 'finding-github'
try {
    $fixture = @{ calls = 0; quota = $true; mode = 'duplicate'; duplicate_target = 280; write_error = ''; options_ok = $true }
    $argsForReport = @{ Repository = 'owner/repo'; RepoRoot = (Get-QueueRepoRoot); StateRoot = (Join-Path $Scratch 'finding-state'); Config = @{} }
    $listOpen = (Get-Item Function:Get-QueueFindingOpenIssues).ScriptBlock
    $addComment = (Get-Item Function:Add-QueueIssueComment).ScriptBlock
    $createIssue = (Get-Item Function:New-QueueFindingIssue).ScriptBlock
    function Get-QueueFindingOpenIssues {
        param($Repository)
        & $listOpen -Repository $Repository
    }
    function Add-QueueIssueComment {
        param($Repository, $Number, $Body, $TimeoutSeconds)
        & $addComment @PSBoundParameters
    }
    function New-QueueFindingIssue {
        param($Repository, $Title, $Body, $TimeoutSeconds)
        $url = & $createIssue @PSBoundParameters
        if ($fixture.write_error -eq 'lost-create-response') { throw 'fake issue response lost' }
        return $url
    }
    function Select-QueueAgentAccount {
        param($Config, $RunRoot, $RunnerAgent, $InFlight, $QuotaReader)
        if (-not $fixture.quota) { return @{ Account = $null; Reason = 'test quota exhausted' } }
        return @{ Account = [pscustomobject]@{ Provider = 'claude'; Key = 'claude:fixture'; Name = 'fixture' }; Reason = 'stub'; Tier = 'whole-task' }
    }
    function Invoke-QueueWorkerRun {
        param($Work, $Dir, $PromptText, $Account, $Model, $SchemaPath, $RunId, $Role, [switch]$ReadOnly, [switch]$NoTools, $MaxMinutes)
        $fixture.calls++
        $fixture.options_ok = $fixture.options_ok -and $ReadOnly -and $NoTools -and $Role -eq 'finding-match' -and $MaxMinutes -le 1 -and
            $Model.Model -eq 'claude-haiku-5-5' -and $Model.Effort -eq 'low' -and $SchemaPath -like '*finding-match.schema.json'
        $answer = @{ decision = 'duplicate'; issue_number = $fixture.duplicate_target; new_evidence = $true }
        $code = 0
        switch ($fixture.mode) {
            'timeout' { $code = 124 }
            'outside' { $answer.issue_number = 77 }
        }
        return @{ ExitCode = $code; Result = [pscustomobject]$answer; Minutes = 0; Usage = $null }
    }
    function Send-Finding {
        param([int]$Parent, [string]$Title, [string]$Body, [string]$Key = '')
        $finding = [pscustomobject]@{ title = $Title; body = $Body; defect_key = $Key; kind = 'defect' }
        Publish-QueueFindings @argsForReport -Result ([pscustomobject]@{ findings = @($finding) }) -ParentNumber $Parent
    }

    $key = 'perf:cache:stale-entry-days'
    $baseBody = 'Latency check measured 27% stale cache entry-days against the 12% maximum.'
    $detail = "$baseBody Refresh takes 12 runs to catch up after a cold start."
    $first = Send-Finding 273 'Stale cache entry-days exceed the latency limit' $baseBody ' PERF : Cache : Stale_Entry_Days '
    $second = Send-Finding 255 'Too many cache entries run out of time' $detail $key
    $again = Send-Finding 255 'Too many cache entries run out of time' $detail $key
    $exact = Get-QueueIssue -Repository 'owner/repo' -Number 1000
    Assert-That ($first -match '/1000$' -and $second -match '/1000 .*evidence attached' -and $second -eq $again -and $fixture.calls -eq 0 -and
        (Get-QueueFindingIssueKey $exact.body) -eq $key -and @($exact.comments).Count -eq 1 -and $exact.comments[0].body -match 'from #255') 'a normalized defect key links paraphrases and attaches distinct evidence once without judgment'
    Close-QueueIssue -Repository 'owner/repo' -Number 1000
    $recurrence = Send-Finding 400 'Stale cache entry-days exceed the latency limit' $baseBody $key
    Assert-That ($recurrence -match '/1001$' -and $fixture.calls -eq 0) 'a closed issue does not suppress a recurrence'

    Close-QueueIssue -Repository 'owner/repo' -Number 1001
    New-QueueFakeIssue -Number 280 -Title 'Stale cache entry-days exceed the latency limit' -Body $baseBody -Labels @()
    New-QueueFakeIssue -Number 77 -Title 'Upload progress bar stalls' -Body 'The progress bar freezes.' -Labels @()
    $legacyDetail = $detail.Replace('27%', '33%')
    $legacy = Send-Finding 255 'Cache refresh lags behind for too many runs' $legacyDetail $key
    $legacyAgain = Send-Finding 255 'Cache refresh lags behind for too many runs' $legacyDetail $key
    $alias = Send-Finding 290 'Insufficient cache refresh' $baseBody $key
    $canonical = Get-QueueIssue -Repository 'owner/repo' -Number 280
    Assert-That ($legacy -match '/280 .*evidence attached' -and $legacy -eq $legacyAgain -and $alias -match '/280 ' -and $fixture.calls -eq 1 -and
        $fixture.options_ok -and @($canonical.comments).Count -eq 1 -and $canonical.body -ceq $baseBody) 'a tool-free, bounded semantic judgment finds the legacy issue, caches the match and leaves its body unchanged'

    $nextParent = 410
    foreach ($mode in 'quota', 'timeout', 'outside') {
        $fixture.mode = $mode
        $fixture.quota = $mode -ne 'quota'
        $callsBefore = $fixture.calls
        $title = "Cache entry-days latency starvation ($mode)"
        $outcome = Send-Finding $nextParent $title $detail
        $retry = Send-Finding $nextParent $title $detail
        $expectedCalls = if ($fixture.quota) { 1 } else { 0 }
        Assert-That ($outcome -match 'Deferred finding' -and $retry -match 'Deferred finding' -and $fixture.calls -eq ($callsBefore + $expectedCalls) -and
            @(Get-QueueFakeIssues | Where-Object { $_.state -eq 'OPEN' -and $_.number -ge 1000 }).Count -eq 0 -and
            @((Get-QueueIssue -Repository 'owner/repo' -Number 77).comments).Count -eq 0) "$mode preserves the finding without another call or a GitHub write"
        $nextParent++
    }

    $fixture.write_error = 'lost-create-response'
    $lostCreate = Send-Finding 423 'Map label clipping' 'Map truncates the longest label.' 'map:label:clipping'
    $fixture.write_error = ''
    $recoveredCreate = Send-Finding 423 'Map label clipping' 'Map truncates the longest label.' 'map:label:clipping'
    Assert-That ($lostCreate -match 'response lost' -and $recoveredCreate -match '/1002 ' -and
        @(Get-QueueFakeIssues | Where-Object { $_.title -eq 'Map label clipping' }).Count -eq 1) 'the issue body marker recovers a creation whose response was lost'

    # Independent runspaces start together. The listing omits every new issue.
    $env:AGENT_QUEUE_FAKE_GITHUB = Join-Path $Scratch 'finding-race-github'
    $barrier = [Threading.Barrier]::new(2)
    $parallel = {
        param($QueueDir, $StateRoot, $Barrier, $Parent)
        $ErrorActionPreference = 'Stop'
        foreach ($module in 'Common', 'Task', 'Judgment') { . (Join-Path $QueueDir "AgentQueue.$module.ps1") }
        function Get-QueueFindingOpenIssues { @() }
        function Invoke-QueueFindingJudgment { throw 'an exact finding should never call a judge' }
        if (-not $Barrier.SignalAndWait(10000)) { throw 'parallel finding did not reach the barrier' }
        $finding = [pscustomobject]@{ title = "Slot $Parent measured a cache refresh gap"; body = '18% stale cache entry-days.'; defect_key = 'perf:cache:stale-entry-days'; kind = 'defect' }
        $publication = @{ Repository = 'owner/repo'; RepoRoot = $QueueDir; StateRoot = $StateRoot; Config = @{}; ParentNumber = $Parent }
        Publish-QueueFindings @publication -Result ([pscustomobject]@{ findings = @($finding) })
    }
    $publishers = @(1..2 | ForEach-Object { [PowerShell]::Create() })
    try {
        $parallelState = Join-Path $Scratch 'finding-race-state'
        $runs = @(for ($slot = 0; $slot -lt $publishers.Count; $slot++) {
            $publisher = $publishers[$slot].AddScript($parallel.ToString()).AddArgument($QueueDir).AddArgument($parallelState).AddArgument($barrier).AddArgument($slot + 1)
            $publisher.BeginInvoke()
        })
        $outputs = @(for ($slot = 0; $slot -lt $publishers.Count; $slot++) { $publishers[$slot].EndInvoke($runs[$slot]) })
        Assert-That ($outputs.Count -eq 2 -and @($outputs | Where-Object { [string]$_ -match '/1000' }).Count -eq 2 -and
            @(Get-QueueFakeIssues).Count -eq 1) 'two simultaneous publications share the repository lock and recent issue ID even while the open listing lags'
    }
    finally {
        foreach ($publisher in $publishers) { $publisher.Dispose() }
        $barrier.Dispose()
    }
}
finally { $env:AGENT_QUEUE_FAKE_GITHUB = $oldGitHub }
