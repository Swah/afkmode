param([string]$QueueDir, [Parameter(Mandatory)][string]$Scratch)

# Offline checks of human-validation experiments: the target branch, the evidence manifest, and a stub
# task published to its own experiment branch through the real Invoke-QueueTask and Publish-QueueBranch
# against a bare remote. Fake GitHub,
# no network, no model, no Godot. Part of Test-AgentQueue.ps1 (group 'validation'); it expects the
# queue modules and Assert-That from there.
# Dot-source it (the queue modules keep their state in $script: variables); the body runs in a scope of
# its own, so none of its variables reach the caller.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
& {
if (-not $QueueDir) { $QueueDir = Split-Path $PSScriptRoot -Parent }
$root = [IO.Path]::GetFullPath((Join-Path $Scratch 'human-validation'))
if (Test-Path -LiteralPath $root) { throw 'Use a fresh scratch directory for the human-validation fixtures.' }
$null = New-Item -ItemType Directory -Force -Path $root
$priorFake = $env:AGENT_QUEUE_FAKE_GITHUB
$priorRunner = $env:AGENT_QUEUE_RUNNER
$priorRefine = $env:AGENT_QUEUE_DISABLE_LIVE_REFINEMENT
$fakeRoot = Join-Path $root 'gh'
$env:AGENT_QUEUE_FAKE_GITHUB = $fakeRoot
$utf8 = [Text.UTF8Encoding]::new($false)
$png1 = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==')
$png2 = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==')
$exp = { param([string]$Target = 'experiment/stub')
    "``````yaml`nqueue_schema: 2`npriority: 5`ndifficulty: low`nagent: any`nrun_tests: false`nrequires_human_test_after: true`ntarget_branch: ""$Target""`n``````n" }
$cfg = @{ TitlePrefix = '[agent-task]'; TrustedAuthors = @(); DefaultBranch = '' }
$git = { param([string]$Dir, [string[]]$A) Invoke-QueueGitChecked -RepoRoot $Dir -Arguments $A }
$comments = { param([int]$N, [string]$Pattern) @(@((Get-QueueIssue -Repository 'owner/repo' -Number $N).comments) | Where-Object { [string]$_.body -match $Pattern }) }

try {
    Write-Host 'Human-validation experiments'
    # ---- An experiment never targets the default branch ----
    $tp = { param([string]$Target) Get-QueueExperimentTargetProblem -Body (& $exp $Target) -Config $cfg -StartBranch '' }
    Assert-That ((& $tp 'main') -and -not (& $tp 'experiment/variant-b')) 'an experiment needs its own branch, never main'

    # ---- Evidence manifest, read from a commit ----
    $remote = Join-Path $root 'remote.git'
    $null = & $git $root @('init', '-q', '--bare', $remote)
    $co = Join-Path $root 'co'
    $null = New-Item -ItemType Directory -Path $co
    foreach ($a in @(@('init', '-q', '-b', 'main'), @('config', 'user.name', 'Queue Test'), @('config', 'user.email', 'queue@example.invalid'),
            @('config', 'commit.gpgsign', 'false'), @('config', 'core.autocrlf', 'false'), @('remote', 'add', 'origin', $remote))) { $null = & $git $co $a }
    [IO.File]::WriteAllText((Join-Path $co '.gitignore'), ".agent-run/`n.agent-scratch/`n")
    [IO.File]::WriteAllText((Join-Path $co '.gitattributes'), "*.png binary`n*.jpg binary`n")
    $null = & $git $co @('add', '-A')
    $null = & $git $co @('commit', '-q', '-m', 'base')
    $null = & $git $co @('push', '-q', 'origin', 'main')
    $null = & $git $co @('checkout', '-q', '-b', 'experiment/stub')
    $null = & $git $co @('push', '-q', '-u', 'origin', 'experiment/stub')
    $mainBefore = & $git $co @('rev-parse', 'origin/main')
    $put = {
        param([int]$Issue, [string]$Slug, [string]$Before = "docs/visual-experiments/$Slug/before.png")
        $dir = Join-Path $co "docs\visual-experiments\$Slug"
        $null = New-Item -ItemType Directory -Force -Path $dir
        [IO.File]::WriteAllBytes((Join-Path $dir 'before.png'), $png1)
        [IO.File]::WriteAllBytes((Join-Path $dir 'after.png'), $png2)
        $manifest = [ordered]@{ schema = 1; issue = $Issue; summary = 'Sample'; capture = @{ route = 'node tools/capture.mjs'; viewport = '1280x720'; language = 'en' }
            pairs = @([ordered]@{ caption = 'Main view'; before = $Before; after = "docs/visual-experiments/$Slug/after.png" }) }
        [IO.File]::WriteAllText((Join-Path $dir 'evidence.json'), ($manifest | ConvertTo-Json -Depth 6), $utf8)
    }
    & $put 601 'good'
    & $put 602 'traversal' 'docs/visual-experiments/traversal/../good/before.png'
    & $put 605 'outside' 'docs/visual-experiments/good/before.png'
    $null = & $git $co @('add', '-A')
    $null = & $git $co @('commit', '-q', '-m', 'evidence fixtures')
    $sha = & $git $co @('rev-parse', 'HEAD')
    $null = & $git $co @('push', '-q', 'origin', 'experiment/stub')
    $ev = { param([int]$N) Get-QueueVisualEvidence -RepoRoot $co -Sha $sha -IssueNumber $N }
    $good = & $ev 601
    Assert-That ($good.Ok -and @($good.Pairs).Count -eq 1 -and $good.ManifestPath -eq 'docs/visual-experiments/good/evidence.json') "a manifest with real PNGs in its own folder of the commit is valid ($((@($good.Problems)) -join '; '))"
    $bad = @{ 602 = 'must be a plain repository-relative path'; 605 = 'must be inside docs/visual-experiments/outside/' }
    $wrong = @()
    foreach ($k in $bad.Keys) { $r = & $ev $k; if ($r.Ok -or (@($r.Problems) -join ' ') -notlike "*$($bad[$k])*") { $wrong += "#${k}: $((@($r.Problems)) -join '; ')" } }
    Assert-That ($wrong.Count -eq 0) "evidence outside the experiment's own folder is refused, also through a .. path$(if ($wrong.Count) { ': ' + ($wrong -join ' | ') })"

    # ---- A stub experiment through the real host and publication ----
    $env:AGENT_QUEUE_RUNNER = Join-Path $QueueDir 'tests\Stub-AgentRunner.ps1'
    $env:AGENT_QUEUE_DISABLE_LIVE_REFINEMENT = '1'
    $null = & $git $co @('reset', '-q', '--hard', 'HEAD~1')
    $null = & $git $co @('push', '-q', '-f', 'origin', 'experiment/stub')
    $hostCfg = @{
        TitlePrefix = '[agent-task]'; TrustedAuthors = @(); AutoOrder = @('codex'); CapacityCooldownMinutes = 1; DefaultBranch = ''
        Accounts = @(@{ Provider = 'codex'; Name = 'test'; Home = $root })
        Gates = @(@{ Name = 'Passed gate' })
        Models = @{ codex = @{ low = @{ Model = 'stub'; Effort = 'low' }; high = @{ Model = 'stub'; Effort = 'low' } } }
    }
    $flow = & {
        function Start-Sleep { }
        function Assert-QueueGitLfsReady { }
        function New-QueueTaskWorktree { param($RepoRoot, $IssueNumber, $Target) [pscustomobject]@{ Path = $RepoRoot; Branch = $Target } }
        function Remove-QueueTaskWorktree { }
        function Invoke-QueueProcessSweep { }
        function Set-QueueAgentAccountEnvironment { }
        function Remove-QueueObsoleteRecoveryBranches { }
        function Get-QueueInFlightAccounts { @{} }
        function Get-QueueAccountUsageWindows { $null }
        function Invoke-QueueGate { New-QueueGateOutcome -Name 'Passed gate' -Kind 'passed' }
        $state = Get-QueueRunRoot -RepoRoot $co
        $null = New-QueueFakeIssue -Number 801 -Title '[agent-task] stub experiment' -Body ((& $exp) + "`nSTUB_EVIDENCE: good")
        Invoke-QueueTask -RepoRoot $co -Repository 'owner/repo' -Config $hostCfg -IssueNumber 801 -Worktree -StateRoot $state -AccountPin 'codex:test' -MaxFixRounds 0 -RunId '20261204-120000-801aaa' -StartBranch 'main'
    }
    $i801 = Get-QueueIssue -Repository 'owner/repo' -Number 801
    $published = (& $git $co @('ls-remote', 'origin', 'refs/heads/experiment/stub')).Split("`t")[0]
    $done801 = [string](@(& $comments 801 'agent-queue-done run=20261204-120000-801aaa') | Select-Object -First 1).body
    $mainAfter = (& $git $co @('ls-remote', 'origin', 'refs/heads/main')).Split("`t")[0]
    Assert-That ($flow.Outcome -eq 'done' -and [bool]$flow.Validation -and $i801.state -eq 'OPEN' -and (Get-LabelNames -Issue $i801) -contains 'agent:needs-human-validation' -and
        $done801.Contains("https://github.com/owner/repo/blob/$published/docs/visual-experiments/stub-801/before.png?raw=true") -and $done801.Contains('![Before: The stub view]') -and
        $mainAfter -eq $mainBefore) "a stub experiment publishes to its own branch only, and the comment embeds the images of that published commit ($($flow.Reason))"
}
finally {
    $env:AGENT_QUEUE_FAKE_GITHUB = $priorFake
    $env:AGENT_QUEUE_RUNNER = $priorRunner
    $env:AGENT_QUEUE_DISABLE_LIVE_REFINEMENT = $priorRefine
}
}
