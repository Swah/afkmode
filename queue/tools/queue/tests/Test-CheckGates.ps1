param([string]$QueueDir, [Parameter(Mandatory)][string]$Scratch)

# Offline project-check gates run against a bare Git remote, a stub worker and a stub check runner.
# Called by Test-AgentQueue.ps1 (group 'gates'), which loads the queue modules and Assert-That.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
& {
if (-not $QueueDir) { $QueueDir = Split-Path $PSScriptRoot -Parent }
$root = [IO.Path]::GetFullPath((Join-Path $Scratch 'cg'))
if (Test-Path -LiteralPath $root) { throw 'Use a fresh scratch directory for the project-check fixtures.' }
$null = New-Item -ItemType Directory -Force -Path $root
$prior = @{}
foreach ($name in 'AGENT_QUEUE_FAKE_GITHUB', 'AGENT_QUEUE_RUNNER', 'AGENT_QUEUE_DISABLE_LIVE_REFINEMENT', 'AFKMODE_STUB_STATE', 'AFKMODE_STUB_MODE', 'AFKMODE_STUB_VERSION', 'AFKMODE_STUB_CONFIG') { $prior[$name] = [Environment]::GetEnvironmentVariable($name) }
$git = { param([string]$Dir, [string[]]$A) Invoke-QueueGitChecked -RepoRoot $Dir -Arguments $A }

try {
    Write-Host 'Project checks as gates'
    # ---- Fixtures: the stub afkmode, a bare remote and a checkout whose base already holds one old finding ----
    $stubDir = Join-Path $root 'stub'
    $stubState = Join-Path $root 'stubstate'
    $null = New-Item -ItemType Directory -Force -Path $stubDir, $stubState
    Copy-Item -LiteralPath (Join-Path $QueueDir 'tests\Stub-Afkmode.ps1') -Destination (Join-Path $stubDir 'afkmode.ps1')
    $stub = Join-Path $stubDir 'afkmode.ps1'
    $env:AFKMODE_STUB_STATE = $stubState
    $env:AFKMODE_STUB_MODE = $null
    $env:AFKMODE_STUB_VERSION = $null
    $env:AFKMODE_STUB_CONFIG = $null
    $calls = { $f = Join-Path $stubState 'calls.log'; if (Test-Path -LiteralPath $f) { @([IO.File]::ReadAllLines($f)) } else { @() } }

    $remote = Join-Path $root 'remote.git'
    $null = & $git $root @('init', '-q', '--bare', $remote)
    $co = Join-Path $root 'co'
    $null = New-Item -ItemType Directory -Path $co
    foreach ($a in @(@('init', '-q', '-b', 'main'), @('config', 'user.name', 'Queue Test'), @('config', 'user.email', 'queue@example.invalid'),
            @('config', 'commit.gpgsign', 'false'), @('config', 'core.autocrlf', 'false'), @('remote', 'add', 'origin', $remote))) { $null = & $git $co $a }
    [IO.File]::WriteAllText((Join-Path $co '.gitignore'), ".agent-run/`n.agent-scratch/`n.afkmode/local.yml`n")
    [IO.File]::WriteAllText((Join-Path $co 'debt.txt'), "an old VIOLATION that was there before any task`n")
    $null = New-Item -ItemType Directory -Path (Join-Path $co '.afkmode')
    $providerConfig = @'
check:
  checks:
    - name: engine
      command: [python, ./tools/run_engine.py]
    - name: module
      command: [python, -m, pkg.mod]
    - name: godot
      command: [godot, --script, 'res://godot/provider.gd']
    - name: rules
      command: [python, rules]
'@
    [IO.File]::WriteAllText((Join-Path $co '.afkmode\config.yml'), $providerConfig + [char]10)
    foreach ($file in 'tools/run_engine.py', 'pkg/mod.py', 'godot/provider.gd', 'rules/base.json') {
        $fullPath = Join-Path $co $file
        $null = New-Item -ItemType Directory -Path (Split-Path -Parent $fullPath)
        [IO.File]::WriteAllText($fullPath, 'provider input')
    }
    $null = & $git $co @('add', '-A')
    $null = & $git $co @('commit', '-q', '-m', 'base')
    $null = & $git $co @('push', '-q', '-u', 'origin', 'main')
    $base = & $git $co @('rev-parse', 'HEAD')
    $state = Get-QueueRunRoot -RepoRoot $co
    $gateDef = @{ Name = 'Project checks'; Kind = 'check'; Command = $stub; TimeoutMinutes = 2 }
    $cfgOf = { param($Gates) @{ Gates = @($Gates); NonGamePaths = @('docs/'); TrustedAuthors = @() } }
    $log = { param([string]$Name) Join-Path $root ("log-" + $Name) }

    function Invoke-QueueProcessSweep { }

    # Selection and settings that can change which checks run.
    $settingsAccepted = {
        param($Gates)
        try { Test-QueueSettings -Section @{ Gates = $Gates } -ProjectRoot $root 3>$null; $true }
        catch { $false }
    }
    $import = @{ Name = 'Import'; Scope = 'game'; Command = 'x' }
    $check = @{ Name = 'Checks'; Kind = 'check'; Requires = @('Import'); TimeoutMinutes = 5 }
    Assert-That (& $settingsAccepted @($check, $import)) 'a project check may require an ordinary gate'
    Assert-That (-not (& $settingsAccepted @(($check + @{ Arguments = @('--full') }), $import))) 'settings refuse custom check arguments'
    Assert-That (-not (& $settingsAccepted @(@{ Name = 'Checks'; Kind = 'check'; Scope = 'game' }))) 'settings refuse a scope that could skip the check'
    $build = @{ Name = 'Build'; Scope = 'game'; Command = 'x' }
    $selected = Select-QueueGates -Config (& $cfgOf @($check, $build, $import)) -ChangedPaths @('docs/a.md')
    Assert-That (($selected.Gates.Name -join ',') -eq 'Import,Checks') 'a docs-only task still runs the prerequisite before the check'
    $ordinary = Select-QueuePublicationGates -Gates @($import, $build) -HasCheckGates $false -IsTaskCommit $true -RunTests $false
    Assert-That (($ordinary.Name -join ',') -eq 'Import,Build') 'ordinary publication gates still run on a fast-forward without project checks'

    # Unsafe launches and worker-controlled executables.
    $baseGate = @(Set-QueueCheckBaseline -Gates @($gateDef) -Baseline (New-QueueCheckBaseline -Mode base -Base $base))[0]
    $approved = (Resolve-QueueCheckGate -Gate $baseGate -RepoRoot $co).Gate
    $allows = {
        param($Command, $Arguments)
        try { Assert-QueueApprovedCheckLaunch -Gate $approved -Command $Command -Arguments $Arguments -RepoRoot $co; $true }
        catch { $false }
    }
    Assert-That (-not (& $allows 'python.exe' $approved.Arguments)) 'the check launch guard refuses other executables'
    Assert-That (-not (& $allows $stub ($approved.Arguments + '--full'))) 'the check launch guard refuses extra arguments'
    $linked = Join-Path $root 'linked'
    $null = & $git $co @('worktree', 'add', '-q', '--detach', $linked, $base)
    $workerTool = Join-Path $linked 'afkmode.ps1'
    $hostTool = Join-Path $co 'tools\afkmode.ps1'
    [IO.File]::WriteAllText($workerTool, 'throw "worker code ran"')
    [IO.File]::WriteAllText($hostTool, 'throw "host checkout code ran"')
    try {
        $unsafe = $baseGate.Clone()
        foreach ($path in $workerTool, $hostTool) {
            $unsafe.Command = $path
            $outcome = Invoke-QueueGate -RepoRoot $linked -Gate $unsafe -LogPath (& $log 'unsafe')
            Assert-That ($outcome.Kind -eq 'refused') "the check cannot launch $($path.Substring($root.Length + 1)) from a linked task worktree"
        }
    }
    finally {
        [IO.File]::Delete($workerTool)
        [IO.File]::Delete($hostTool)
        $null = & $git $co @('worktree', 'remove', $linked)
    }

    # A missing snapshot falls back to the base. Garbage output cannot turn exit 0 into a pass.
    $missing = $gateDef + @{ CheckBaseline = (New-QueueCheckBaseline -Mode session -Session 'queue-7999-deadbeef0000' -Base $base) }
    $fallback = Invoke-QueueGate -RepoRoot $co -Gate $missing -LogPath (& $log 'missing-snapshot')
    Assert-That ($fallback.Passed -and ((& $calls) -match "^check run .* --base $base$")) 'a missing snapshot falls back to the base commit'
    $wip = Join-Path $co 'wip.txt'
    [IO.File]::WriteAllText($wip, 'work in progress')
    try { $dirty = Initialize-QueueCheckBaseline -Work $co -StateRoot $state -IssueNumber 7003 -BaseSha $base -Gate $gateDef }
    finally { [IO.File]::Delete($wip) }
    Assert-That ($dirty.Mode -eq 'base' -and $dirty.Base -eq $base) 'preexisting edits are excluded from the snapshot baseline'
    $stdout = Join-Path $root 'check-output'
    [IO.File]::WriteAllText($stdout, 'all good')
    $invalid = New-QueueCheckOutcome -Gate $baseGate -ExitCode 0 -StdoutPath $stdout
    Assert-That (-not $invalid.Passed -and (Get-QueueGateFailureClass -Outcome $invalid) -eq 'infra') 'exit 0 without a valid report fails closed as infrastructure'

    # Keep the same tree in each reuse plan so only the check inputs distinguish it.
    $tree = Get-QueueContentTree -RepoRoot $co
    $reuseConfig = & $cfgOf @($gateDef)
    $planFor = {
        param($Gate)
        Get-QueueGateReusePlan -RepoRoot $co -Gates @($Gate) -StateRoot $state -Config $reuseConfig -Tree $tree
    }
    $initial = Invoke-QueueGateCached -RepoRoot $co -Gate $baseGate -LogPath (& $log 'reuse') -Plan (& $planFor $baseGate)
    $local = Join-Path $co '.afkmode\local.yml'
    [IO.File]::WriteAllText($local, "check:`n  checks:`n    - name: worker`n      command: [python, worker.py]`n")
    try {
        Clear-QueueCheckDigestCache
        $same = & $planFor $baseGate
    }
    finally { [IO.File]::Delete($local) }
    Assert-That ($initial.Passed -and $same.Passes.ContainsKey($gateDef.Name)) 'a pass is reusable for identical inputs, even with a worker-local config'
    Assert-That (-not (& $planFor $missing).Passes.ContainsKey($gateDef.Name)) 'a different baseline cannot reuse the pass'
    $configPath = Join-Path $co '.afkmode\config.yml'
    [IO.File]::AppendAllText($configPath, "    - name: another`n      command: [python, another_check.py]`n")
    try { Assert-That (-not (& $planFor $baseGate).Passes.ContainsKey($gateDef.Name)) 'a changed check config cannot reuse the pass' }
    finally { $null = & $git $co @('restore', '--', '.afkmode/config.yml') }
    $env:AFKMODE_STUB_VERSION = '2.0'
    Clear-QueueCheckDigestCache
    try { Assert-That (-not (& $planFor $baseGate).Passes.ContainsKey($gateDef.Name)) 'a changed runner version cannot reuse the pass' }
    finally { $env:AFKMODE_STUB_VERSION = $null; Clear-QueueCheckDigestCache }

    # Test protected inputs against the committed policy, including the distinct module and Godot path forms.
    $changed = @('tools/helper.py', 'pkg/helper.py', 'godot/helper.gd', 'rules/new.json')
    foreach ($file in $changed) { [IO.File]::WriteAllText((Join-Path $co $file), 'changed') }
    $data = Join-Path $co 'input.json'
    [IO.File]::WriteAllText($data, '{}')
    try {
        $before = @((& $calls) -match '^check run ').Count
        $policy = Invoke-QueueGate -RepoRoot $co -Gate $baseGate -LogPath (& $log 'protected-provider')
        $hits = @(Get-QueueCheckPolicyChanges -RepoRoot $co -Base $base -Gate $gateDef -Program $stub)
        foreach ($file in $changed) { [IO.File]::Delete((Join-Path $co $file)) }
        $explicit = Invoke-QueueGate -RepoRoot $co -Gate ($baseGate + @{ ProtectedPaths = @('input.*') }) -LogPath (& $log 'protected-input')
        $env:AFKMODE_STUB_CONFIG = 'fail'
        $unreadable = Invoke-QueueGate -RepoRoot $co -Gate $baseGate -LogPath (& $log 'unreadable-policy')
        Assert-That ($policy.Kind -eq 'policy-changed' -and @($changed | Where-Object { $_ -notin $hits }).Count -eq 0) 'changing a provider sibling or dependency requires owner review'
        Assert-That ($explicit.Kind -eq 'policy-changed') 'an explicit protected input requires owner review'
        Assert-That (-not $unreadable.Passed -and (Get-QueueGateFailureClass -Outcome $unreadable) -eq 'infra') 'unreadable base policy fails closed as infrastructure'
        Assert-That (@((& $calls) -match '^check run ').Count -eq $before) 'no check executes with changed or unreadable policy'
    }
    finally {
        $env:AFKMODE_STUB_CONFIG = $null
        foreach ($file in $changed) { [IO.File]::Delete((Join-Path $co $file)) }
        [IO.File]::Delete($data)
    }

    # Whole tasks through the real host with run_tests: false.
    $env:AGENT_QUEUE_FAKE_GITHUB = Join-Path $root 'gh'
    $env:AGENT_QUEUE_RUNNER = Join-Path $QueueDir 'tests\Stub-AgentRunner.ps1'
    $env:AGENT_QUEUE_DISABLE_LIVE_REFINEMENT = '1'
    $meta = { param([string]$Extra = '') "``````yaml`nqueue_schema: 1`npriority: 5`ndifficulty: low`nrun_tests: false`nrun_checks: true`ntarget_branch: main`n``````n$Extra" }
    $importCmd = Join-Path $root 'import.cmd'
    [IO.File]::WriteAllText($importCmd, "@echo import>>`"$stubState\calls.log`"`r`n@exit /b 0`r`n")
    $hostCfg = {
        param([int]$MaxAttempts = 2, [bool]$WithImport = $false)
        $importGate = @(if ($WithImport) { @{ Name = 'Asset import'; Scope = 'game'; Command = $importCmd; Arguments = @(); TimeoutMinutes = 1 } })
        $checkGate = @{ Name = 'Project checks'; Kind = 'check'; Command = $stub; TimeoutMinutes = 2; MaxAttempts = $MaxAttempts }
        if ($WithImport) { $checkGate['Requires'] = @('Asset import') }
        @{ TitlePrefix = '[agent-task]'; TrustedAuthors = @(); AutoOrder = @('codex'); CapacityCooldownMinutes = 1; DefaultBranch = ''
            Accounts = @(@{ Provider = 'codex'; Name = 'test'; Home = $root })
            Gates = @(@($checkGate) + $importGate)
            Models = @{ codex = @{ low = @{ Model = 'stub'; Effort = 'low' }; high = @{ Model = 'stub'; Effort = 'low' } } } }
    }
    $remoteTip = { & $git $remote @('rev-parse', 'refs/heads/main') }
    & {
        function Start-Sleep { }
        function Assert-QueueGitLfsReady { }
        function New-QueueTaskWorktree { param($RepoRoot, $IssueNumber, $Target) [pscustomobject]@{ Path = $RepoRoot; Branch = $Target } }
        function Remove-QueueTaskWorktree { }
        function Set-QueueAgentAccountEnvironment { }
        function Remove-QueueObsoleteRecoveryBranches { }
        function Get-QueueInFlightAccounts { @{} }
        function Get-QueueAccountUsageWindows { $null }
        $task = {
            param([int]$N, [string]$Sequence, [int]$Rounds = 0, [int]$MaxAttempts = 2, [switch]$WithImport)
            New-QueueFakeIssue -Number $N -Title "[agent-task] project check scenario $N" -Body (& $meta "STUB_SEQUENCE: $Sequence")
            [IO.File]::WriteAllText((Join-Path $stubState 'calls.log'), '')
            $tipBefore = & $remoteTip
            $outcome = Invoke-QueueTask -RepoRoot $co -Repository 'owner/repo' -Config (& $hostCfg $MaxAttempts $WithImport.IsPresent) -IssueNumber $N -Worktree -StateRoot $state -AccountPin 'codex:test' -MaxFixRounds $Rounds -RunId ("20261206-130000-{0}aa" -f $N) -StartBranch 'main'
            $counter = Join-Path $co ".agent-scratch\stub-attempts-$N.txt"
            [pscustomobject]@{
                Outcome = $outcome.Outcome
                Reason = $outcome.Reason
                Calls = @(& $calls)
                TipBefore = $tipBefore
                TipAfter = (& $remoteTip)
                Labels = @(Get-LabelNames -Issue (Get-QueueIssue -Repository 'owner/repo' -Number $N))
                Attempts = [int]([IO.File]::ReadAllText($counter))
            }
        }

        $dirty = & $task 7101 'finish' -WithImport
        $callsText = $dirty.Calls -join "`n"
        $completion = '(?m)^check snapshot .* --session (\S+)\nimport\ncheck run .* --session \1\n'
        Assert-That ($dirty.Outcome -eq 'done' -and $dirty.TipAfter -ne $dirty.TipBefore -and
            $callsText -match ($completion + "check run .* --base $($dirty.TipBefore)$") -and @($dirty.Calls -eq 'import').Count -eq 1) `
            "dirty work publishes after snapshot and upstream checks that share one prerequisite ($($dirty.Reason))"

        $forward = & $task 7105 'commit-clean' -WithImport
        $gatesRun = @($forward.Calls -match '^(import$|check run )')
        Assert-That ($forward.Outcome -eq 'done' -and $forward.TipAfter -ne $forward.TipBefore -and
            ($gatesRun -join "`n") -match "\Aimport\ncheck run [^\n]+ --base $($forward.TipBefore)\z") `
            "precommitted work publishes after its prerequisite and an upstream check ($($forward.Reason))"

        $refused = & $task 7104 'commit-violate'
        $recovery = & $git $co @('branch', '--list', 'agent-recovery/7104/*')
        Assert-That ($refused.Outcome -eq 'blocked' -and $refused.Labels -contains 'agent:source-failed' -and
            $refused.TipAfter -eq $refused.TipBefore -and $recovery) 'a violating fast-forward parks as a source failure with a recovery branch and no push to main'

        $shared = & $task 7108 'violate,commit-violate' -Rounds 3 -MaxAttempts 1
        Assert-That ($shared.Outcome -eq 'blocked' -and $shared.Labels -contains 'agent:source-failed' -and $shared.Attempts -eq 2 -and
            $shared.TipAfter -eq $shared.TipBefore -and (($shared.Calls -match '^check run ') -join "`n") -match
            "\Acheck run [^\n]+ --session [^\n]+\ncheck run [^\n]+ --base $($shared.TipBefore)\z") `
            'a completion failure spends the only repair attempt, so a publication failure parks without a push to main'

        $merged = & $task 7115 'advance-commit-violate,clean' -Rounds 2
        $upstream = & $git $remote @('log', '-1', '--format=%H', 'main', '--', 'upstream-7115.txt')
        $publishedFiles = @((& $git $remote @('ls-tree', '--name-only', 'main')) -split '\r?\n')
        $runs = @($merged.Calls -match '^check run ')
        Assert-That ($merged.Outcome -eq 'done' -and $merged.Attempts -eq 2 -and $upstream -and
            $merged.TipAfter -ne $upstream -and $runs.Count -ge 2 -and $runs[0] -match "--base $upstream$" -and $runs[1] -match "--base $upstream$" -and
            $publishedFiles -contains 'upstream-7115.txt' -and $publishedFiles -contains 'stub-7115.txt' -and $publishedFiles -notcontains 'viol-7115.txt') `
            "publication and repair check against the landed upstream, then publish without charging its debt to the task ($($merged.Reason))"

        $completionPolicy = & $task 7109 'edit-config' -Rounds 2
        $publicationPolicy = & $task 7111 'commit-edit-config' -Rounds 2
        foreach ($parked in $completionPolicy, $publicationPolicy) {
            Assert-That ($parked.Outcome -eq 'blocked' -and $parked.Labels -contains 'agent:blocked' -and
                $parked.Attempts -eq 1 -and $parked.TipAfter -eq $parked.TipBefore -and -not ($parked.Calls -match '^check run ')) `
                "changed check policy parks for the owner before running the check ($($parked.Reason))"
        }

        $env:AFKMODE_STUB_MODE = 'error'
        try { $infra = & $task 7112 'finish' -Rounds 2 }
        finally { $env:AFKMODE_STUB_MODE = $null }
        Assert-That ($infra.Outcome -eq 'blocked' -and $infra.Labels -contains 'agent:infra-blocked' -and
            $infra.Attempts -eq 1 -and $infra.TipAfter -eq $infra.TipBefore) 'a check infrastructure failure parks without a worker retry or push'
    }

    $unsafeEnv = Get-Content -LiteralPath (Join-Path $stubState 'env.log') | Where-Object { $_ -ne "1|1|$root" }
    Assert-That (-not $unsafeEnv) 'all runner processes ignore local config, exclude the current directory from executable search, and start in host state'
}
finally {
    foreach ($name in $prior.Keys) { [Environment]::SetEnvironmentVariable($name, $prior[$name]) }
}
}
