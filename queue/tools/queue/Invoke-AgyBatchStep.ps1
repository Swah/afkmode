[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    # init, status, next, claim, gate, publish, park, cleanup, summary, or a validation verb named in AgyVerbs.
    [string]$Command,
    [string]$BatchId = '',
    [string[]]$Issues = @(),
    [int]$Issue = 0,
    [string]$Model = '',
    [string]$Pool = '',
    [string]$CommitTitle = '',
    [string[]]$CommitDescription = @(),
    [string]$Summary = '',
    [string[]]$ValidationRun = @(),
    [string[]]$Limitations = @(),
    [ValidateSet('', 'ready', 'blocked', 'source-failed', 'infra-blocked')]
    [string]$State = '',
    [string]$Reason = '',
    [switch]$ForceGates,
    [string]$Repository = '',
    # GitHub account to act as (default: GitHubUser of the queue settings).
    [string]$GitHubUser = '',
    [string]$Root = ''
)

# Lifecycle helper for the manual, owner-selected issue batch (README.md).
#
# Reuses the existing queue modules for GitHub claim-race settling/withdrawal, labels,
# worktree/junction hygiene, recovery refs, host gates, and atomic publication leases.
# Never polls, never discovers extra issues from GitHub, and never launches an agent CLI.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Load Windows process supervision at the gate and proof entry points so batch bookkeeping starts without compiling it.
. (Join-Path $PSScriptRoot 'AgentQueue.Modules.ps1')
foreach ($modulePath in @(Get-QueueModulePaths -Profile 'batch')) { . $modulePath }

$repoRoot = if ($Root) { [IO.Path]::GetFullPath($Root) } else { Get-QueueRepoRoot }
$configRoot = if (Test-Path -LiteralPath (Join-Path $repoRoot '.afkmode\config.yml') -PathType Leaf) { $repoRoot } else { Get-QueueRepoRoot }
$config = Get-QueueConfig -RepoRoot $configRoot
$script:QueueGateConcurrency = Get-QueueGateConcurrency -Config $config
$script:AgyValidationVerbNames = @(Get-AgyValidationVerbNames -Config $config)
if (@('init', 'status', 'next', 'claim', 'gate', 'publish', 'park', 'cleanup', 'summary') + $script:AgyValidationVerbNames -cnotcontains $Command) {
    throw "Unknown command '$Command'. Commands: init, status, next, claim, gate, publish, park, cleanup, summary$(if ($script:AgyValidationVerbNames.Count) { ', ' + ($script:AgyValidationVerbNames -join ', ') })."
}
$runRoot = Get-QueueRunRoot -RepoRoot $repoRoot
$batchRoot = Join-Path $runRoot 'agy-batch'
$null = New-Item -ItemType Directory -Force -Path $batchRoot
$Repository = Connect-QueueBoundGitHub -Config $config -GitHubUser $GitHubUser -Repository $Repository -RepoRoot $repoRoot `
    -Write:($Command -in @('claim', 'publish', 'park')) -Git:($Command -in @('claim', 'publish', 'park'))
try {   # until the end of the script
$allStateLabels = @('agent:ready', 'agent:running', 'agent:done', 'agent:blocked', 'agent:source-failed', 'agent:infra-blocked')

function Out-BatchJson {
    param($Value)
    $Value | ConvertTo-Json -Compress -Depth 12
}

function Get-BatchManifestPath {
    param([Parameter(Mandatory)][string]$Id)
    if ($Id -notmatch '^[A-Za-z0-9._-]{1,64}$') {
        throw "Invalid BatchId '$Id'. Use 1-64 characters from [A-Za-z0-9._-]."
    }
    return (Join-Path $batchRoot "$Id.json")
}

function Read-BatchManifest {
    param([Parameter(Mandatory)][string]$Id)
    $path = Get-BatchManifestPath -Id $Id
    $manifest = Read-QueueJson -Path $path
    if ($null -eq $manifest) {
        throw "Batch manifest '$Id' not found at $path. Initialize a batch first with 'init -Issues <numbers>'."
    }
    return $manifest
}

function Save-BatchManifest {
    param([Parameter(Mandatory)]$Manifest)
    $Manifest.updated_utc = [DateTime]::UtcNow.ToString('o')
    $path = Get-BatchManifestPath -Id ([string]$Manifest.batch_id)
    Write-QueueJson -Path $path -Value $Manifest
}

function Get-BatchItem {
    param([Parameter(Mandatory)]$Manifest, [Parameter(Mandatory)][int]$Number)
    $frozen = @($Manifest.frozen_issues | ForEach-Object { [int]$_ })
    if ($frozen -notcontains $Number) {
        throw "Issue #$Number is not in the frozen batch '$($Manifest.batch_id)' (authorized: $($frozen -join ', ')). Never extend a batch without a new owner instruction."
    }
    $item = @($Manifest.items | Where-Object { [int]$_.issue -eq $Number }) | Select-Object -First 1
    if ($null -eq $item) {
        throw "Batch manifest '$($Manifest.batch_id)' is missing item record for #$Number."
    }
    return $item
}

function Get-BatchTargetBranch {
    param([AllowEmptyString()][string]$Body)
    $target = Get-MetadataValue -Body $Body -Name 'target_branch'
    if ($target) { return $target }
    if ($config.DefaultBranch) { return [string]$config.DefaultBranch }
    return 'main'
}

function Set-BatchIssueState {
    param([int]$Number, [string]$Label)
    Set-QueueIssueLabels -Repository $Repository -Number $Number -Add @($Label) -Remove @($allStateLabels | Where-Object { $_ -ne $Label })
}

function Get-BatchEligibility {
    param([Parameter(Mandatory)]$Manifest, [Parameter(Mandatory)][int]$Number)
    try {
        $issueObj = Get-QueueIssue -Repository $Repository -Number $Number
    }
    catch {
        return [pscustomobject]@{ Eligible = $false; Reason = "issue #$Number could not be loaded: $($_.Exception.Message)"; Issue = $null }
    }
    if ([string]$issueObj.state -ne 'OPEN') {
        return [pscustomobject]@{ Eligible = $false; Reason = "issue #$Number is $($issueObj.state) (not OPEN)"; Issue = $issueObj }
    }
    $title = [string]$issueObj.title
    $prefix = [string]$config.TitlePrefix
    if ($prefix -and -not $title.StartsWith($prefix)) {
        return [pscustomobject]@{ Eligible = $false; Reason = "title does not start with '$prefix'"; Issue = $issueObj }
    }
    $trusted = @(Get-QueueTrustedLogins -Repository $Repository -Config $config)
    $author = if ($issueObj.author -and $issueObj.author.PSObject.Properties['login']) { [string]$issueObj.author.login } else { '' }
    if ($trusted.Count -gt 0 -and $trusted -notcontains $author) {
        return [pscustomobject]@{ Eligible = $false; Reason = "author '$author' is not in TrustedAuthors ($($trusted -join ', '))"; Issue = $issueObj }
    }
    $body = [string]$issueObj.body
    $labels = @(Get-LabelNames -Issue $issueObj)
    # Schema, a finished experiment waiting for the owner or an experiment without its own branch.
    # A night shift task is the watcher's own: only there are its quota, its folders and its stage checked.
    if (Test-QueueNightShiftIssue -Body $body -IssueNumber $Number -StateRoot (Join-Path $repoRoot '.agent-run')) {
        return [pscustomobject]@{ Eligible = $false; Reason = 'it is a night shift task, which only the queue watcher runs'; Issue = $issueObj }
    }
    $admission = Get-QueueAdmissionProblem -Body $body -Labels $labels -Config $config -IssueNumber $Number -RepoRoot $repoRoot
    if ($admission) {
        return [pscustomobject]@{ Eligible = $false; Reason = $admission; Issue = $issueObj }
    }
    if ($labels -contains 'agent:running') {
        return [pscustomobject]@{ Eligible = $false; Reason = 'already agent:running (claimed by another worker or watcher)'; Issue = $issueObj }
    }
    $blocked = @($labels | Where-Object { $script:QueueBlockedLabels -contains $_ })
    if ($blocked.Count -gt 0) {
        return [pscustomobject]@{ Eligible = $false; Reason = "has blocked label: $($blocked -join ', ')"; Issue = $issueObj }
    }
    if ($labels -notcontains 'agent:ready') {
        return [pscustomobject]@{ Eligible = $false; Reason = 'missing agent:ready label'; Issue = $issueObj }
    }
    $taskAgent = Get-QueueTaskAgent -Body $body
    $taskAccount = Get-QueueTaskAccount -Body $body
    if ($taskAccount -ne 'auto') {
        return [pscustomobject]@{ Eligible = $false; Reason = "pinned to account '$taskAccount'; the Antigravity batch never runs pinned tasks (a queue watcher does)"; Issue = $issueObj }
    }
    if ($taskAgent -ne 'any') {
        return [pscustomobject]@{ Eligible = $false; Reason = "agent affinity '$taskAgent' is incompatible with Antigravity batch"; Issue = $issueObj }
    }
    $deps = @(Get-QueueDependencies -Body $body)
    foreach ($dep in $deps) {
        $batchDep = @($Manifest.items | Where-Object { [int]$_.issue -eq $dep }) | Select-Object -First 1
        if ($null -ne $batchDep -and [string]$batchDep.status -in @('skipped', 'parked', 'failed')) {
            return [pscustomobject]@{ Eligible = $false; Reason = "depends on #$dep which did not complete in this batch ($($batchDep.status))"; Issue = $issueObj }
        }
        try {
            $depObj = Get-QueueIssue -Repository $Repository -Number $dep
        }
        catch {
            return [pscustomobject]@{ Eligible = $false; Reason = "dependency #$dep could not be loaded: $($_.Exception.Message)"; Issue = $issueObj }
        }
        if ([string]$depObj.state -ne 'CLOSED') {
            return [pscustomobject]@{ Eligible = $false; Reason = "dependency #$dep is still $($depObj.state)"; Issue = $issueObj }
        }
    }
    return [pscustomobject]@{ Eligible = $true; Reason = ''; Issue = $issueObj }
}

function Remove-BatchWorktreeSafe {
    param([string]$Worktree, [string]$Branch, [string]$Target, [string]$ScratchDir)
    $result = [ordered]@{ worktree_removed = $false; branch_deleted = $false; scratch_removed = $false; links_unlinked = 0; detail = '' }
    if ($Worktree -and (Test-Path -LiteralPath $Worktree)) {
        $dirty = Invoke-QueueGit -RepoRoot $Worktree -Arguments @('status', '--porcelain')
        if ($dirty.ExitCode -eq 0 -and -not [string]::IsNullOrWhiteSpace([string]$dirty.Output)) {
            $result.detail = "worktree kept (uncommitted changes present): $Worktree"
            return [pscustomobject]$result
        }
        $unlinked = @(Remove-QueueWorktreeLinks -Worktree $Worktree)
        $result.links_unlinked = $unlinked.Count
        if (@(Find-QueueReparseDirectories -Root $Worktree).Count -gt 0) {
            $result.detail = "worktree kept (reparse point still present): $Worktree"
            return [pscustomobject]$result
        }
        $rem = Invoke-QueueGit -RepoRoot $repoRoot -Arguments @('-c', 'core.longpaths=true', 'worktree', 'remove', $Worktree)
        $result.worktree_removed = ($rem.ExitCode -eq 0)
        if (-not $result.worktree_removed) { $result.detail = [string]$rem.Output }
    }
    else {
        $result.worktree_removed = $true
        $null = Invoke-QueueGit -RepoRoot $repoRoot -Arguments @('worktree', 'prune')
    }
    if ($result.worktree_removed -and $Branch) {
        $exists = (Invoke-QueueGit -RepoRoot $repoRoot -Arguments @('rev-parse', '--verify', '--quiet', "refs/heads/$Branch")).ExitCode -eq 0
        if ($exists -and $Target) {
            $merged = (Invoke-QueueGit -RepoRoot $repoRoot -Arguments @('merge-base', '--is-ancestor', $Branch, "origin/$Target")).ExitCode -eq 0
            if ($merged) {
                $result.branch_deleted = ((Invoke-QueueGit -RepoRoot $repoRoot -Arguments @('branch', '-d', $Branch)).ExitCode -eq 0)
            }
        }
    }
    if ($ScratchDir -and (Test-Path -LiteralPath $ScratchDir)) {
        $scratchParent = [IO.Path]::GetFullPath((Join-Path $repoRoot '.agent-scratch'))
        $fullScratch = [IO.Path]::GetFullPath($ScratchDir)
        if ($fullScratch.StartsWith($scratchParent + '\', [StringComparison]::OrdinalIgnoreCase)) {
            try {
                [IO.Directory]::Delete($fullScratch, $true)
                $result.scratch_removed = $true
            }
            catch {
                $result.detail = ($result.detail + " scratch cleanup failed: $($_.Exception.Message)").Trim()
            }
        }
    }
    return [pscustomobject]$result
}

function Invoke-BatchGatesForDir {
    param([string]$Dir, [string]$BaseSha, [string]$RunId, [int]$IssueNumber, [string]$Where, [switch]$OnlyChecks, [string]$Head = '', [switch]$SkipCheckGates, [switch]$Publication)
    foreach ($modulePath in @(Get-QueueModulePaths -Profile 'process')) { . $modulePath }
    $changed = @(Get-QueueChangedPaths -RepoRoot $Dir -Base $BaseSha -Head $Head)
    $selection = Select-QueueGates -Config $config -ChangedPaths $changed -SkipCheckGates:$SkipCheckGates
    # A project check (Kind: check) compares with the base commit (or Base..Head at publication); OnlyChecks runs just those.
    $selected = @($selection.Gates)
    if ($OnlyChecks) { $selected = @(Select-QueueCheckRunGates -Gates $selected) }
    $selected = @(Set-QueueCheckBaseline -Gates $selected -Baseline (New-QueueCheckBaseline -Mode base -Base $BaseSha -Head $Head))
    # A project check that already passed on this tree against this upstream (the pre-lease verification) is not run again.
    $checkPlan = $null
    $selectedChecks = @(Select-QueueCheckRunGates -Gates $selected)
    if (@($selected | Where-Object { Test-QueueCheckGate $_ }).Count -gt 0) {
        $contentTree = ''
        try { $contentTree = Get-QueueContentTree -RepoRoot $Dir } catch { }
        $checkPlan = Get-QueueGateReusePlan -RepoRoot $Dir -Gates $selectedChecks -StateRoot $(if ($contentTree) { $runRoot } else { '' }) -Config $config -Tree $contentTree
    }
    $logDir = Join-Path $batchRoot ("gates-$IssueNumber-$RunId")
    $null = New-Item -ItemType Directory -Force -Path $logDir
    $report = @()
    $passed = $true
    $failedDetail = ''
    $failedOutcome = $null
    $failedName = ''
    foreach ($gate in $selected) {
        $res = if ($null -ne $checkPlan -and @($selectedChecks | Where-Object { [string]$_.Name -ceq [string]$gate.Name }).Count -gt 0) { Invoke-QueueGateCached -Publication:$Publication -RepoRoot $Dir -Gate $gate -LogPath (Join-Path $logDir ([string]$gate.Name)) -RunId $RunId -Plan $checkPlan -IssueNumber $IssueNumber }
            else { Invoke-QueueGate -Publication:$Publication -RepoRoot $Dir -Gate $gate -LogPath (Join-Path $logDir ([string]$gate.Name)) -RunId $RunId }
        $ok = [bool]$res.Passed
        $kind = Get-QueueGateKind -Outcome $res
        $snippet = if ($ok) { '' } else {
            $d = [string]$res.Detail
            if ($d.Length -gt 600) { $d.Substring(0, 600) } else { $d }
        }
        $report += [ordered]@{ name = [string]$gate.Name; passed = $ok; kind = $kind; exit = [int]$res.ExitCode; seconds = [int]$res.Seconds; detail = $snippet }
        if (-not $ok) {
            $passed = $false
            $failedDetail = "$snippet`nLogs: $logDir"
            $failedOutcome = $res
            $failedName = [string]$gate.Name
            break
        }
    }
    $lines = @($selection.Skipped) + @($report | ForEach-Object { if ($_.passed) { "$($_.name): passed" } else { "$($_.name): FAILED ($($_.kind))" } })
    try {
        $comment = Format-QueueGateStepComment -IssueNumber $IssueNumber -Round 1 -RunId $RunId -Lines $lines -FailureDetail $failedDetail -Where $Where
        Add-QueueIssueComment -Repository $Repository -Number $IssueNumber -Body $comment
    }
    catch { Write-Warning "Could not post gate step comment on #${IssueNumber}: $($_.Exception.Message)" }
    return [pscustomobject]@{ Passed = $passed; Lines = $lines; Report = $report; Logs = $logDir; Detail = $failedDetail; Outcome = $failedOutcome; GateName = $failedName }
}

# ---- Commands ------------------------------------------------------------------------------------

switch ($Command) {
    'init' {
        $ordered = New-Object System.Collections.Generic.List[int]
        foreach ($raw in @($Issues)) {
            foreach ($token in @(([string]$raw) -split '[,\s]+')) {
                $clean = $token.Trim().TrimStart('#')
                if (-not $clean) { continue }
                $parsed = 0
                if (-not [int]::TryParse($clean, [ref]$parsed) -or $parsed -le 0) {
                    throw "Issue numbers must be positive integers (got '$token')."
                }
                if (-not $ordered.Contains($parsed)) { [void]$ordered.Add($parsed) }
            }
        }
        if ($BatchId) {
            $existingPath = Get-BatchManifestPath -Id $BatchId
            if (Test-Path -LiteralPath $existingPath -PathType Leaf) {
                $manifest = Read-BatchManifest -Id $BatchId
                if ($ordered.Count -gt 0) {
                    $existing = @($manifest.frozen_issues | ForEach-Object { [int]$_ })
                    $same = ($existing.Count -eq $ordered.Count)
                    if ($same) {
                        for ($i = 0; $i -lt $existing.Count; $i++) {
                            if ($existing[$i] -ne $ordered[$i]) { $same = $false; break }
                        }
                    }
                    if (-not $same) {
                        throw "Batch '$BatchId' is frozen to [$($existing -join ', ')]. Refusing to alter scope to [$($ordered -join ', ')]; start a new batch if the owner authorized a different list."
                    }
                }
                if ($Model) { $manifest.model = $Model }
                if ($Pool) { $manifest.pool = $Pool }
                Save-BatchManifest -Manifest $manifest
                Out-BatchJson ([ordered]@{
                    action = 'resumed'; batch_id = $manifest.batch_id; manifest = $existingPath
                    frozen_issues = @($manifest.frozen_issues); model = [string]$manifest.model; pool = [string]$manifest.pool
                })
                exit 0
            }
        }
        if ($ordered.Count -eq 0) {
            throw "init requires -Issues with one or more owner-selected issue numbers (e.g. -Issues 201,205,209)."
        }
        $id = if ($BatchId) { $BatchId } else { 'batch-' + (New-QueueRunId) }
        $now = [DateTime]::UtcNow.ToString('o')
        $items = @($ordered.ToArray() | ForEach-Object {
            [ordered]@{
                issue = $_; status = 'pending'; reason = ''; run_id = ''; worktree = ''; branch = ''; scratch = ''
                target_branch = ''; base_sha = ''; restored_from = ''; restored_conflicts = @()
                published_sha = ''; preserved_branch = ''; parked_state = ''; gate_lines = @(); updated_utc = $now
            }
        })
        $manifest = [ordered]@{
            schema = 1; batch_id = $id; created_utc = $now; updated_utc = $now; repository = $Repository
            frozen_issues = @($ordered.ToArray()); model = $Model; pool = $Pool; items = $items
        }
        $path = Get-BatchManifestPath -Id $id
        Write-QueueJson -Path $path -Value $manifest
        Out-BatchJson ([ordered]@{
            action = 'initialized'; batch_id = $id; manifest = $path
            frozen_issues = @($ordered.ToArray()); model = $Model; pool = $Pool
        })
    }

    'status' {
        if (-not $BatchId) { throw 'status requires -BatchId.' }
        $manifest = Read-BatchManifest -Id $BatchId
        $rows = @($manifest.items | ForEach-Object {
            [ordered]@{
                issue = [int]$_.issue; status = [string]$_.status; reason = [string]$_.reason
                run_id = [string]$_.run_id; published_sha = [string]$_.published_sha
                preserved_branch = [string]$_.preserved_branch; parked_state = [string]$_.parked_state
            }
        })
        Out-BatchJson ([ordered]@{
            batch_id = [string]$manifest.batch_id; repository = [string]$manifest.repository
            frozen_issues = @($manifest.frozen_issues); model = [string]$manifest.model; pool = [string]$manifest.pool
            items = $rows
        })
    }

    'next' {
        if (-not $BatchId) { throw 'next requires -BatchId.' }
        $manifest = Read-BatchManifest -Id $BatchId
        $active = @($manifest.items | Where-Object { [string]$_.status -eq 'claimed' }) | Select-Object -First 1
        if ($null -ne $active) {
            Out-BatchJson ([ordered]@{
                action = 'resume-active'; batch_id = $BatchId; issue = [int]$active.issue
                run_id = [string]$active.run_id; worktree = [string]$active.worktree
                branch = [string]$active.branch; scratch = [string]$active.scratch
                target_branch = [string]$active.target_branch
            })
            exit 0
        }
        $pending = @($manifest.items | Where-Object { [string]$_.status -eq 'pending' }) | Select-Object -First 1
        if ($null -eq $pending) {
            Out-BatchJson ([ordered]@{ action = 'done'; batch_id = $BatchId })
            exit 0
        }
        $num = [int]$pending.issue
        $check = Get-BatchEligibility -Manifest $manifest -Number $num
        if (-not $check.Eligible) {
            $pending.status = 'skipped'
            $pending.reason = $check.Reason
            $pending.updated_utc = [DateTime]::UtcNow.ToString('o')
            Save-BatchManifest -Manifest $manifest
            Out-BatchJson ([ordered]@{
                action = 'skip'; batch_id = $BatchId; issue = $num; reason = $check.Reason
            })
            exit 0
        }
        $body = [string]$check.Issue.body
        Out-BatchJson ([ordered]@{
            action = 'claim'; batch_id = $BatchId; issue = $num; title = [string]$check.Issue.title
            difficulty = (Get-QueueDifficulty -Body $body)
            run_tests = (Test-QueueFlag -Body $body -Name 'run_tests' -Default $false)
            target_branch = (Get-BatchTargetBranch -Body $body)
        })
    }

    'claim' {
        if (-not $BatchId) { throw 'claim requires -BatchId.' }
        if ($Issue -le 0) { throw 'claim requires -Issue <number>.' }
        $manifest = Read-BatchManifest -Id $BatchId
        $item = Get-BatchItem -Manifest $manifest -Number $Issue
        if ([string]$item.status -eq 'claimed' -and $item.worktree -and (Test-Path -LiteralPath ([string]$item.worktree))) {
            Out-BatchJson ([ordered]@{
                claimed = $true; resumed = $true; batch_id = $BatchId; issue = $Issue
                run_id = [string]$item.run_id; worktree = [string]$item.worktree
                branch = [string]$item.branch; scratch = [string]$item.scratch
                target_branch = [string]$item.target_branch; base_sha = [string]$item.base_sha
            })
            exit 0
        }
        $otherActive = @($manifest.items | Where-Object { [string]$_.status -eq 'claimed' -and [int]$_.issue -ne $Issue }) | Select-Object -First 1
        if ($null -ne $otherActive) {
            throw "Cannot claim #$Issue while #$($otherActive.issue) is still active in batch '$BatchId' (sequential execution required)."
        }
        if ([string]$item.status -ne 'pending') {
            throw "Issue #$Issue has status '$($item.status)' in batch '$BatchId' and cannot be claimed."
        }
        Assert-QueueDiskSpace -RepoRoot $repoRoot -Config $config -Worktree
        $check = Get-BatchEligibility -Manifest $manifest -Number $Issue
        if (-not $check.Eligible) {
            $item.status = 'skipped'
            $item.reason = $check.Reason
            $item.updated_utc = [DateTime]::UtcNow.ToString('o')
            Save-BatchManifest -Manifest $manifest
            Out-BatchJson ([ordered]@{ claimed = $false; batch_id = $BatchId; issue = $Issue; reason = $check.Reason })
            exit 0
        }

        $issueObj = $check.Issue
        $body = [string]$issueObj.body
        $target = Get-BatchTargetBranch -Body $body
        # Finish the fetch and recheck space while a pause can still leave the item pending.
        $null = Invoke-QueueGitChecked -RepoRoot $repoRoot -Arguments @('fetch', 'origin', $target)
        Assert-QueueDiskSpace -RepoRoot $repoRoot -Config $config -Worktree
        $runId = 'agy-' + (New-QueueRunId)
        $shortRun = $runId.Substring($runId.Length - 6)
        $claimBody = "<!-- $($script:QueueMarkerPrefix)-claim run=$runId -->`nClaimed by Antigravity user-selected batch (``$BatchId``)."
        Add-QueueIssueComment -Repository $Repository -Number $Issue -Body $claimBody
        if ($script:QueueClaimSettleSeconds -gt 0) {
            Start-Sleep -Seconds $script:QueueClaimSettleSeconds
        }
        $refreshed = Get-QueueIssue -Repository $Repository -Number $Issue
        $authorization = Get-QueueTaskAuthorizationProblem -Issue $refreshed -TrustedLogins @(Get-QueueTrustedLogins -Repository $Repository -Config $config) -Config $config
        if ($authorization -or $refreshed.title -cne $issueObj.title -or $refreshed.body -cne $issueObj.body) {
            Add-QueueIssueComment -Repository $Repository -Number $Issue -Body "<!-- $script:QueueMarkerPrefix-claim-withdrawn run=$runId -->`nTask authorization or content changed during claim."
            $item.status = 'skipped'
            $item.reason = 'task authorization or content changed during claim'
            $item.updated_utc = [DateTime]::UtcNow.ToString('o')
            Save-BatchManifest -Manifest $manifest
            Out-BatchJson ([ordered]@{ claimed = $false; batch_id = $BatchId; issue = $Issue; reason = $item.reason })
            exit 0
        }
        $winner = Get-QueueClaimWinner -Issue $refreshed -RunId $runId
        if ($winner -ne $runId) {
            Add-QueueIssueComment -Repository $Repository -Number $Issue -Body ("<!-- $($script:QueueMarkerPrefix)-claim-withdrawn run=$runId -->`nAntigravity batch ``$BatchId`` withdrew its claim (earlier claim won: ``$winner``).")
            $item.status = 'skipped'
            $item.reason = "lost claim race to $winner"
            $item.updated_utc = [DateTime]::UtcNow.ToString('o')
            Save-BatchManifest -Manifest $manifest
            Out-BatchJson ([ordered]@{ claimed = $false; batch_id = $BatchId; issue = $Issue; winner = $winner; reason = 'lost-claim' })
            exit 0
        }

        Set-BatchIssueState -Number $Issue -Label 'agent:running'

        $wt = Join-Path (Get-QueueWorktreesRoot -RepoRoot $repoRoot) ("agy-$Issue-$shortRun")
        $branch = "agy/issue-$Issue-$shortRun"
        $scratch = Join-Path (Join-Path $repoRoot '.agent-scratch') ("agy-batch-$BatchId-$Issue")
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $wt)
        Invoke-QueueCheckout -Action {
            $null = Invoke-QueueGitChecked -RepoRoot $repoRoot -Arguments @('-c', 'core.longpaths=true', 'worktree', 'add', '-q', '-B', $branch, $wt, "origin/$target")
            $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('config', 'core.longpaths', 'true')
            try { Sync-QueueLfsObjects -RepoRoot $wt -Branch $target } catch { Write-Warning "LFS sync skipped: $($_.Exception.Message)" }
        }
        $null = Initialize-QueueWorktreeLinks -RepoRoot $repoRoot -Worktree $wt
        $null = New-Item -ItemType Directory -Force -Path $scratch
        $gdignore = Join-Path $scratch '.gdignore'
        if (-not (Test-Path -LiteralPath $gdignore)) { [IO.File]::WriteAllText($gdignore, '') }

        $agentRun = Join-Path $wt '.agent-run'
        $null = New-Item -ItemType Directory -Force -Path $agentRun
        $preserved = Get-QueuePreservedBranch -Issue $refreshed
        $conflicts = @()
        $restored = $false
        if ($preserved) {
            $restore = Restore-QueuePreservedWork -RepoRoot $wt -RecoveryBranch $preserved
            if ($restore.Restored) {
                $restored = $true
                $conflicts = @($restore.Conflicts)
            }
        }
        $baseSha = (Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('rev-parse', 'HEAD')).Trim()
        $activeModel = if ($Model) { $Model } elseif ($manifest.model) { [string]$manifest.model } else { 'inherited' }
        $activePool = if ($Pool) { $Pool } elseif ($manifest.pool) { [string]$manifest.pool } else { 'inherited' }
        $acctObj = [pscustomobject]@{ Provider = 'antigravity'; Name = $activePool }
        $modelObj = [pscustomobject]@{ Model = $activeModel; Effort = 'session' }
        $packet = New-QueueTaskPacket -Issue $refreshed -Repository $Repository -Branch $branch -BaseSha $baseSha `
            -Account $acctObj -Model $modelObj -Difficulty (Get-QueueDifficulty -Body $body) `
            -RestoredWork $restored -RestoredConflicts $conflicts `
            -TrustedLogins @(Get-QueueTrustedLogins -Repository $Repository -Config $config) -Config $config
        [IO.File]::WriteAllText((Join-Path $agentRun 'current-task.md'), $packet, [Text.UTF8Encoding]::new($false))

        $item.status = 'claimed'
        $item.reason = ''
        $item.run_id = $runId
        $item.worktree = $wt
        $item.branch = $branch
        $item.scratch = $scratch
        $item.target_branch = $target
        $item.base_sha = $baseSha
        $item.restored_from = $(if ($restored) { $preserved } else { '' })
        $item.restored_conflicts = @($conflicts)
        $item.updated_utc = [DateTime]::UtcNow.ToString('o')
        Save-BatchManifest -Manifest $manifest

        Out-BatchJson ([ordered]@{
            claimed = $true; resumed = $false; batch_id = $BatchId; issue = $Issue; run_id = $runId
            worktree = $wt; branch = $branch; scratch = $scratch; target_branch = $target; base_sha = $baseSha
            packet = (Join-Path $agentRun 'current-task.md'); restored_from = [string]$item.restored_from
            restored_conflicts = @($conflicts)
        })
    }

    { $_ -in $script:AgyValidationVerbNames } {
        # Fixed validation verbs (AgentQueue.AgyValidation.ps1): host-defined commands in the active
        # issue's worktree only, no payload, refused when the worker changed the tool they run.
        $verb = $Command
        if (-not $BatchId) { throw "$verb requires -BatchId." }
        if ($Issue -le 0) { throw "$verb requires -Issue <number>." }
        $manifest = Read-BatchManifest -Id $BatchId
        $item = Get-BatchItem -Manifest $manifest -Number $Issue
        if ([string]$item.status -ne 'claimed' -or -not $item.worktree -or -not (Test-Path -LiteralPath ([string]$item.worktree))) {
            throw "Issue #$Issue is not actively claimed with a worktree in batch '$BatchId'."
        }
        $logDir = Join-Path $batchRoot ("verify-$Issue-$([string]$item.run_id)-$verb")
        foreach ($modulePath in @(Get-QueueModulePaths -Profile 'process')) { . $modulePath }
        $v = Invoke-AgyValidationVerb -Verb $verb -Worktree ([string]$item.worktree) -BaseSha ([string]$item.base_sha) -LogDir $logDir -RunId ([string]$item.run_id) -Config $config
        $line = if ($v.Refused) { "${verb}: refused (changed host tooling)" } elseif ($v.Passed) { "${verb}: passed" } else { "${verb}: FAILED" }
        $previous = if ($item.PSObject.Properties['verified']) { @($item.verified | Where-Object { -not ([string]$_).StartsWith("${verb}:") }) } else { @() }
        $item | Add-Member -NotePropertyName 'verified' -NotePropertyValue (@($previous) + @($line)) -Force
        $item.updated_utc = [DateTime]::UtcNow.ToString('o')
        Save-BatchManifest -Manifest $manifest
        Out-BatchJson ([ordered]@{
            issue = $Issue; verb = $verb; passed = [bool]$v.Passed; refused = [bool]$v.Refused
            checks = @($v.Checks); logs = [string]$v.Logs; detail = [string]$v.Detail
        })
    }

    'gate' {
        if (-not $BatchId) { throw 'gate requires -BatchId.' }
        if ($Issue -le 0) { throw 'gate requires -Issue <number>.' }
        $manifest = Read-BatchManifest -Id $BatchId
        $item = Get-BatchItem -Manifest $manifest -Number $Issue
        if ([string]$item.status -ne 'claimed' -or -not $item.worktree -or -not (Test-Path -LiteralPath ([string]$item.worktree))) {
            throw "Issue #$Issue is not actively claimed with a worktree in batch '$BatchId'."
        }
        $issueObj = Get-QueueIssue -Repository $Repository -Number $Issue
        $issueBody = [string]$issueObj.body
        $runTests = Test-QueueFlag -Body $issueBody -Name 'run_tests' -Default $false
        $gateTarget = if ($item.target_branch) { [string]$item.target_branch } else { Get-BatchTargetBranch -Body $issueBody }
        $runCheckGates = Test-QueueShouldRunCheckGates -Config $config -Body $issueBody -TargetBranch $gateTarget -RunTests ($runTests -or $ForceGates)
        # The queue's protected security policy (AgentQueue.Security.ps1), before any gate runs the changed files and whatever run_tests says.
        $security = Get-QueueSecurityPolicyOutcome -RepoRoot ([string]$item.worktree) -Base ([string]$item.base_sha) -Config $config `
            -Authorized (Test-QueueSecurityMaintenance -Issue $issueObj -TrustedLogins @(Get-QueueTrustedLogins -Repository $Repository -Config $config))
        if ($null -ne $security) {
            $item.gate_lines = @('Security policy: FAILED (security-policy)')
            $item.updated_utc = [DateTime]::UtcNow.ToString('o')
            Save-BatchManifest -Manifest $manifest
            Out-BatchJson ([ordered]@{ issue = $Issue; passed = $false; skipped = $false; lines = @($item.gate_lines); detail = [string]$security.Detail })
            exit 0
        }
        if (-not $runTests -and -not $ForceGates -and -not $runCheckGates) {
            $item.gate_lines = @('Host gates skipped (run_tests: false)')
            $item.updated_utc = [DateTime]::UtcNow.ToString('o')
            Save-BatchManifest -Manifest $manifest
            Out-BatchJson ([ordered]@{ issue = $Issue; passed = $true; skipped = $true; lines = @($item.gate_lines) })
            exit 0
        }
        $g = Invoke-BatchGatesForDir -Dir ([string]$item.worktree) -BaseSha ([string]$item.base_sha) -RunId ([string]$item.run_id) -IssueNumber $Issue -Where "agy-batch-$BatchId" -OnlyChecks:(-not $runTests -and -not $ForceGates) -SkipCheckGates:(-not $runCheckGates)
        $item.gate_lines = @($g.Lines)
        $item.updated_utc = [DateTime]::UtcNow.ToString('o')
        Save-BatchManifest -Manifest $manifest
        Out-BatchJson ([ordered]@{ issue = $Issue; passed = $g.Passed; skipped = $false; lines = @($g.Lines); logs = $g.Logs; detail = $g.Detail })
    }

    'publish' {
        if (-not $BatchId) { throw 'publish requires -BatchId.' }
        if ($Issue -le 0) { throw 'publish requires -Issue <number>.' }
        $manifest = Read-BatchManifest -Id $BatchId
        $item = Get-BatchItem -Manifest $manifest -Number $Issue

        # Idempotent guard: prevent duplicate commits or comments on resume.
        if ([string]$item.status -eq 'published' -and $item.published_sha) {
            Out-BatchJson ([ordered]@{
                status = 'already-published'; batch_id = $BatchId; issue = $Issue; commit = [string]$item.published_sha
            })
            exit 0
        }
        $issueObj = Get-QueueIssue -Repository $Repository -Number $Issue
        # The task's publication scope (an automatic repair's bounds); Publish-QueueBranch enforces it.
        Use-QueueTaskScope -Config $config -Repository $Repository -Body ([string]$issueObj.body)
        $labels = @(Get-LabelNames -Issue $issueObj)
        $runId = [string]$item.run_id
        $pubMarker = if ($runId) { "<!-- $($script:QueueMarkerPrefix)-agy-published run=$runId" } else { '' }
        $alreadyCommented = $false
        if ($pubMarker) {
            foreach ($c in @($issueObj.comments)) {
                if (([string]$c.body).Contains($pubMarker)) { $alreadyCommented = $true; break }
            }
        }
        if ([string]$issueObj.state -eq 'CLOSED' -or ($labels -contains 'agent:done') -or ($labels -contains $script:QueueValidationLabel) -or $alreadyCommented) {
            $item.status = 'published'
            $item.updated_utc = [DateTime]::UtcNow.ToString('o')
            Save-BatchManifest -Manifest $manifest
            Out-BatchJson ([ordered]@{
                status = 'already-published'; batch_id = $BatchId; issue = $Issue; commit = [string]$item.published_sha
                detail = 'Issue is already closed, labeled agent:done, or carries this run''s publication marker.'
            })
            exit 0
        }

        if ([string]$item.status -ne 'claimed' -or -not $item.worktree -or -not (Test-Path -LiteralPath ([string]$item.worktree))) {
            throw "Issue #$Issue is not actively claimed with a worktree in batch '$BatchId'."
        }
        $wt = [string]$item.worktree
        $target = [string]$item.target_branch
        if (-not $target) { $target = Get-BatchTargetBranch -Body ([string]$issueObj.body) }
        # The publication fence: the issue as it is now still sends its work to this branch, and this queue
        # still publishes there (AgentQueue.Binding.ps1). Nothing is committed or pushed otherwise.
        $fence = Get-QueuePublishTargetProblem -Config $config -Target $target -Body ([string]$issueObj.body) -IssueNumber $Issue -RepoRoot $repoRoot
        if ($fence) { throw "Issue #$Issue cannot be published to '$target': $fence." }
        # Explicit text wins; otherwise the worker's .agent-scratch\agy-result.json supplies it, so the
        # granted publish command needs no free-text arguments (README.md).
        $text = Resolve-AgyPublishText -Result (Read-AgyWorkerResult -Worktree $wt) -CommitTitle $CommitTitle `
            -CommitDescription $CommitDescription -Summary $Summary -ValidationRun $ValidationRun -Limitations $Limitations

        if ((Invoke-QueueGit -RepoRoot $wt -Arguments @('grep', '-l', '-e', '^<<<<<<< ', '-e', '^>>>>>>> ', '--', '.', ':!*.md')).ExitCode -eq 0) {
            throw "Issue #$Issue worktree still contains conflict markers."
        }
        # Only the host commits (README.md, "Only the host commits"): the worker's own commits are kept on a
        # ref and folded back into edits on the last host-owned HEAD, then committed below as one host commit.
        $hostHead = if ($item.PSObject.Properties['host_head'] -and [string]$item.host_head) { [string]$item.host_head } else { [string]$item.base_sha }
        $expectedState = [pscustomobject]@{ Head = $hostHead; Ref = "refs/heads/$([string]$item.branch)"; Merge = ''; Operation = '' }
        $headChange = Resolve-QueueHeadChange -Work $wt -Expected $expectedState -IssueNumber $Issue -RunId $runId -Push -Rebuild
        if ($headChange.Changed -and -not $headChange.Ordinary) {
            $item.preserved_branch = [string]$headChange.Recovery
            $item.reason = "Unexpected git history: $($headChange.Why)"
            $item.updated_utc = [DateTime]::UtcNow.ToString('o')
            Save-BatchManifest -Manifest $manifest
            Out-BatchJson ([ordered]@{ status = 'history-refused'; batch_id = $BatchId; issue = $Issue; recovery = [string]$headChange.Recovery; reason = [string]$headChange.Why
                    hint = "nothing was published; everything is kept on $($headChange.Recovery). Park the issue as blocked (park -State blocked) for the owner." })
            exit 0
        }
        $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('add', '-A')
        $hasStaged = (Invoke-QueueGit -RepoRoot $wt -Arguments @('diff', '--cached', '--quiet')).ExitCode -ne 0
        if ($hasStaged) {
            Assert-QueueStagedWhitespace -RepoRoot $wt
            Assert-QueueStagedLfsPointers -RepoRoot $wt
            $titleLine = if ($text.CommitTitle) { $text.CommitTitle } else { "Implement #$Issue" }
            $msgLines = @($titleLine, '')
            foreach ($d in @($text.CommitDescription)) {
                if (-not [string]::IsNullOrWhiteSpace($d)) { $msgLines += "- $($d.Trim())" }
            }
            $msgLines += @('', "Refs #$Issue", "Queued-by: $($script:QueueMarkerPrefix)-agy-batch ($BatchId / $runId)")
            $msgFile = Join-Path $batchRoot "commit-$Issue-$runId.txt"
            [IO.File]::WriteAllText($msgFile, ($msgLines -join "`n"), [Text.UTF8Encoding]::new($false))
            try {
                $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('commit', '--no-verify', '-q', '-F', $msgFile)
            }
            finally { Remove-Item -LiteralPath $msgFile -ErrorAction SilentlyContinue }
        }
        elseif ((Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('rev-parse', 'HEAD')).Trim() -eq [string]$item.base_sha) {
            throw "Issue #$Issue has no committed or staged changes to publish."
        }

        $localHead = (Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('rev-parse', 'HEAD')).Trim()
        # A later publish of this item (after missing evidence or a failed publication) starts from this host-owned HEAD.
        $item | Add-Member -NotePropertyName 'host_head' -NotePropertyValue $localHead -Force
        Save-BatchManifest -Manifest $manifest
        # an experiment goes only to its own explicit branch, and only with its evidence committed.
        if (Test-QueueRequiresHumanValidation -Body ([string]$issueObj.body)) {
            $targetProblem = Get-QueueExperimentTargetProblem -Body ([string]$issueObj.body) -Config $config
            if (-not $targetProblem -and $target -cne (Get-MetadataValue -Body ([string]$issueObj.body) -Name 'target_branch')) { $targetProblem = "the batch item targets '$target', not the experiment's target_branch" }
            if ($targetProblem) { throw "Issue #$Issue is an experiment and cannot be published: $targetProblem." }
            $evidence = Get-QueueVisualEvidence -RepoRoot $wt -Sha $localHead -IssueNumber $Issue
            if (-not $evidence.Ok) {
                Out-BatchJson ([ordered]@{ status = 'evidence-missing'; batch_id = $BatchId; issue = $Issue; problems = @($evidence.Problems)
                        hint = 'commit actual before/after screenshots and docs/visual-experiments/<slug>/evidence.json (README.md, "Visual experiments"), then publish again' })
                exit 0
            }
        }
        $issueBody = [string]$issueObj.body
        $runTests = Test-QueueFlag -Body $issueBody -Name 'run_tests' -Default $false
        $runCheckGates = Test-QueueShouldRunCheckGates -Config $config -Body $issueBody -TargetBranch $target -RunTests $runTests
        $verifyBlock = {
            param([string]$UpstreamSha, [string]$CandidateSha)
            if (Test-QueueCandidateNeedsGates -RepoRoot $wt -Upstream $UpstreamSha -Head $CandidateSha) {
                $g = Invoke-BatchGatesForDir -Publication -Dir $wt -BaseSha $UpstreamSha -Head 'HEAD' -RunId $runId -IssueNumber $Issue -Where "agy-merge-$BatchId" -SkipCheckGates:(-not $runCheckGates)
                # Typed, so a source failure and a machine failure stay distinct (README.md, "Gate classes at publication").
                if (-not $g.Passed) { throw (New-QueuePublicationGateError -Gate $g.GateName -Outcome $g.Outcome -Upstream $UpstreamSha -Candidate $CandidateSha) }
            }
            elseif ($runCheckGates) {
                # A fast-forward of the task's commits: the project's checks still judge it against the upstream (Base..HEAD).
                $g = Invoke-BatchGatesForDir -Publication -Dir $wt -BaseSha $UpstreamSha -Head 'HEAD' -RunId $runId -IssueNumber $Issue -Where "agy-check-$BatchId" -OnlyChecks
                if (-not $g.Passed) { throw (New-QueuePublicationGateError -Gate $g.GateName -Outcome $g.Outcome -Upstream $UpstreamSha -Candidate $CandidateSha) }
            }
        }
        # the map-proof artifact is regenerated by this host step (not by the worker) on the candidate
        # merged with the current target, when its proof inputs changed, and committed before verification.
        $mapSettings = Get-QueueHostArtifactSettings -Config $config
        $prepareBlock = {
            param([string]$UpstreamSha, $Settled)
            $need = Test-QueueHostArtifactNeeded -Config $config -ChangedPaths @(Get-QueueChangedPaths -RepoRoot $wt -Base $UpstreamSha -Head 'HEAD') -Request (Get-QueueHostArtifactRequest -Body ([string]$issueObj.body))
            if (-not $need.Needed -and @($Settled).Count -eq 0) { return }
            foreach ($modulePath in @(Get-QueueModulePaths -Profile 'process')) { . $modulePath }
            $o = Invoke-QueueHostArtifact -RepoRoot $wt -Config $config -StateRoot $runRoot -LogDir (Join-Path $batchRoot "map-proof-$Issue-$runId") -RunId $runId -IssueNumber $Issue
            if (-not $o.Passed) { throw (New-QueuePublicationGateError -Gate 'Map proof' -Outcome $o -Upstream $UpstreamSha -Candidate (Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('rev-parse', 'HEAD'))) }
            if (-not (Test-QueueWorkingTreeClean -RepoRoot $wt)) {
                $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('add', '--', [string]$mapSettings.Artifact)
                $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('commit', '--no-verify', '-q', '-m', "Regenerate the map proof for #$Issue`n`nRefs #$Issue")
            }
        }
        $pub = Publish-QueueBranch -RepoRoot $wt -Branch $target -RecoveryBranch "agent-recovery/$Issue/$runId" -Verify $verifyBlock -VerifiedSha $localHead -AlwaysVerify:$runCheckGates `
            -WaitSeconds 120 `
            -Prepare $(if ([bool]$mapSettings.Enabled) { $prepareBlock }) -GeneratedPaths @(@([string]$mapSettings.Artifact) | Where-Object { $_ }) `
            -SecurityMaintenance (Test-QueueSecurityMaintenance -Issue $issueObj -TrustedLogins @(Get-QueueTrustedLogins -Repository $Repository -Config $config))
        if (-not $pub.Ok) {
            $statusName = if ($pub.Conflict) { 'conflict' } elseif ($pub.GateFailure) { 'gate-failed' } else { 'publish-failed' }
            # Publication may have left its own merge or map-proof commit in place: that HEAD is the host's too.
            $item | Add-Member -NotePropertyName 'host_head' -NotePropertyValue ((Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('rev-parse', 'HEAD')).Trim()) -Force
            $item.preserved_branch = [string]$pub.Recovery
            $item.reason = [string]$pub.Reason
            $item.updated_utc = [DateTime]::UtcNow.ToString('o')
            Save-BatchManifest -Manifest $manifest
            Out-BatchJson ([ordered]@{
                status = $statusName; batch_id = $BatchId; issue = $Issue; recovery = [string]$pub.Recovery; reason = [string]$pub.Reason
            })
            exit 0
        }

        $sha = [string]$pub.Sha
        $shortSha = if ($sha.Length -ge 7) { $sha.Substring(0, 7) } else { $sha }
        $summaryText = if ($text.Summary) { $text.Summary } else { "Implemented in Antigravity user-selected batch ``$BatchId``." }
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine("Completed by Antigravity user-selected batch (``$BatchId``), commit ``$shortSha`` on ``$target``.")
        [void]$sb.AppendLine()
        [void]$sb.AppendLine($summaryText)
        if (@($item.gate_lines).Count -gt 0) {
            [void]$sb.AppendLine()
            [void]$sb.AppendLine('**Gates**')
            foreach ($gl in @($item.gate_lines)) { [void]$sb.AppendLine("- $gl") }
        }
        if ($item.PSObject.Properties['verified'] -and @($item.verified).Count -gt 0) {
            [void]$sb.AppendLine()
            [void]$sb.AppendLine('**Host validation verbs**')
            foreach ($vl in @($item.verified)) { [void]$sb.AppendLine("- $vl") }
        }
        if (@($text.ValidationRun).Count -gt 0) {
            [void]$sb.AppendLine()
            [void]$sb.AppendLine('**Validation**')
            foreach ($vr in @($text.ValidationRun)) { if (-not [string]::IsNullOrWhiteSpace($vr)) { [void]$sb.AppendLine("- $($vr.Trim())") } }
        }
        if (@($text.Assumptions).Count -gt 0) {
            [void]$sb.AppendLine()
            [void]$sb.AppendLine('**Assumptions**')
            foreach ($am in @($text.Assumptions)) { [void]$sb.AppendLine("- $am") }
        }
        if (@($text.Limitations).Count -gt 0) {
            [void]$sb.AppendLine()
            [void]$sb.AppendLine('**Limitations**')
            foreach ($lm in @($text.Limitations)) { if (-not [string]::IsNullOrWhiteSpace($lm)) { [void]$sb.AppendLine("- $($lm.Trim())") } }
        }
        # The shared completion policy (AgentQueue.Completion.ps1): close, or leave an experiment open
        # for the owner with its screenshots; the marker keeps a repeated publish to one comment.
        $completed = Complete-QueueTaskIssue -Repository $Repository -Number $Issue -Marker "<!-- $($script:QueueMarkerPrefix)-agy-published run=$runId commit=$sha -->" `
            -Report $sb.ToString().TrimEnd() -RunId $runId -Sha $sha -Target $target -RepoRoot $wt -Config $config
        if ($completed.Outcome -eq 'done') { Set-BatchIssueState -Number $Issue -Label 'agent:done' }

        $item.status = 'published'
        $item.published_sha = $sha
        $item.reason = ''
        $item.updated_utc = [DateTime]::UtcNow.ToString('o')
        Save-BatchManifest -Manifest $manifest

        $clean = Remove-BatchWorktreeSafe -Worktree $wt -Branch ([string]$item.branch) -Target $target -ScratchDir ([string]$item.scratch)
        Out-BatchJson ([ordered]@{
            status = 'published'; batch_id = $BatchId; issue = $Issue; commit = $sha; completion = [string]$completed.Outcome
            worktree_removed = $clean.worktree_removed; branch_deleted = $clean.branch_deleted; detail = $clean.detail
        })
    }

    'park' {
        if (-not $BatchId) { throw 'park requires -BatchId.' }
        if ($Issue -le 0) { throw 'park requires -Issue <number>.' }
        if (-not $State) { throw 'park requires -State ready|blocked|source-failed|infra-blocked.' }
        $manifest = Read-BatchManifest -Id $BatchId
        $item = Get-BatchItem -Manifest $manifest -Number $Issue
        $runId = if ($item.run_id) { [string]$item.run_id } else { 'agy-' + (New-QueueRunId) }
        if ([string]$item.status -eq 'parked' -and [string]$item.parked_state -eq $State) {
            Out-BatchJson ([ordered]@{
                status = 'already-parked'; batch_id = $BatchId; issue = $Issue; state = $State
                preserved_branch = [string]$item.preserved_branch
            })
            exit 0
        }
        $wt = [string]$item.worktree
        $target = [string]$item.target_branch
        if (-not $target) {
            try { $target = Get-BatchTargetBranch -Body ([string](Get-QueueIssue -Repository $Repository -Number $Issue).body) } catch { $target = 'main' }
        }
        $kept = [string]$item.preserved_branch
        if ($wt -and (Test-Path -LiteralPath $wt)) {
            $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('add', '-A')
            if ((Invoke-QueueGit -RepoRoot $wt -Arguments @('diff', '--cached', '--quiet')).ExitCode -ne 0) {
                $null = Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('commit', '--no-verify', '-q', '-m', "WIP #$Issue preserved by Antigravity batch ($BatchId)")
            }
            $ahead = (Invoke-QueueGit -RepoRoot $wt -Arguments @('rev-list', '--count', "origin/$target..HEAD"))
            if ($ahead.ExitCode -eq 0 -and ([string]$ahead.Output).Trim() -ne '0') {
                $headSha = (Invoke-QueueGitChecked -RepoRoot $wt -Arguments @('rev-parse', 'HEAD')).Trim()
                $candidate = Get-QueueFreeBranchName -RepoRoot $wt -Name "agent-recovery/$Issue/$runId" -SameAs $headSha
                $push = Invoke-QueueGit -RepoRoot $wt -Arguments @('push', '-q', 'origin', "HEAD:refs/heads/$candidate")
                if ($push.ExitCode -eq 0) { $kept = $candidate }
            }
        }
        $workerResult = $null
        if (-not $Reason -and $wt -and (Test-Path -LiteralPath $wt)) {
            try { $workerResult = Read-AgyWorkerResult -Worktree $wt } catch { Write-Warning $_.Exception.Message }
        }
        $resultReason = ([string](Get-AgyResultField $workerResult 'blocking_reason')).Trim()
        $note = if ($Reason) { $Reason.Trim() } elseif ($resultReason) { $resultReason } else { "Parked as agent:$State by Antigravity batch ``$BatchId``." }
        $lines = @("<!-- $($script:QueueMarkerPrefix)-agy-parked run=$runId state=$State -->")
        if ($kept) { $lines += "<!-- $($script:QueueMarkerPrefix)-preserved branch=$kept -->" }
        $lines += "**Handed back as ``agent:$State`` by Antigravity user-selected batch (``$BatchId``).**"
        $lines += ''
        $lines += $note
        if ($kept) {
            $lines += ''
            $lines += "Partial work is preserved on ``$kept`` and will be restored on the next claim."
        }
        Add-QueueIssueComment -Repository $Repository -Number $Issue -Body ($lines -join "`n")
        Set-BatchIssueState -Number $Issue -Label "agent:$State"

        $item.status = 'parked'
        $item.parked_state = $State
        $item.preserved_branch = $kept
        $item.reason = $note
        $item.updated_utc = [DateTime]::UtcNow.ToString('o')
        Save-BatchManifest -Manifest $manifest

        $clean = Remove-BatchWorktreeSafe -Worktree $wt -Branch ([string]$item.branch) -Target $target -ScratchDir ([string]$item.scratch)
        Out-BatchJson ([ordered]@{
            status = 'parked'; batch_id = $BatchId; issue = $Issue; state = $State
            preserved_branch = $kept; worktree_removed = $clean.worktree_removed; detail = $clean.detail
        })
    }

    'cleanup' {
        if (-not $BatchId) { throw 'cleanup requires -BatchId.' }
        if ($Issue -le 0) { throw 'cleanup requires -Issue <number>.' }
        $manifest = Read-BatchManifest -Id $BatchId
        $item = Get-BatchItem -Manifest $manifest -Number $Issue
        $clean = Remove-BatchWorktreeSafe -Worktree ([string]$item.worktree) -Branch ([string]$item.branch) -Target ([string]$item.target_branch) -ScratchDir ([string]$item.scratch)
        Out-BatchJson ([ordered]@{
            batch_id = $BatchId; issue = $Issue; worktree_removed = $clean.worktree_removed
            branch_deleted = $clean.branch_deleted; scratch_removed = $clean.scratch_removed
            links_unlinked = $clean.links_unlinked; detail = $clean.detail
        })
    }

    'summary' {
        if (-not $BatchId) { throw 'summary requires -BatchId.' }
        $manifest = Read-BatchManifest -Id $BatchId
        $counts = [ordered]@{ published = 0; skipped = 0; parked = 0; claimed = 0; pending = 0 }
        foreach ($it in @($manifest.items)) {
            $st = [string]$it.status
            if ($counts.Contains($st)) { $counts[$st]++ }
        }
        Out-BatchJson ([ordered]@{
            batch_id = [string]$manifest.batch_id; frozen_issues = @($manifest.frozen_issues)
            counts = $counts
            items = @($manifest.items | ForEach-Object {
                [ordered]@{
                    issue = [int]$_.issue; status = [string]$_.status; reason = [string]$_.reason
                    commit = [string]$_.published_sha; preserved_branch = [string]$_.preserved_branch
                    parked_state = [string]$_.parked_state
                }
            })
        })
    }
}
}
finally { Restore-QueueGitHubAuth }
