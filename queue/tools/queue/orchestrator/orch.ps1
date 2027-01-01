[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('ready', 'claim', 'run', 'status', 'watch', 'gate', 'sync', 'publish', 'park', 'cleanup')][string]$Command,
    [int]$Issue = 0,
    # run: implement = the task; fix = a follow-up round (review findings, merge conflict, empty report);
    # review = an independent read-only review of the task's diff.
    [ValidateSet('implement', 'fix', 'review')][string]$Kind = 'implement',
    [ValidateSet('auto', 'claude', 'codex', 'qwen', 'antigravity')][string]$Runtime = 'auto',
    # 'auto', an account name from the queue settings, or provider:name.
    [string]$Account = 'auto',
    [string]$Model = '',
    [string]$Effort = '',
    # run -Kind fix: markdown with the instructions for this round.
    [string]$BriefFile = '',
    # run -Kind fix: continue the worker's own session (the `session` of its earlier run summary).
    [string]$Resume = '',
    # park: the label the issue goes back to.
    [ValidateSet('', 'ready', 'blocked', 'source-failed', 'infra-blocked')][string]$State = '',
    [string]$Note = '',
    [double]$MaxMinutes = 240,
    [int]$IdleMinutes = 25,
    [double]$MaxHours = 3,
    [string]$Repository = '',
    # GitHub account to act as (default: GitHubUser of the queue settings).
    [string]$GitHubUser = '',
    # The checkout whose .agent-run\ and task worktrees hold the queue state. Default: this script's checkout.
    [string]$Root = ''
)

# Mechanics for the agent-run queue (README.md). The orchestrating
# agent decides what to run and how to recover; this script does each step the same way every time
# and prints one JSON line per result, so the orchestrator's context stays small. Built on the code
# queue's modules: same labels, markers, packet, runner, gates, accounts and recovery branches.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$queue = Split-Path $PSScriptRoot -Parent
foreach ($module in 'Common', 'Accounts', 'Quota', 'Git', 'Worktree', 'Godot', 'Process', 'Task', 'Slots', 'Review', 'Judgment') { . (Join-Path $queue "AgentQueue.$module.ps1") }

$repoRoot = if ($Root) { [IO.Path]::GetFullPath($Root) } else { Get-QueueRepoRoot }
$config = Get-QueueConfig -RepoRoot $repoRoot
$script:QueueGateConcurrency = Get-QueueGateConcurrency -Config $config
$runRoot = Get-QueueRunRoot -RepoRoot $repoRoot          # shared with the code queue: account state
$orchRoot = Join-Path $runRoot 'orchestrator'
$wtRoot = Get-QueueWorktreesRoot -RepoRoot $repoRoot
New-Item -ItemType Directory -Force -Path $orchRoot, $wtRoot | Out-Null
$Repository = Connect-QueueBoundGitHub -Config $config -GitHubUser $GitHubUser -Repository $Repository -RepoRoot $repoRoot `
    -Write:($Command -in @('claim', 'run', 'publish', 'park')) -Git:($Command -in @('claim', 'sync', 'publish', 'park'))
$doneLabels = @('agent:ready', 'agent:running', 'agent:done', 'agent:blocked', 'agent:source-failed', 'agent:infra-blocked')

function Out-Line { param($Value) $Value | ConvertTo-Json -Compress -Depth 8 }
function Get-Prop { param($Object, [string]$Name) if ($null -ne $Object -and $Object.PSObject.Properties.Name -contains $Name) { return $Object.$Name } return $null }
function Get-Worktree {
    param([int]$Number)
    $default = Join-Path (Get-QueueDefaultWorktreesRoot -RepoRoot $repoRoot) "issue-$Number"   # started before WorktreesRoot was set
    if (Test-Path -LiteralPath $default) { return $default }
    return (Join-Path $wtRoot "issue-$Number")
}
function Get-TaskBranch { param([int]$Number) "orch/issue-$Number" }
function Get-Stamp { (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 4) }
function Assert-Issue { if ($Issue -le 0) { throw "$Command needs -Issue <number>." } }
function Test-Merging { param([string]$Dir) (Invoke-QueueGit -RepoRoot $Dir -Arguments @('rev-parse', '-q', '--verify', 'MERGE_HEAD')).ExitCode -eq 0 }

function Get-TargetBranch {
    param([string]$Body)
    $target = Get-MetadataValue -Body $Body -Name 'target_branch'
    if ($target) { return $target }
    if ($config.DefaultBranch) { return [string]$config.DefaultBranch }
    return 'main'
}

function Initialize-Links {
    <# A fresh worktree lacks ignored folders. Link each Project.LinkedFolders entry to the main checkout,
       so cleanup removes only the links and never the shared folders. #>
    param([string]$Dir)
    $project = if ($config.ContainsKey('Project') -and $config['Project'] -is [hashtable]) { $config['Project'] } else { @{} }
    $folders = if ($project.ContainsKey('LinkedFolders')) { $project['LinkedFolders'] } else { @() }
    foreach ($folder in @(Get-QueueLinkedFolders -Folders $folders)) {
        $target = Join-Path $repoRoot $folder
        $link = Join-Path $Dir $folder
        if (-not (Test-Path -LiteralPath $target) -or (Test-Path -LiteralPath $link)) { continue }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $link) | Out-Null
        New-Item -ItemType Junction -Path $link -Target $target | Out-Null
    }
}

function Remove-Links {
    <# Unlinks every junction inside a worktree (the link itself, never its target). #>
    param([string]$Dir)
    $links = @(Get-ChildItem -LiteralPath $Dir -Recurse -Force -Directory -Attributes ReparsePoint -ErrorAction SilentlyContinue)
    foreach ($link in $links) { [IO.Directory]::Delete($link.FullName, $false) }
    return $links.Count
}

function Set-IssueState {
    param([int]$Number, [string]$Label)
    Set-QueueIssueLabels -Repository $Repository -Number $Number -Add @($Label) -Remove @($doneLabels | Where-Object { $_ -ne $Label })
}

# ---- ready: what can run, and what each one unblocks ----------------------------------------------

function Invoke-Ready {
    $trusted = @(Get-QueueTrustedLogins -Repository $Repository -Config $config)
    $open = @{}
    foreach ($o in @((Invoke-Checked gh @('issue', 'list', '--repo', $Repository, '--state', 'open', '--limit', '500', '--json', 'number') -Capture) | ConvertFrom-Json)) { $open[[int]$o.number] = $true }
    $rows = @()
    foreach ($label in 'agent:ready', 'agent:running') {
        foreach ($i in @(Get-QueueIssueSummaries -Repository $Repository -Label $label)) {
            $body = [string]$i.body
            if (-not ([string]$i.title).StartsWith([string]$config.TitlePrefix)) { continue }
            if ($trusted -notcontains [string]$i.author.login) { continue }
            $labels = @(Get-LabelNames -Issue $i)
            if ($labels -contains $script:QueueValidationLabel) { continue }
            if (@($labels | Where-Object { $script:QueueBlockedLabels -contains $_ }).Count) { continue }
            # Listed with its reason (a schema, unsafe experiment metadata, a target branch this queue does not publish to), never claimed.
            $problem = Get-QueueAdmissionProblem -Body $body -Labels $labels -Config $config -IssueNumber ([int]$i.number) -RepoRoot $repoRoot
            $deps = @(Get-QueueDependencies -Body $body)
            $rows += [pscustomobject]@{
                n = [int]$i.number; title = ([string]$i.title).Replace([string]$config.TitlePrefix, '').Trim()
                state = $(if ($labels -contains 'agent:running') { 'running' } else { 'ready' })
                priority = (Get-QueuePriority -Body $body); difficulty = (Get-QueueDifficulty -Body $body)
                agent = (Get-QueueTaskAgent -Body $body); account = (Get-QueueTaskAccount -Body $body); run_tests = (Test-QueueFlag -Body $body -Name 'run_tests' -Default $false)
                open_deps = @($deps | Where-Object { $open.ContainsKey($_) }); unblocks = 0; problem = $problem
            }
        }
    }
    $byNumber = @{}
    foreach ($r in $rows) { $byNumber[$r.n] = $r }
    foreach ($r in $rows) { foreach ($d in $r.open_deps) { if ($byNumber.ContainsKey($d)) { $byNumber[$d].unblocks++ } } }
    foreach ($r in @($rows | Sort-Object @{ e = { $_.state -ne 'ready' -or $_.open_deps.Count -gt 0 } }, priority, n)) {
        Out-Line ([ordered]@{ n = $r.n; state = $r.state; eligible = ($r.state -eq 'ready' -and $r.open_deps.Count -eq 0 -and -not $r.problem); not_admissible = [string]$r.problem
                priority = $r.priority; difficulty = $r.difficulty; agent = $r.agent; account = $r.account; unblocks = $r.unblocks
                open_deps = $r.open_deps; run_tests = $r.run_tests; title = $r.title })
    }
}

# ---- claim: worktree, restored work, task packet, claim comment ---------------------------------

function Invoke-Claim {
    Assert-QueueDiskSpace -RepoRoot $repoRoot -Config $config -Worktree
    Assert-Issue
    $issueObj = Get-QueueIssue -Repository $Repository -Number $Issue
    $authorization = Get-QueueTaskAuthorizationProblem -Issue $issueObj -TrustedLogins @(Get-QueueTrustedLogins -Repository $Repository -Config $config) -Config $config
    if ($authorization) { throw "#$Issue cannot be claimed: $authorization." }
    $body = [string]$issueObj.body
    # Schema, a finished experiment waiting for the owner or an experiment without its own branch.
    $admission = Get-QueueAdmissionProblem -Body $body -Labels @(Get-LabelNames -Issue $issueObj) -Config $config -IssueNumber $Issue -RepoRoot $repoRoot -Fresh
    if ($admission) { throw "#$Issue cannot be claimed: $admission." }
    if (Test-QueueNightShiftIssue -Body $body -IssueNumber $Issue -StateRoot (Join-Path $repoRoot '.agent-run')) { throw "#$Issue cannot be claimed: it is a night shift task, which only the queue watcher runs." }
    $target = Get-TargetBranch -Body $body
    $wt = Get-Worktree $Issue
    $branch = Get-TaskBranch $Issue
    $null = Invoke-QueueGitChecked -RepoRoot $repoRoot -Arguments @('fetch', 'origin')
    if (-not (Test-Path -LiteralPath $wt)) {
        $exists = (Invoke-QueueGit -RepoRoot $repoRoot -Arguments @('rev-parse', '--verify', '--quiet', "refs/heads/$branch")).ExitCode -eq 0
        $add = if ($exists) { @('worktree', 'add', $wt, $branch) } else { @('worktree', 'add', '-b', $branch, $wt, "origin/$target") }
        Invoke-QueueCheckout -Action {
            Assert-QueueDiskSpace -RepoRoot $repoRoot -Config $config -Worktree
            $null = Invoke-QueueGitChecked -RepoRoot $repoRoot -Arguments $add
        }
    }
    Initialize-Links -Dir $wt
    $agentRun = Join-Path $wt '.agent-run'
    New-Item -ItemType Directory -Force -Path $agentRun | Out-Null
    # A preserved attempt (the code queue's or ours) comes back once as uncommitted edits.
    $preserved = Get-QueuePreservedBranch -Issue $issueObj
    $restoredFile = Join-Path $agentRun 'restored-from.txt'
    $conflicts = @()
    $restored = $false
    if ($preserved -and -not (Test-Path -LiteralPath $restoredFile)) {
        $restore = Restore-QueuePreservedWork -RepoRoot $wt -RecoveryBranch $preserved
        if (-not $restore.Restored) { throw "Recovery ref $preserved is unavailable." }
        $conflicts = @($restore.Conflicts)
        $restored = $true
        Set-Content -LiteralPath $restoredFile -Value $preserved
    }
    $baseSha = (Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('rev-parse', 'HEAD')).Trim()
    $placeholder = [pscustomobject]@{ Provider = 'chosen per run'; Name = 'orchestrator' }
    $packet = New-QueueTaskPacket -Issue $issueObj -Repository $Repository -Branch $branch -BaseSha $baseSha -Account $placeholder `
        -Model ([pscustomobject]@{ Model = ''; Effort = '' }) -Difficulty (Get-QueueDifficulty -Body $body) -RestoredWork $restored `
        -RestoredConflicts $conflicts -TrustedLogins @(Get-QueueTrustedLogins -Repository $Repository -Config $config) -Config $config
    [IO.File]::WriteAllText((Join-Path $agentRun 'current-task.md'), $packet, [Text.UTF8Encoding]::new($false))
    $runId = 'orch-' + (Get-Stamp)
    Assert-QueueDiskSpace -RepoRoot $repoRoot -Config $config -Worktree
    Add-QueueIssueComment -Repository $Repository -Number $Issue -Body ("<!-- $($script:QueueMarkerPrefix)-claim run=$runId -->`nClaimed by the agent-run queue (orchestrator session) in worktree branch ``$branch`` from ``$target`` ($($baseSha.Substring(0, 7)))." +
        $(if ($restored) { " Restored preserved work from ``$preserved``." } else { '' }))
    Set-IssueState -Number $Issue -Label 'agent:running'
    Out-Line ([ordered]@{ issue = $Issue; worktree = $wt; branch = $branch; base = $baseSha.Substring(0, 10); restored = $preserved; conflicts = $conflicts })
}

# ---- run: one worker (implement / fix / review) through the shared runner ------------------------

function Get-SessionId {
    param([string]$EventsPath)
    if (-not (Test-Path -LiteralPath $EventsPath)) { return '' }
    $hit = Select-String -LiteralPath $EventsPath -Pattern '"(session_id|thread_id)"\s*:\s*"([^"]+)"' -List
    if ($hit) { return $hit.Matches[0].Groups[2].Value }
    return ''
}

function Get-Usage {
    param([string]$EventsPath)
    $usage = Get-QueueRunUsage -EventsPath $EventsPath
    return [ordered]@{ input = $usage.input; cached = $usage.cached; output = $usage.output; cost_usd = $usage.cost_usd }
}

function Invoke-Run {
    Assert-Issue
    $wt = Get-Worktree $Issue
    if (-not (Test-Path -LiteralPath $wt)) { throw "Claim #$Issue first (no worktree at $wt)." }
    $issueObj = Get-QueueIssue -Repository $Repository -Number $Issue
    $authorization = Get-QueueTaskAuthorizationProblem -Issue $issueObj -TrustedLogins @(Get-QueueTrustedLogins -Repository $Repository -Config $config) -Config $config -Claimed
    if ($authorization) { throw "#$Issue cannot run: $authorization." }
    $body = [string]$issueObj.body
    $difficulty = if ($Kind -eq 'review') { 'high' } else { Get-QueueDifficulty -Body $body }
    $taskAgent = if ($Kind -eq 'review') { 'any' } else { Get-QueueTaskAgent -Body $body }
    # The issue's account pin binds its implementation and fix runs, never a review (README.md, "Pinning a task to an account").
    $taskAccount = if ($Kind -eq 'review') { 'auto' } else { Get-QueueTaskAccount -Body $body }
    $selection = Select-QueueAgentAccount -Config $config -RunRoot $runRoot -RunnerAgent $Runtime -TaskAgent $taskAgent -PinnedAccount $Account -TaskAccount $taskAccount
    if ($null -eq $selection.Account) {
        Out-Line ([ordered]@{ issue = $Issue; kind = $Kind; status = 'no-account'; reason = $selection.Reason; retry_at = [string]$selection.RetryAt })
        return
    }
    $acct = $selection.Account
    $model = Resolve-QueueModel -Config $config -Provider $acct.Provider -Difficulty $difficulty -ModelOverride $Model -ThinkingOverride $Effort -AccountEntry $acct
    $runId = 'orch-{0}-{1}-{2}' -f $Issue, $Kind, (Get-Stamp)
    $dir = Join-Path $orchRoot "runs\$runId"
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $notes = Get-Content -Raw -Encoding UTF8 (Join-Path $queue 'worker-notes.md')
    $brief = if ($BriefFile) { Get-Content -Raw -Encoding UTF8 -LiteralPath $BriefFile } else { '' }
    $schema = Join-Path $queue 'task-result.schema.json'
    switch ($Kind) {
        'implement' { $prompt = (Get-Content -Raw -Encoding UTF8 (Join-Path $queue 'task-prompt.md')) + "`n`n$notes`n`nThe complete task packet follows in ``.agent-run/current-task.md``. Begin now." }
        'fix' {
            if (-not $brief) { throw 'run -Kind fix needs -BriefFile.' }
            $prompt = if ($Resume) { "The queue orchestrator sends you back to this task.`n`n$brief`n`n$notes`n`nReturn the complete result JSON again for the whole task." }
            else { (Get-Content -Raw -Encoding UTF8 (Join-Path $queue 'task-prompt.md')) + "`n`n$notes`n`nThe task packet is in ``.agent-run/current-task.md``; earlier work on it is already in this worktree. This round:`n`n$brief`n`nReturn the complete result JSON for the whole task." }
        }
        'review' {
            $target = Get-TargetBranch -Body $body
            $null = Invoke-QueueGit -RepoRoot $wt -Arguments @('fetch', 'origin')
            $base = (Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('merge-base', 'HEAD', "origin/$target")).Trim()
            $prompt = (Get-Content -Raw -Encoding UTF8 (Join-Path $queue 'review-prompt.md')).Replace('{ISSUE}', "$Issue").Replace('{BASE}', $base).Replace('{VALIDATION}', 'the `validation:` field in the task (light: one rendered pass in English and French plus one wrong input; full: the whole journey).')
            if ($brief) { $prompt += "`n`nOrchestrator note for this review:`n$brief" }
            $schema = Join-Path $queue 'review.schema.json'
        }
    }
    $promptPath = Join-Path $dir 'prompt.md'
    [IO.File]::WriteAllText($promptPath, $prompt, [Text.UTF8Encoding]::new($false))
    $resultPath = Join-Path $dir 'result.json'
    $eventsPath = Join-Path $dir 'events.jsonl'
    $stderrPath = Join-Path $dir 'stderr.log'
    Set-QueueAgentAccountEnvironment -Account $acct
    Register-QueueAccountUse -RunRoot $runRoot -Account $acct
    Write-QueueJson -Path (Join-Path $dir 'run.json') -Value ([ordered]@{ issue = $Issue; kind = $Kind; run = $runId; runtime = $acct.Provider
            account = $acct.Key; model = $model.Model; effort = $model.Effort; resume = $Resume; started = (Get-Date).ToString('o') })
    $started = Get-Date
    $run = & (Join-Path $queue 'Invoke-AgentRunner.ps1') -Runtime $acct.Provider -RepoRoot $wt -PromptPath $promptPath -ResultPath $resultPath `
        -EventsPath $eventsPath -StderrPath $stderrPath -SchemaPath $schema -Model $model.Model -ReasoningEffort $model.Effort `
        -RunId $runId -MaxMinutes $MaxMinutes -ResumeSession $Resume
    $run = @($run) | Select-Object -Last 1
    $result = Read-QueueJson -Path $resultPath
    $problem = ''
    if ($Kind -eq 'review') {
        if ($null -eq $result -or -not (Get-Prop $result 'verdict')) { $problem = 'The reviewer returned no verdict.' }
    }
    else {
        $problem = Get-QueueTaskResultError -Result $result -Required (Get-QueueSchemaRequired -SchemaPath $schema)
        # A schema-valid but empty report is no report.
        if (-not $problem -and [string]$result.status -eq 'completed' -and (-not ([string]$result.summary).Trim() -or -not ([string]$result.commit_title).Trim())) {
            $problem = 'The result is empty (no summary or commit title).'
        }
        if (-not $problem) { Copy-Item -LiteralPath $resultPath -Destination (Join-Path $wt '.agent-run\result.json') -Force }
    }
    $failure = ''
    if ($problem) {
        $stderrText = if (Test-Path -LiteralPath $stderrPath) { Get-Content -Raw -LiteralPath $stderrPath } else { '' }
        $failure = Get-QueueFailureKind -Text ([string]$stderrText)
        if ($failure -in @('capacity', 'login')) {
            $minutes = if ($failure -eq 'login') { 720 } else { [int]$config.CapacityCooldownMinutes }
            Set-QueueAccountCooldown -RunRoot $runRoot -Account $acct -Minutes $minutes -Reason $failure
        }
    }
    $summary = [ordered]@{
        issue = $Issue; kind = $Kind; run = $runId; runtime = $acct.Provider; account = $acct.Key; model = $model.Model
        exit = [int](Get-Prop $run 'ExitCode'); minutes = [math]::Round(((Get-Date) - $started).TotalMinutes, 1)
        status = $(if ($problem) { 'no-result' } elseif ($Kind -eq 'review') { [string]$result.verdict } else { [string]$result.status })
        problem = $problem; failure = $failure; session = (Get-SessionId -EventsPath $eventsPath); usage = (Get-Usage -EventsPath $eventsPath)
        result = $resultPath
    }
    Write-QueueJson -Path (Join-Path $dir 'summary.json') -Value $summary
    if ($Kind -eq 'review') {
        # Every review is posted on the issue as it happens. Best-effort.
        try {
            $rv = [pscustomobject]@{ Verdict = $(if ($problem) { 'none' } else { [string]$result.verdict }); Review = $(if ($problem) { $null } else { $result })
                Problem = $problem; Account = $acct; Model = $model }
            $text = Format-QueueReviewStepComment -IssueNumber $Issue -Round 0 -RunId $runId -Review $rv -Where 'orchestrator'
            Add-QueueIssueComment -Repository $Repository -Number $Issue -Body $text
        }
        catch { Write-Warning "Could not post the review comment on #${Issue}: $($_.Exception.Message)" }
    }
    Add-Content -LiteralPath (Join-Path $orchRoot 'ledger.jsonl') -Value (Out-Line $summary)
    Out-Line $summary
}

# ---- status / watch: liveness from the runner's heartbeat, not from log age alone ----------------

function Get-ActiveRuns {
    $root = Join-Path $orchRoot 'runs'
    if (-not (Test-Path -LiteralPath $root)) { return @() }
    $now = [DateTime]::UtcNow
    foreach ($d in Get-ChildItem -LiteralPath $root -Directory) {
        if (Test-Path -LiteralPath (Join-Path $d.FullName 'summary.json')) { continue }
        $info = Read-QueueJson -Path (Join-Path $d.FullName 'run.json')
        $hb = Read-QueueJson -Path (Join-Path $d.FullName 'status.json')
        $age = { param($t) if ($t) { [math]::Round(($now - ([datetime]$t).ToUniversalTime()).TotalMinutes, 1) } else { $null } }
        [pscustomobject][ordered]@{
            run = $d.Name; issue = (Get-Prop $info 'issue'); kind = (Get-Prop $info 'kind'); runtime = (Get-Prop $info 'runtime')
            heartbeat_min = (& $age (Get-Prop $hb 'updated')); agent_alive = (Get-Prop $hb 'agent_alive')
            quiet_min = (& $age (Get-Prop $hb 'last_output')); phase = (Get-Prop $hb 'host_phase')
            processes = (Get-Prop $hb 'run_processes')
        }
    }
}

function Invoke-Status { foreach ($r in @(Get-ActiveRuns)) { Out-Line $r } }

function Invoke-Watch {
    <# Blocks until something needs the orchestrator: a run went quiet for IdleMinutes, its host died, or
       MaxHours passed. Finished runs are reported by their own background task, not here. #>
    $until = (Get-Date).AddHours($MaxHours)
    while ((Get-Date) -lt $until) {
        Start-Sleep -Seconds 60
        foreach ($r in @(Get-ActiveRuns)) {
            if ($null -ne $r.heartbeat_min -and $r.heartbeat_min -gt 3) { Out-Line ([ordered]@{ event = 'host-dead'; run = $r }); return }
            if ($null -ne $r.quiet_min -and $r.quiet_min -gt $IdleMinutes) { Out-Line ([ordered]@{ event = 'quiet'; run = $r }); return }
        }
    }
    Out-Line ([ordered]@{ event = 'timeout'; hours = $MaxHours })
}

# ---- gate: the configured host gates, strict ----------------------------------------------------

function Invoke-Gates {
    <# Runs the gates this change needs in Dir, strictly: any failure fails (no base-commit comparison). #>
    param([string]$Dir, [string]$BaseSha, [string]$Label, [switch]$OnlyChecks, [switch]$Publication)
    $logDir = Join-Path $orchRoot ("gates\{0}-{1}" -f $Label, (Get-Stamp))
    New-Item -ItemType Directory -Force -Path $logDir | Out-Null
    # Only the gates this change needs: a queue-tooling or docs change skips the game gates.
    $selection = Select-QueueGates -Config $config -ChangedPaths @(Get-QueueChangedPaths -RepoRoot $Dir -Base $BaseSha)
    # A project check (Kind: check) compares with the base commit; OnlyChecks runs just those (a fast-forward).
    $selected = @($selection.Gates)
    if ($OnlyChecks) { $selected = @(Select-QueueCheckRunGates -Gates $selected) }
    $selected = @(Set-QueueCheckBaseline -Gates $selected -Baseline (New-QueueCheckBaseline -Mode base -Base $BaseSha))
    $report = @()
    $passed = $true
    foreach ($gate in $selected) {
        $res = Invoke-QueueGate -Publication:$Publication -RepoRoot $Dir -Gate $gate -LogPath (Join-Path $logDir ([string]$gate.Name)) -RunId ('orch-gate-' + (Get-Stamp))
        $ok = [bool]$res.Passed
        $report += [ordered]@{ name = [string]$gate.Name; passed = $ok; kind = (Get-QueueGateKind -Outcome $res); exit = $res.ExitCode; seconds = $res.Seconds
            detail = $(if ($ok) { '' } else { ([string]$res.Detail).Substring(0, [math]::Min(400, ([string]$res.Detail).Length)) }) }
        if (-not $ok) { $passed = $false; break }
    }
    # Every gate run is posted on the issue as it happens (history of every round). Best-effort.
    $lines = @($selection.Skipped) + @($report | ForEach-Object { if ($_.passed) { "$($_.name): passed" } else { "$($_.name): FAILED ($($_.kind))" } })
    $failedDetail = ''
    if (-not $passed) { $failedDetail = [string](@($report | Where-Object { -not $_.passed })[0].detail) + "`nLogs: $logDir" }
    try {
        $text = Format-QueueGateStepComment -IssueNumber $Issue -Round 0 -RunId $Label -Lines $lines -FailureDetail $failedDetail -Where $Label
        Add-QueueIssueComment -Repository $Repository -Number $Issue -Body $text
    }
    catch { Write-Warning "Could not post the gate comment on #${Issue}: $($_.Exception.Message)" }
    return [ordered]@{ passed = $passed; base = $BaseSha.Substring(0, 10); gates = $report; skipped = @($selection.Skipped); logs = $logDir }
}

function Invoke-Gate {
    Assert-Issue
    $wt = Get-Worktree $Issue
    $issueObj = Get-QueueIssue -Repository $Repository -Number $Issue
    $target = Get-TargetBranch -Body ([string]$issueObj.body)
    $null = Invoke-QueueGit -RepoRoot $wt -Arguments @('fetch', 'origin')
    $base = (Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('merge-base', 'HEAD', "origin/$target")).Trim()
    # The queue's protected security policy (AgentQueue.Security.ps1), before any gate runs the changed files.
    $security = Get-QueueSecurityPolicyOutcome -RepoRoot $wt -Base $base -Config $config `
        -Authorized (Test-QueueSecurityMaintenance -Issue $issueObj -TrustedLogins @(Get-QueueTrustedLogins -Repository $Repository -Config $config))
    if ($null -ne $security) { Out-Line ([ordered]@{ issue = $Issue; status = 'security-policy'; detail = [string]$security.Detail }); return }
    $res = Invoke-Gates -Dir $wt -BaseSha $base -Label "issue-$Issue"
    Write-QueueJson -Path (Join-Path $wt '.agent-run\gates.json') -Value $res
    $res['issue'] = $Issue
    Out-Line $res
}

# ---- sync: checkpoint the task and merge the current target branch into it ----------------------

function Invoke-Sync {
    Assert-Issue
    $wt = Get-Worktree $Issue
    $issueObj = Get-QueueIssue -Repository $Repository -Number $Issue
    $target = Get-TargetBranch -Body ([string]$issueObj.body)
    $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('add', '-A')
    if ((Invoke-QueueGit -RepoRoot $wt -Arguments @('diff', '--cached', '--quiet')).ExitCode -ne 0) {
        $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('commit', '--no-verify', '-q', '-m', "WIP #$Issue (orchestrator checkpoint)")
    }
    $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('fetch', 'origin')
    $merge = Invoke-QueueGit -RepoRoot $wt -Arguments @('merge', '--no-edit', "origin/$target")
    $conflicts = @(([string](Invoke-QueueGit -RepoRoot $wt -Arguments @('diff', '--name-only', '--diff-filter=U')).Output) -split "`r?`n" | Where-Object { $_.Trim() })
    Out-Line ([ordered]@{ issue = $Issue; merged = ($merge.ExitCode -eq 0); conflicts = $conflicts
            head = (Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('rev-parse', '--short', 'HEAD')).Trim() })
}

# ---- publish: commit, merge into the target, re-gate a real merge, push, report, close -----------

function Get-Ledger {
    $path = Join-Path $orchRoot 'ledger.jsonl'
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    return @(Get-Content -LiteralPath $path | ForEach-Object { try { $_ | ConvertFrom-Json } catch { } } | Where-Object { [int](Get-Prop $_ 'issue') -eq $Issue })
}

function Invoke-Publish {
    Assert-Issue
    $wt = Get-Worktree $Issue
    $issueObj = Get-QueueIssue -Repository $Repository -Number $Issue
    $target = Get-TargetBranch -Body ([string]$issueObj.body)
    # The publication fence (AgentQueue.Binding.ps1): nothing is committed or pushed to a branch this queue does not publish to.
    $fence = Get-QueuePublishTargetProblem -Config $config -Target $target -Body ([string]$issueObj.body) -IssueNumber $Issue -RepoRoot $repoRoot
    if ($fence) { throw "#$Issue cannot be published to '$target': $fence." }
    # The task's publication scope (an automatic repair's bounds), checked on the merged tree before the push.
    Use-QueueTaskScope -Config $config -Repository $Repository -Body ([string]$issueObj.body)
    $result = Read-QueueJson -Path (Join-Path $wt '.agent-run\result.json')
    if ($null -eq $result -or [string]$result.status -ne 'completed') { throw "#$Issue has no completed worker result to publish." }
    if ((Invoke-QueueGit -RepoRoot $wt -Arguments @('grep', '-l', '-e', '^<<<<<<< ', '-e', '^>>>>>>> ', '--', '.', ':!*.md')).ExitCode -eq 0) { throw "#$Issue still has conflict markers." }
    if (Test-Merging -Dir $wt) {
        # A sync merge the worker has resolved: conclude it before the task commit.
        $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('add', '-A')
        $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('commit', '--no-verify', '-q', '--no-edit')
    }
    $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('add', '-A')
    Assert-QueueStagedWhitespace -RepoRoot $wt
    Assert-QueueStagedLfsPointers -RepoRoot $wt
    $ledger = Get-Ledger
    $workers = @($ledger | Where-Object { $_.kind -ne 'review' } | ForEach-Object { "$($_.runtime) $($_.model)" } | Select-Object -Unique)
    $message = @([string]$result.commit_title, '') + @(@($result.commit_description) | ForEach-Object { "- $_" }) +
        @('', "Refs #$Issue", "Queued-by: $($script:QueueMarkerPrefix) orchestrator ($($workers -join ', '))")
    $msgFile = Join-Path $orchRoot "commit-$Issue.txt"
    [IO.File]::WriteAllText($msgFile, ($message -join "`n"), [Text.UTF8Encoding]::new($false))
    $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('commit', '--no-verify', '-q', '--allow-empty', '-F', $msgFile)
    $taskSha = (Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('rev-parse', 'HEAD')).Trim()
    # an experiment goes only to its own explicit branch, and only with its evidence committed.
    if (Test-QueueRequiresHumanValidation -Body ([string]$issueObj.body)) {
        $targetProblem = Get-QueueExperimentTargetProblem -Body ([string]$issueObj.body) -Config $config
        if ($targetProblem) { throw "#$Issue is an experiment and cannot be published: $targetProblem." }
        $evidence = Get-QueueVisualEvidence -RepoRoot $wt -Sha $taskSha -IssueNumber $Issue
        if (-not $evidence.Ok) { Out-Line ([ordered]@{ issue = $Issue; status = 'evidence-missing'; problems = @($evidence.Problems); hint = 'README.md, "Visual experiments"' }); return }
    }

    # Integrate in a detached publish worktree, so no branch is ever checked out twice.
    $pub = Join-Path $wtRoot 'orch-publish'
    Assert-QueueDiskSpace -RepoRoot $repoRoot -Config $config -Worktree
    $null = Invoke-QueueGitChecked -RepoRoot $repoRoot -Arguments @('fetch', 'origin')
    Invoke-QueueCheckout -Action {
        Assert-QueueDiskSpace -RepoRoot $repoRoot -Config $config -Worktree
        if (-not (Test-Path -LiteralPath $pub)) { $null = Invoke-QueueGitChecked -RepoRoot $repoRoot -Arguments @('worktree', 'add', '--detach', $pub, "origin/$target") }
        else { $null = Invoke-QueueGitChecked -RepoRoot $pub -Arguments @('checkout', '-q', '--detach', "origin/$target") }
    }
    Initialize-Links -Dir $pub
    $targetSha = (Invoke-QueueGitChecked -RepoRoot $pub -Arguments @('rev-parse', 'HEAD')).Trim()
    $merge = Invoke-QueueGit -RepoRoot $pub -Arguments @('merge', '--no-edit', $taskSha)
    if ($merge.ExitCode -ne 0) {
        $null = Invoke-QueueGit -RepoRoot $pub -Arguments @('merge', '--abort')
        Out-Line ([ordered]@{ issue = $Issue; status = 'conflict'; hint = "sync -Issue $Issue, then a fix run to resolve" }); return
    }
    $head = (Invoke-QueueGitChecked -RepoRoot $pub -Arguments @('rev-parse', 'HEAD')).Trim()
    # Nothing that changes the queue's protected security policy is pushed unless the issue authorizes it,
    # whatever gates or run_tests say (AgentQueue.Security.ps1).
    $security = Get-QueueSecurityPolicyOutcome -RepoRoot $pub -Base $targetSha -Head $head -Config $config `
        -Authorized (Test-QueueSecurityMaintenance -Issue (Get-QueueIssue -Repository $Repository -Number $Issue) -TrustedLogins @(Get-QueueTrustedLogins -Repository $Repository -Config $config))
    if ($null -ne $security) { Out-Line ([ordered]@{ issue = $Issue; status = 'security-policy'; detail = [string]$security.Detail; task = $taskSha }); return }
    $gateNote = 'not re-run (fast-forward of the task tree, no merge in it)'
    # A candidate with a merge the target lacks (this publish merge, or a sync merge inside the task) is
    # a tree no gate has seen: it is gated before the push whatever the task's test flag says.
    if ($head -ne $taskSha -or (Test-QueueCandidateNeedsGates -RepoRoot $pub -Upstream $targetSha -Head $head)) {
        $g = Invoke-Gates -Publication -Dir $pub -BaseSha $targetSha -Label "merge-$Issue"
        if (-not $g.passed) { Out-Line ([ordered]@{ issue = $Issue; status = 'merged-gate-failed'; gates = $g.gates; logs = $g.logs }); return }
        $gateNote = 'merged tree re-gated: passed'
    }
    elseif (@(Get-QueueCheckGates -Config $config).Count -gt 0) {
        # A fast-forward of the task tree: the project's checks still judge it against the target it lands on.
        $g = Invoke-Gates -Publication -Dir $pub -BaseSha $targetSha -Label "check-$Issue" -OnlyChecks
        if (-not $g.passed) { Out-Line ([ordered]@{ issue = $Issue; status = 'merged-gate-failed'; gates = $g.gates; logs = $g.logs }); return }
        $gateNote = 'project checks on the fast-forward: passed'
    }
    if (Test-QueueTaskScopeLimited) {
        $forbidden = @(Get-QueueForbiddenPaths -Paths @(Get-QueueChangedPaths -RepoRoot $pub -Base $targetSha -Head 'HEAD'))
        if ($forbidden.Count -gt 0) { Out-Line ([ordered]@{ issue = $Issue; status = 'scope-refused'; paths = $forbidden; hint = 'revert these files in a fix run; only the allowed scope may change' }); return }
    }
    $push = Invoke-QueueGit -RepoRoot $pub -Arguments @('push', 'origin', "HEAD:refs/heads/$target")
    if ($push.ExitCode -ne 0) { Out-Line ([ordered]@{ issue = $Issue; status = 'push-rejected'; detail = $push.Output; hint = 'publish again (it refetches)' }); return }

    $list = { param($title, $items) if (@($items).Count) { "`n**$title**`n" + ((@($items) | ForEach-Object { "- $_" }) -join "`n") + "`n" } else { '' } }
    $gates = Read-QueueJson -Path (Join-Path $wt '.agent-run\gates.json')
    $gateLines = @()
    if ($null -ne $gates) { $gateLines = @($gates.gates | ForEach-Object { '{0}: {1} ({2} failing, {3} new)' -f $_.name, $(if ($_.passed) { 'passed' } else { 'FAILED' }), $_.failures, @($_.new).Count }) }
    $gateLines += "Publication: $gateNote"
    $reviews = @($ledger | Where-Object { $_.kind -eq 'review' } | ForEach-Object { "$($_.status) by $($_.runtime) $($_.model)" })
    $runs = @($ledger | ForEach-Object { '{0} {1} {2} {3}: {4} min, {5}' -f $_.kind, $_.runtime, $_.model, $_.status, $_.minutes, $(if ($null -ne $_.usage.cost_usd) { '$' + $_.usage.cost_usd } else { "$($_.usage.input + $_.usage.cached) in / $($_.usage.output) out tokens" }) })
    $body = "Completed by the agent-run queue (orchestrator session), commit $($head.Substring(0, 7)) on ``$target``.`n`n$([string]$result.summary)`n" +
        (& $list 'Gates' $gateLines) + (& $list 'Independent review' $reviews) + (& $list 'Validation' $result.validation_run) +
        (& $list 'Assumptions' @(Get-QueueResultField $result 'assumptions' | Where-Object { $_ })) +
        (& $list 'Design decisions' $result.design_decisions) + (& $list 'Deviations' $result.deviations) +
        (& $list 'Limitations' $result.limitations) + (& $list 'Runs' $runs)
    $findings = @(Publish-QueueFindings -Repository $Repository -Result $result -ParentNumber $Issue -RepoRoot $repoRoot -StateRoot $runRoot -Config $config)
    $body += (& $list 'Defect findings' $findings) + (& $list 'Notes' @(Get-QueueFindingNotes -Result $result))
    # The shared completion policy (AgentQueue.Completion.ps1): close, or leave an experiment open for
    # the owner with its screenshots read from the pushed commit.
    $completed = Complete-QueueTaskIssue -Repository $Repository -Number $Issue -Marker "<!-- $script:QueueMarkerPrefix-orch-published commit=$head -->" -Report $body `
        -RunId "orch-$($head.Substring(0, 10))" -Sha $head -Target $target -RepoRoot $pub -Config $config
    if ($completed.Outcome -eq 'done') { Set-IssueState -Number $Issue -Label 'agent:done' }
    Out-Line ([ordered]@{ issue = $Issue; status = 'published'; completion = [string]$completed.Outcome; commit = $head.Substring(0, 10); findings = $findings })
}

# ---- park: preserve the work for a later attempt and hand the issue back -------------------------

function Invoke-Park {
    Assert-Issue
    if (-not $State) { throw 'park needs -State ready|blocked|source-failed|infra-blocked.' }
    $wt = Get-Worktree $Issue
    $branch = "agent-recovery/$Issue/orch-" + (Get-Stamp)
    $target = Get-TargetBranch -Body ([string](Get-QueueIssue -Repository $Repository -Number $Issue).body)
    $kept = ''
    if (Test-Path -LiteralPath $wt) {
        # An unresolved sync merge is kept as it is: conflict markers and all, for the next attempt.
        $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('add', '-A')
        $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('add', '-A')
        if ((Invoke-QueueGit -RepoRoot $wt -Arguments @('diff', '--cached', '--quiet')).ExitCode -ne 0) {
            $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('commit', '--no-verify', '-q', '-m', "WIP #$Issue preserved by the orchestrator")
        }
        $ahead = (Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('rev-list', '--count', "origin/$target..HEAD")).Trim()
        if ($ahead -ne '0') {
            $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('push', '-q', 'origin', "HEAD:refs/heads/$branch")
            $kept = $branch
        }
    }
    $text = "**Handed back as ``agent:$State`` by the agent-run queue.**`n`n$Note"
    if ($kept) { $text = "<!-- $($script:QueueMarkerPrefix)-preserved branch=$kept -->`n$text`n`nPartial work is kept on ``$kept`` and will be restored on the next attempt." }
    Add-QueueIssueComment -Repository $Repository -Number $Issue -Body $text
    Set-IssueState -Number $Issue -Label "agent:$State"
    Out-Line ([ordered]@{ issue = $Issue; state = $State; preserved = $kept })
}

# ---- cleanup: remove a finished worktree without touching what its links point at ----------------

function Invoke-Cleanup {
    Assert-Issue
    $wt = Get-Worktree $Issue
    if (-not (Test-Path -LiteralPath $wt)) { Out-Line ([ordered]@{ issue = $Issue; removed = $false; reason = 'no worktree' }); return }
    if ((Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('status', '--porcelain')).Trim()) {
        Out-Line ([ordered]@{ issue = $Issue; removed = $false; reason = 'uncommitted changes: park or publish first' }); return
    }
    $unlinked = Remove-Links -Dir $wt
    $remove = Invoke-QueueGit -RepoRoot $repoRoot -Arguments @('worktree', 'remove', $wt)
    $branch = Get-TaskBranch $Issue
    $target = Get-TargetBranch -Body ([string](Get-QueueIssue -Repository $Repository -Number $Issue).body)
    $merged = (Invoke-QueueGit -RepoRoot $repoRoot -Arguments @('merge-base', '--is-ancestor', $branch, "origin/$target")).ExitCode -eq 0
    $deleted = $false
    if ($merged) { $deleted = (Invoke-QueueGit -RepoRoot $repoRoot -Arguments @('branch', '-d', $branch)).ExitCode -eq 0 }
    Out-Line ([ordered]@{ issue = $Issue; removed = ($remove.ExitCode -eq 0); detail = $remove.Output; links_removed = $unlinked
            branch_deleted = $deleted; leftover = (Test-Path -LiteralPath $wt) })
}

try {
switch ($Command) {
    'ready' { Invoke-Ready }
    'claim' { Invoke-Claim }
    'run' { Invoke-Run }
    'status' { Invoke-Status }
    'watch' { Invoke-Watch }
    'gate' { Invoke-Gate }
    'sync' { Invoke-Sync }
    'publish' { Invoke-Publish }
    'park' { Invoke-Park }
    'cleanup' { Invoke-Cleanup }
}
}
finally { Restore-QueueGitHubAuth }
