param([string]$QueueDir, [Parameter(Mandatory)][string]$Scratch)

# Offline checks of human-validation experiments: requires_human_test_after metadata, admission,
# the evidence manifest, the one completion policy, and a stub task published to its own experiment
# branch through the real Invoke-QueueTask and Publish-QueueBranch against a bare remote. Fake GitHub,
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
$exp = { param([string]$Target = 'experiment/stub', [string]$Schema = '2', [string]$Extra = '', [int]$Priority = 5)
    "``````yaml`nqueue_schema: $Schema`npriority: $Priority`ndifficulty: low`nagent: any`nrun_tests: false`nrequires_human_test_after: true`ntarget_branch: ""$Target""`n$Extra``````n" }
$plain = { param([int]$Priority = 5) "``````yaml`nqueue_schema: 1`npriority: $Priority`ndifficulty: low`nrun_tests: false`ntarget_branch: main`n``````n" }
$cfg = @{ TitlePrefix = '[agent-task]'; TrustedAuthors = @(); DefaultBranch = '' }
$git = { param([string]$Dir, [string[]]$A) Invoke-QueueGitChecked -RepoRoot $Dir -Arguments $A }
$comments = { param([int]$N, [string]$Pattern) @(@((Get-QueueIssue -Repository 'owner/repo' -Number $N).comments) | Where-Object { [string]$_.body -match $Pattern }) }

try {
    Write-Host 'Human-validation experiments'
    # ---- Metadata and admission ----
    Assert-That ((Test-QueueRequiresHumanValidation -Body (& $exp)) -and -not (Test-QueueRequiresHumanValidation -Body (& $plain)) -and
        -not (Test-QueueRequiresHumanValidation -Body "requires_human_test_after: yes") -and -not (Test-QueueRequiresHumanValidation -Body "requires_human_test_after: false")) 'only an explicit requires_human_test_after: true marks an experiment'
    $tp = { param([string]$Target, $Config = $cfg, [string]$Start = '') Get-QueueExperimentTargetProblem -Body (& $exp $Target) -Config $Config -StartBranch $Start }
    Assert-That ((& $tp '') -and (& $tp 'main') -and (& $tp 'Master') -and (& $tp 'trunk' @{ DefaultBranch = 'trunk' }) -and (& $tp 'agent-recovery/5/x') -and
        (& $tp 'queue/issue-5') -and (& $tp 'exp/x' $cfg 'exp/x') -and (& $tp 'exp/../main') -and -not (& $tp 'experiment/variant-b')) 'an experiment needs its own explicit branch: empty, main, master, DefaultBranch, the watcher''s branch and queue namespaces are refused'
    Assert-That ((Get-QueueAdmissionProblem -Body (& $exp 'experiment/x' '1') -Config $cfg) -match 'queue_schema: 2' -and
        -not (Get-QueueAdmissionProblem -Body (& $exp) -Config $cfg) -and -not (Get-QueueAdmissionProblem -Body (& $plain) -Config $cfg) -and
        (Get-QueueAdmissionProblem -Body (& $exp 'experiment/x' '3') -Config $cfg) -and
        (Get-QueueAdmissionProblem -Body (& $plain) -Labels @('agent:ready', 'agent:needs-human-validation') -Config $cfg) -match 'never claims') 'admission: an experiment needs schema 2 (older watchers refuse it), and the human-validation label is never claimable'

    New-QueueFakeIssue -Number 501 -Title '[agent-task] good experiment' -Body (& $exp 'experiment/stub' '2' '' 9)
    New-QueueFakeIssue -Number 502 -Title '[agent-task] validated, ready by mistake' -Body (& $exp 'experiment/stub' '2' '' 1) -Labels @('agent:ready', 'agent:needs-human-validation')
    New-QueueFakeIssue -Number 503 -Title '[agent-task] schema 1 experiment' -Body (& $exp 'experiment/stub' '1' '' 1)
    New-QueueFakeIssue -Number 504 -Title '[agent-task] experiment on main' -Body (& $exp 'main' '2' '' 1)
    $next = Get-NextQueueIssue -Repository 'owner/repo' -Config $cfg -IsClosed { param($n) $true } 3>$null
    $rows = @(Get-QueueReadyRows -Repository 'owner/repo' -Config $cfg)
    $picks = @(Select-QueueSlotPicks -Rows $rows -Count 5)
    $diag = @(Get-QueueReadyDiagnosis -Rows $rows)
    Assert-That ($null -ne $next -and $next.Number -eq 501 -and $picks.Count -eq 1 -and $picks[0].n -eq 501 -and @($rows | Where-Object { $_.n -eq 502 }).Count -eq 0 -and
        (@($diag | Where-Object { $_.n -eq 504 })[0].why -join ' ') -match 'not claimable') 'the watcher and the parallel host pick only the valid experiment; a validated one is not listed and an unsafe one says why'
    foreach ($n in 501..504) { Update-QueueFakeIssue -Number $n -Action { param($i) $i.state = 'CLOSED' } }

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
        param([string]$Slug, [int]$Issue, $Manifest, [hashtable]$Files = @{})
        $dir = Join-Path $co "docs\visual-experiments\$Slug"
        $null = New-Item -ItemType Directory -Force -Path $dir
        foreach ($k in $Files.Keys) { [IO.File]::WriteAllBytes((Join-Path $dir $k), [byte[]]$Files[$k]) }
        if ($null -ne $Manifest) { [IO.File]::WriteAllText((Join-Path $dir 'evidence.json'), $(if ($Manifest -is [string]) { $Manifest } else { $Manifest | ConvertTo-Json -Depth 6 }), $utf8) }
    }
    $manifest = { param([int]$Issue, [string]$Slug, [string]$Before = 'before.png', [string]$After = 'after.png', $Capture = @{ route = 'node tools/capture.mjs'; viewport = '1280x720'; language = 'en' })
        [ordered]@{ schema = 1; issue = $Issue; summary = "Sample | <b>bold</b> [x](y)"; capture = $Capture
            pairs = @([ordered]@{ caption = 'Main view, start camera'; before = $(if ($Before -like 'docs/*' -or $Before -like '*..*') { $Before } else { "docs/visual-experiments/$Slug/$Before" }); after = "docs/visual-experiments/$Slug/$After" })
            sheets = @([ordered]@{ caption = 'Every area'; path = "docs/visual-experiments/$Slug/sheet.png" }) } }
    $pngs = @{ 'before.png' = $png1; 'after.png' = $png2; 'sheet.png' = $png1 }
    & $put 'good' 601 (& $manifest 601 'good') $pngs
    & $put 'unverified' 607 (& $manifest 607 'unverified') $pngs
    & $put 'traversal' 602 (& $manifest 602 'traversal' 'docs/visual-experiments/traversal/../good/before.png') $pngs
    & $put 'missing' 603 (& $manifest 603 'missing' 'nothere.png') $pngs
    & $put 'fakepng' 604 (& $manifest 604 'fakepng') @{ 'before.png' = [Text.Encoding]::ASCII.GetBytes("version https://git-lfs.github.com/spec/v1`n"); 'after.png' = $png2; 'sheet.png' = $png1 }
    & $put 'outside' 605 (& $manifest 605 'outside' 'docs/visual-experiments/good/before.png') $pngs
    & $put 'nocapture' 606 (& $manifest 606 'nocapture' 'before.png' 'after.png' $null) $pngs
    & $put 'same' 608 (& $manifest 608 'same' 'before.png' 'before.png') $pngs
    & $put 'broken' 609 '{ "schema": 1, "issue": 609, ' @{}
    $null = & $git $co @('add', '-A')
    $null = & $git $co @('commit', '-q', '-m', 'evidence fixtures')
    $sha = & $git $co @('rev-parse', 'HEAD')
    $null = & $git $co @('push', '-q', 'origin', 'experiment/stub')
    $ev = { param([int]$N) Get-QueueVisualEvidence -RepoRoot $co -Sha $sha -IssueNumber $N }
    $good = & $ev 601
    Assert-That ($good.Ok -and @($good.Pairs).Count -eq 1 -and @($good.Sheets).Count -eq 1 -and @($good.Capture).Count -eq 3 -and $good.ManifestPath -eq 'docs/visual-experiments/good/evidence.json') "a manifest with real PNGs in its own folder of the commit is valid ($((@($good.Problems)) -join '; '))"
    $bad = @{ 602 = "must be a plain repository-relative path"; 603 = 'is not in commit'; 604 = 'Git LFS pointer'; 605 = 'must be inside docs/visual-experiments/outside/'
        606 = 'needs a "capture" object'; 608 = 'same image for before and after'; 609 = 'is not valid JSON'; 610 = 'no evidence manifest for #610' }
    $wrong = @()
    foreach ($k in $bad.Keys) { $r = & $ev $k; if ($r.Ok -or (@($r.Problems) -join ' ') -notlike "*$($bad[$k])*") { $wrong += "#${k}: $((@($r.Problems)) -join '; ')" } }
    Assert-That ($wrong.Count -eq 0) "invalid evidence is refused with the precise problem: traversal, missing file, an LFS pointer posing as PNG, another folder, no capture settings, the same image twice, broken JSON, no manifest$(if ($wrong.Count) { ': ' + ($wrong -join ' | ') })"
    Assert-That (-not (Get-QueueVisualEvidence -RepoRoot $co -Sha ('0' * 40) -IssueNumber 601).Ok -and -not (Get-QueueVisualEvidence -RepoRoot $co -Sha '' -IssueNumber 601).Ok) 'evidence is only ever read from a real commit'
    $section = Format-QueueEvidenceSection -Evidence $good -Repository 'owner/repo' -Sha $sha -Branch 'experiment/stub'
    $raw = "https://github.com/owner/repo/blob/$sha/docs/visual-experiments/good/before.png?raw=true"
    Assert-That ($section.Contains("![Before: Main view, start camera]($raw)") -and $section.Contains("[before]($raw)") -and $section -notmatch '<b>' -and $section.Contains('Sample \| \<b\>bold\<') -and
        $section.Contains("![Every area](https://github.com/owner/repo/blob/$sha/docs/visual-experiments/good/sheet.png?raw=true)")) 'images are embedded inline from the commit-pinned address, with direct links, and captions cannot inject Markdown or HTML'

    # ---- The completion policy ----
    $report = Format-QueueReport -Result ([pscustomobject]@{ summary = 'did it'; validation_run = @(); design_decisions = @(); deviations = @(); limitations = @(); findings = @(); human_test_recommended = $true })
    New-QueueFakeIssue -Number 700 -Title '[agent-task] ordinary' -Body (& $plain) -Labels @('agent:running', 'area:core')
    $o = Complete-QueueTaskIssue -Repository 'owner/repo' -Number 700 -Marker '<!-- agent-queue-done run=r700 -->' -Report $report -RunId 'r700' -Sha $mainBefore -Target 'main' -RepoRoot $co -Config $cfg
    $i700 = Get-QueueIssue -Repository 'owner/repo' -Number 700
    Assert-That ($o.Outcome -eq 'done' -and $i700.state -eq 'CLOSED' -and (Get-LabelNames -Issue $i700) -contains 'agent:done' -and (Get-LabelNames -Issue $i700) -contains 'area:core' -and
        $report.Contains('recommends a human play-through')) 'an ordinary task still closes with agent:done; the advisory human_test_recommended changes nothing'

    New-QueueFakeIssue -Number 601 -Title '[agent-task] experiment' -Body (& $exp) -Labels @('agent:running', 'agent:ready', 'area:core')
    $done601 = { Complete-QueueTaskIssue -Repository 'owner/repo' -Number 601 -Marker '<!-- agent-queue-done run=r601 -->' -Report $report -RunId 'r601' -Sha $sha -Target 'experiment/stub' -RepoRoot $co -Config $cfg }
    $v = & $done601
    $v2 = & $done601
    $i601 = Get-QueueIssue -Repository 'owner/repo' -Number 601
    $l601 = @(Get-LabelNames -Issue $i601)
    $c601 = @(& $comments 601 'agent-queue-done run=r601')
    Assert-That ($v.Outcome -eq 'validation' -and $v2.Outcome -eq 'validation' -and $i601.state -eq 'OPEN' -and $l601 -contains 'agent:needs-human-validation' -and $l601 -contains 'area:core' -and
        $l601 -notcontains 'agent:running' -and $l601 -notcontains 'agent:ready' -and $l601 -notcontains 'agent:done' -and $c601.Count -eq 1 -and
        ([string]$c601[0].body).Contains("![Before: Main view, start camera]($raw)") -and ([string]$c601[0].body) -match "human-validation run=r601 sha=$sha branch=experiment/stub") 'a flagged completion stays open, labelled for the owner with its images from the published commit, other labels kept; a repeat posts nothing twice'

    $null = New-Item -ItemType File -Path (Join-Path $fakeRoot 'render-unverified')
    New-QueueFakeIssue -Number 607 -Title '[agent-task] experiment, rendering unverified' -Body (& $exp) -Labels @('agent:running')
    $u = Complete-QueueTaskIssue -Repository 'owner/repo' -Number 607 -Marker '<!-- agent-queue-done run=r607 -->' -Report $report -RunId 'r607' -Sha $sha -Target 'experiment/stub' -RepoRoot $co -Config $cfg
    Remove-Item -LiteralPath (Join-Path $fakeRoot 'render-unverified')
    $c607 = [string](@(& $comments 607 'agent-queue-done run=r607')[0].body)
    Assert-That ($u.Outcome -eq 'validation' -and $c607 -notmatch '!\[' -and $c607.Contains('Inline images are not shown') -and $c607.Contains('[before](https://github.com/owner/repo/blob/' + $sha)) 'when GitHub rendering cannot be verified the comment says so and keeps the direct links'

    New-QueueFakeIssue -Number 604 -Title '[agent-task] experiment, bad evidence' -Body (& $exp) -Labels @('agent:running')
    $b = Complete-QueueTaskIssue -Repository 'owner/repo' -Number 604 -Marker '<!-- agent-queue-done run=r604 -->' -Report $report -RunId 'r604' -Sha $sha -Target 'experiment/stub' -RepoRoot $co -Config $cfg
    New-QueueFakeIssue -Number 611 -Title '[agent-task] experiment, unpublished' -Body (& $exp) -Labels @('agent:running')
    $np = Complete-QueueTaskIssue -Repository 'owner/repo' -Number 611 -Marker '<!-- agent-queue-done run=r611 -->' -Report $report -RunId 'r611' -Sha $sha -Target 'experiment/stub' -RepoRoot $co -Config $cfg -Unpublished
    New-QueueFakeIssue -Number 612 -Title '[agent-task] experiment, wrong branch' -Body (& $exp) -Labels @('agent:running')
    $wb = Complete-QueueTaskIssue -Repository 'owner/repo' -Number 612 -Marker '<!-- agent-queue-done run=r612 -->' -Report $report -RunId 'r612' -Sha $sha -Target 'main' -RepoRoot $co -Config $cfg
    $blockedOk = $true
    foreach ($n in 604, 611, 612) {
        $i = Get-QueueIssue -Repository 'owner/repo' -Number $n
        $l = @(Get-LabelNames -Issue $i)
        if ($i.state -ne 'OPEN' -or $l -notcontains 'agent:blocked' -or $l -contains 'agent:needs-human-validation' -or $l -contains 'agent:done' -or
            @(& $comments $n 'agent-queue-done run=').Count -ne 0 -or @(& $comments $n 'Not ready for owner validation').Count -ne 1) { $blockedOk = $false }
    }
    Assert-That ($blockedOk -and $b.Outcome -eq 'blocked' -and $b.Reason -match 'Git LFS pointer' -and $np.Outcome -eq 'blocked' -and $wb.Outcome -eq 'blocked') 'missing evidence, an unpublished run or the wrong branch fail closed: agent:blocked, open, never marked done or ready for review'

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
        $run = { param([int]$N, [string]$Id, [int]$Rounds = 0) Invoke-QueueTask -RepoRoot $co -Repository 'owner/repo' -Config $hostCfg -IssueNumber $N -Worktree -StateRoot $state -AccountPin 'codex:test' -MaxFixRounds $Rounds -RunId $Id -StartBranch 'main' }
        New-QueueFakeIssue -Number 801 -Title '[agent-task] stub experiment' -Body ((& $exp) + "`nSTUB_EVIDENCE: good")
        $first = & $run 801 '20261204-120000-801aaa'
        # Even with agent:ready put back by mistake, a validated experiment is never claimed again.
        Set-QueueIssueLabels -Repository 'owner/repo' -Number 801 -Add @('agent:ready')
        $claimsBefore = @(& $comments 801 'agent-queue-claim run=').Count
        $again = & $run 801 '20261204-120100-801bbb'
        New-QueueFakeIssue -Number 802 -Title '[agent-task] stub experiment without evidence' -Body (& $exp)
        $tipBefore = (Invoke-QueueGitChecked -RepoRoot $co -Arguments @('ls-remote', 'origin', 'refs/heads/experiment/stub')).Split("`t")[0]
        $missing = & $run 802 '20261204-120200-802aaa'
        $tipAfter = (Invoke-QueueGitChecked -RepoRoot $co -Arguments @('ls-remote', 'origin', 'refs/heads/experiment/stub')).Split("`t")[0]
        [pscustomobject]@{ First = $first; Again = $again; ClaimsBefore = $claimsBefore; Missing = $missing; TipBefore = $tipBefore; TipAfter = $tipAfter }
    }
    $i801 = Get-QueueIssue -Repository 'owner/repo' -Number 801
    $published = (& $git $co @('ls-remote', 'origin', 'refs/heads/experiment/stub')).Split("`t")[0]
    $done801 = [string](@(& $comments 801 'agent-queue-done run=20261204-120000-801aaa') | Select-Object -First 1).body
    $mainAfter = (& $git $co @('ls-remote', 'origin', 'refs/heads/main')).Split("`t")[0]
    Assert-That ($flow.First.Outcome -eq 'done' -and [bool]$flow.First.Validation -and $i801.state -eq 'OPEN' -and (Get-LabelNames -Issue $i801) -contains 'agent:needs-human-validation' -and
        $done801.Contains("https://github.com/owner/repo/blob/$published/docs/visual-experiments/stub-801/before.png?raw=true") -and $done801.Contains('![Before: The stub view]') -and
        $mainAfter -eq $mainBefore) "a stub experiment publishes to its own branch only, and the comment embeds the images of that published commit ($($flow.First.Reason))"
    Assert-That ($flow.Again.Outcome -eq 'wait' -and @(& $comments 801 'agent-queue-claim run=').Count -eq $flow.ClaimsBefore -and $flow.Again.Reason -match 'not claimable') 'a validation-pending experiment is not claimed again, even with agent:ready present'
    $l802 = @(Get-LabelNames -Issue (Get-QueueIssue -Repository 'owner/repo' -Number 802))
    Assert-That ($flow.Missing.Outcome -eq 'blocked' -and $l802 -contains 'agent:source-failed' -and $l802 -notcontains 'agent:needs-human-validation' -and $flow.TipAfter -eq $flow.TipBefore -and
        @(& $comments 802 'agent-queue-preserved branch=agent-recovery/802/').Count -eq 1 -and @(& $comments 802 'Visual evidence check failed').Count -eq 1) 'an experiment without evidence publishes nothing, keeps its commit on a recovery ref and is parked, never presented as ready'
}
finally {
    $env:AGENT_QUEUE_FAKE_GITHUB = $priorFake
    $env:AGENT_QUEUE_RUNNER = $priorRunner
    $env:AGENT_QUEUE_DISABLE_LIVE_REFINEMENT = $priorRefine
}
}
