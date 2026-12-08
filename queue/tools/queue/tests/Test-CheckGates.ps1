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
foreach ($name in 'AGENT_QUEUE_FAKE_GITHUB', 'AGENT_QUEUE_RUNNER', 'AGENT_QUEUE_DISABLE_LIVE_REFINEMENT', 'AFKMODE_STUB_STATE', 'AFKMODE_STUB_MODE') { $prior[$name] = [Environment]::GetEnvironmentVariable($name) }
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
'@
    [IO.File]::WriteAllText((Join-Path $co '.afkmode\config.yml'), $providerConfig + [char]10)
    $null = New-Item -ItemType Directory -Path (Join-Path $co 'tools')
    [IO.File]::WriteAllText((Join-Path $co 'tools\run_engine.py'), 'provider input')
    $null = & $git $co @('add', '-A')
    $null = & $git $co @('commit', '-q', '-m', 'base')
    $null = & $git $co @('push', '-q', '-u', 'origin', 'main')
    $base = & $git $co @('rev-parse', 'HEAD')
    $state = Get-QueueRunRoot -RepoRoot $co
    $gateDef = @{ Name = 'Project checks'; Kind = 'check'; Command = $stub; TimeoutMinutes = 2 }
    $cfgOf = { param($Gates) @{ Gates = @($Gates); NonGamePaths = @('docs/'); TrustedAuthors = @() } }
    $log = { param([string]$Name) Join-Path $root ("log-" + $Name) }

    function Invoke-QueueProcessSweep { }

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

    # Garbage output cannot turn exit 0 into a pass.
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
    Assert-That ($initial.Passed -and (& $planFor $baseGate).Passes.ContainsKey($gateDef.Name)) 'a pass is reusable for identical inputs'
    $configPath = Join-Path $co '.afkmode\config.yml'
    [IO.File]::AppendAllText($configPath, "    - name: another`n      command: [python, another_check.py]`n")
    try { Assert-That (-not (& $planFor $baseGate).Passes.ContainsKey($gateDef.Name)) 'a changed check config cannot reuse the pass' }
    finally { $null = & $git $co @('restore', '--', '.afkmode/config.yml') }

    # A worker edit to code next to the check's provider needs owner review before any check runs.
    $sibling = Join-Path $co 'tools\helper.py'
    [IO.File]::WriteAllText($sibling, 'changed')
    try {
        $before = @((& $calls) -match '^check run ').Count
        $policy = Invoke-QueueGate -RepoRoot $co -Gate $baseGate -LogPath (& $log 'protected-provider')
        Assert-That ($policy.Kind -eq 'policy-changed' -and @((& $calls) -match '^check run ').Count -eq $before) 'changing a provider sibling requires owner review and runs no check'
    }
    finally { [IO.File]::Delete($sibling) }

    # Whole tasks through the real host with run_tests: false.
    $env:AGENT_QUEUE_FAKE_GITHUB = Join-Path $root 'gh'
    $env:AGENT_QUEUE_RUNNER = Join-Path $QueueDir 'tests\Stub-AgentRunner.ps1'
    $env:AGENT_QUEUE_DISABLE_LIVE_REFINEMENT = '1'
    $meta = { param([string]$Extra = '') "``````yaml`nqueue_schema: 1`npriority: 5`ndifficulty: low`nrun_tests: false`nrun_checks: true`ntarget_branch: main`n``````n$Extra" }
    $hostCfg = @{ TitlePrefix = '[agent-task]'; TrustedAuthors = @(); AutoOrder = @('codex'); CapacityCooldownMinutes = 1; DefaultBranch = ''
        Accounts = @(@{ Provider = 'codex'; Name = 'test'; Home = $root })
        Gates = @(@{ Name = 'Project checks'; Kind = 'check'; Command = $stub; TimeoutMinutes = 2; MaxAttempts = 2 })
        Models = @{ codex = @{ low = @{ Model = 'stub'; Effort = 'low' }; high = @{ Model = 'stub'; Effort = 'low' } } } }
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
            param([int]$N, [string]$Sequence, [int]$Rounds = 0)
            New-QueueFakeIssue -Number $N -Title "[agent-task] project check scenario $N" -Body (& $meta "STUB_SEQUENCE: $Sequence")
            [IO.File]::WriteAllText((Join-Path $stubState 'calls.log'), '')
            $tipBefore = & $remoteTip
            $outcome = Invoke-QueueTask -RepoRoot $co -Repository 'owner/repo' -Config $hostCfg -IssueNumber $N -Worktree -StateRoot $state -AccountPin 'codex:test' -MaxFixRounds $Rounds -RunId ("20261206-130000-{0}aa" -f $N) -StartBranch 'main'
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

        $dirty = & $task 7101 'finish'
        Assert-That ($dirty.Outcome -eq 'done' -and $dirty.TipAfter -ne $dirty.TipBefore -and
            ($dirty.Calls -join "`n") -match "(?m)^check snapshot .* --session (\S+)\ncheck run .* --session \1\ncheck run .* --base $($dirty.TipBefore)$") `
            "dirty work publishes after its snapshot and upstream checks ($($dirty.Reason))"

        $refused = & $task 7104 'commit-violate'
        $recovery = & $git $co @('branch', '--list', 'agent-recovery/7104/*')
        Assert-That ($refused.Outcome -eq 'blocked' -and $refused.Labels -contains 'agent:source-failed' -and
            $refused.TipAfter -eq $refused.TipBefore -and $recovery) 'a violating fast-forward parks as a source failure with a recovery branch and no push to main'

        $parked = & $task 7111 'commit-edit-config' -Rounds 2
        Assert-That ($parked.Outcome -eq 'blocked' -and $parked.Labels -contains 'agent:blocked' -and
            $parked.Attempts -eq 1 -and $parked.TipAfter -eq $parked.TipBefore -and -not ($parked.Calls -match '^check run ')) `
            "changed check policy parks for the owner before running the check ($($parked.Reason))"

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
