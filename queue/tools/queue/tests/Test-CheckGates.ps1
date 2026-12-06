param([string]$QueueDir, [Parameter(Mandatory)][string]$Scratch)

# Offline checks of project checks as queue gates (Kind: check, AgentQueue.Checks.ps1): the gate runs the
# project's check runner against a baseline, on every publishable completion including a fast-forward with
# run_tests: false, with a reuse key and an attempt limit, through a launch guard that approves only the
# engine's own command. `afkmode` is stubbed (tests\Stub-Afkmode.ps1: a "finding" is a line holding the word
# VIOLATION), the worker is the stub runner, GitHub is the fake one, the remote is a bare repository. Part of
# Test-AgentQueue.ps1 (group 'gates'); it expects the queue modules and Assert-That from there.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
& {
if (-not $QueueDir) { $QueueDir = Split-Path $PSScriptRoot -Parent }
$root = [IO.Path]::GetFullPath((Join-Path $Scratch 'cg'))
if (Test-Path -LiteralPath $root) { throw 'Use a fresh scratch directory for the project-check fixtures.' }
$null = New-Item -ItemType Directory -Force -Path $root
$prior = @{}
foreach ($name in 'AGENT_QUEUE_FAKE_GITHUB', 'AGENT_QUEUE_RUNNER', 'AGENT_QUEUE_DISABLE_LIVE_REFINEMENT', 'AFKMODE_STUB_STATE', 'AFKMODE_STUB_MODE', 'AFKMODE_STUB_SNAPSHOT', 'AFKMODE_STUB_VERSION', 'AFKMODE_STUB_KIND') { $prior[$name] = [Environment]::GetEnvironmentVariable($name) }
$utf8 = [Text.UTF8Encoding]::new($false)
$git = { param([string]$Dir, [string[]]$A) Invoke-QueueGitChecked -RepoRoot $Dir -Arguments $A }
$comments = { param([int]$N, [string]$Pattern) @(@((Get-QueueIssue -Repository 'owner/repo' -Number $N).comments) | Where-Object { [string]$_.body -match $Pattern }) }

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
    $env:AFKMODE_STUB_SNAPSHOT = $null
    $env:AFKMODE_STUB_VERSION = $null
    $env:AFKMODE_STUB_KIND = $null
    $calls = { $f = Join-Path $stubState 'calls.log'; if (Test-Path -LiteralPath $f) { @([IO.File]::ReadAllLines($f)) } else { @() } }
    $runsOf = { param($lines) @($lines | Where-Object { $_ -match '^check run ' }) }

    $remote = Join-Path $root 'remote.git'
    $null = & $git $root @('init', '-q', '--bare', $remote)
    $co = Join-Path $root 'co'
    $null = New-Item -ItemType Directory -Path $co
    foreach ($a in @(@('init', '-q', '-b', 'main'), @('config', 'user.name', 'Queue Test'), @('config', 'user.email', 'queue@example.invalid'),
            @('config', 'commit.gpgsign', 'false'), @('config', 'core.autocrlf', 'false'), @('remote', 'add', 'origin', $remote))) { $null = & $git $co $a }
    [IO.File]::WriteAllText((Join-Path $co '.gitignore'), ".agent-run/`n.agent-scratch/`n.afkmode/local.yml`n")
    [IO.File]::WriteAllText((Join-Path $co 'debt.txt'), "an old VIOLATION that was there before any task`n")
    $null = New-Item -ItemType Directory -Path (Join-Path $co '.afkmode')
    [IO.File]::WriteAllText((Join-Path $co '.afkmode\config.yml'), "check:`n  checks:`n    - name: engine`n      command: [python, tools/run_engine.py]`n")
    $null = New-Item -ItemType Directory -Path (Join-Path $co 'tools')
    [IO.File]::WriteAllText((Join-Path $co 'tools\run_engine.py'), "print('a provider script')`n")
    $null = & $git $co @('add', '-A')
    $null = & $git $co @('commit', '-q', '-m', 'base')
    $null = & $git $co @('push', '-q', '-u', 'origin', 'main')
    $base = & $git $co @('rev-parse', 'HEAD')
    $state = Get-QueueRunRoot -RepoRoot $co
    $gateDef = @{ Name = 'Project checks'; Kind = 'check'; Command = $stub; TimeoutMinutes = 2 }
    $cfgOf = { param($Gates) @{ Gates = @($Gates); NonGamePaths = @('docs/'); TrustedAuthors = @() } }
    $log = { param([string]$Name) Join-Path $root ("log-" + $Name) }

    # ---- Settings and selection ----
    $problem = {
        param($Section)
        try { Test-QueueSettings -Section $Section -ProjectRoot $root 3>$null; return '' } catch { return $_.Exception.Message }
    }
    Assert-That ((& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; TimeoutMinutes = 5 }) }) -eq '' -and (& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; Command = 'afkmode' }) }) -eq '') `
        'a Kind: check gate with a name, a timeout and an optional afkmode command is accepted'
    Assert-That ((& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'lint' }) }) -match "Kind must be 'check'" -and
        (& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; Arguments = @('check', 'run') }) }) -match 'takes no Arguments' -and
        (& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; Command = 'python' }) }) -match 'must be afkmode') `
        'a project check refuses another Kind, its own Arguments and a command that is not afkmode'

    Assert-That ((& $problem @{ Gates = @(@{ Name = 'A'; Kind = 'check' }, @{ Name = 'B'; Kind = 'check' }) }) -match 'more than one Kind: check' -and
        (& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; Scope = 'game' }) }) -match 'Scope does not apply' -and
        (& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; AbortPattern = 'x' }) }) -match 'AbortPattern does not apply') 'one project check only, and no Scope or AbortPattern on it'
    Assert-That ((& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; TimeoutMinutes = 'soon' }) }) -match 'positive number' -and (& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; TimeoutMinutes = 0 }) }) -match 'positive number' -and
        (& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; MaxAttempts = -1 }) }) -match '0 or more' -and (& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; SnapshotTimeoutSeconds = 'x' }) }) -match 'positive number') 'a timeout or attempt limit that is not a number is refused'
    Assert-That ((& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; Command = 'afkmode.cmd' }) }) -match 'must be afkmode' -and (& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; Command = 'tools\afkmode.exe' }) }) -match 'relative path' -and
        (& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; Command = (Join-Path (Split-Path $root -Parent) 'bin/afkmode.exe') }) }) -eq '') 'only afkmode.exe or afkmode.ps1 by name or absolute path: no .cmd, no relative path'
    Assert-That ((& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; Requires = @('Nowhere') }, @{ Name = 'Import' }) }) -match "names 'Nowhere'" -and
        (& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; Requires = @('Checks') }) }) -match 'project check itself' -and
        (& $problem @{ Gates = @(@{ Name = 'Checks'; Kind = 'check'; Requires = @('Import') }, @{ Name = 'Import'; Scope = 'game' }) }) -eq '') 'Requires must name another gate that is not a project check'

    $gates = @(@{ Name = 'Build'; Scope = 'game'; Command = 'x'; TimeoutMinutes = 1 }, $gateDef)
    $docsOnly = Select-QueueGates -Config (& $cfgOf $gates) -ChangedPaths @('docs/a.md')
    $codeChange = Select-QueueGates -Config (& $cfgOf $gates) -ChangedPaths @('src/a.gd')
    Assert-That ((@($docsOnly.Gates | ForEach-Object { $_.Name }) -join ',') -eq 'Project checks' -and (@($codeChange.Gates | ForEach-Object { $_.Name }) -join ',') -eq 'Build,Project checks') `
        'a project check is selected for every change, even one that skips the game gates'
    Assert-That ((Get-QueueCheckMaxAttempts -Gates @(@{ Name = 'a'; MaxAttempts = 5 }) -MaxFixRounds 2) -eq 2 -and (Get-QueueCheckMaxAttempts -Gates @(@{ Name = 'a'; MaxAttempts = 1 }) -MaxFixRounds 3) -eq 1 -and
        (Get-QueueCheckMaxAttempts -Gates @(@{ Name = 'a' }) -MaxFixRounds 3) -eq 2 -and (Get-QueueCheckMaxAttempts -Gates @(@{ Name = 'a' }) -MaxFixRounds 0) -eq 0) `
        'the attempt limit is the stricter of the gate''s MaxAttempts (default 2) and the task''s fix-round limit'

    # a gate the check Requires is selected whatever scope would skip it, and ahead of the check, wherever it is configured
    $reqGates = @(@{ Name = 'Project checks'; Kind = 'check'; Requires = @('Import') }, @{ Name = 'Build'; Scope = 'game'; Command = 'x' }, @{ Name = 'Import'; Scope = 'game'; Command = 'x' })
    $reqDocs = Select-QueueGates -Config (& $cfgOf $reqGates) -ChangedPaths @('docs/a.md')
    $reqCode = Select-QueueGates -Config (& $cfgOf $reqGates) -ChangedPaths @('src/a.gd')
    Assert-That ((@($reqDocs.Gates | ForEach-Object { $_.Name }) -join ',') -eq 'Import,Project checks' -and (@($reqCode.Gates | ForEach-Object { $_.Name }) -join ',') -eq 'Import,Project checks,Build' -and
        (@($reqDocs.Skipped) -join '|') -notmatch 'Import: skipped' -and (@($reqDocs.Skipped) -join '|') -match 'Build: skipped') 'a gate the project check Requires runs before it even when its scope would skip it (a docs-only change)'
    Assert-That ((@(Select-QueueCheckRunGates -Gates $reqCode.Gates | ForEach-Object { $_.Name }) -join ',') -eq 'Import,Project checks') 'with run_tests: false only the checks and what they Require remain'
    $noCheck = @(@{ Name = 'Import' }, @{ Name = 'Build' })
    $everyCall = @(foreach ($ff in $true, $false) { foreach ($after in $true, $false) { foreach ($rt in $true, $false) { @(Select-QueuePublicationGates -Gates $noCheck -HasCheckGates $false -IsTaskCommit $ff -AfterPublicationFailure $after -RunTests $rt).Count } } })
    Assert-That (@($everyCall | Where-Object { $_ -ne 2 }).Count -eq 0) 'a project without a check gate runs every selected gate on every publication candidate (a plain-merge republish included)'
    $withCheck = @(@{ Name = 'Import' }, @{ Name = 'Build' }, @{ Name = 'Project checks'; Kind = 'check'; Requires = @('Import') })
    $pg = { param($ff, $after, $rt) (@(Select-QueuePublicationGates -Gates $withCheck -HasCheckGates $true -IsTaskCommit $ff -AfterPublicationFailure $after -RunTests $rt | ForEach-Object { $_.Name }) -join ',') }
    Assert-That ((& $pg $true $false $true) -eq 'Import,Project checks' -and (& $pg $true $false $false) -eq 'Import,Project checks' -and (& $pg $true $true $false) -eq 'Import,Project checks' -and
        (& $pg $true $true $true) -eq 'Import,Build,Project checks' -and (& $pg $false $false $true) -eq 'Import,Build,Project checks') `
        'a fast-forward is checked alone (and again alone after a failure when run_tests is off); an integrated merge, or a retry after a failure with run_tests on, runs every gate'

    # ---- The launch guard ----
    $guard = { param($Gate, $Command, $Arguments, $Work = $co) try { Assert-QueueApprovedCheckLaunch -Gate $Gate -Command $Command -Arguments $Arguments -RepoRoot $Work; return '' } catch { return $_.Exception.Message } }
    $resolved = Resolve-QueueCheckGate -Gate (@(Set-QueueCheckBaseline -Gates @($gateDef) -Baseline (New-QueueCheckBaseline -Mode base -Base $base))[0]) -RepoRoot $co
    $rg = $resolved.Gate
    Assert-That ($resolved.ContainsKey('Gate') -and ($rg.Arguments -join ' ') -eq "check run --project $co --json --base $base" -and $rg.Command -eq $stub) 'the engine builds the whole command: check run --project <worktree> --json --base <sha>'
    Assert-That ((& $guard $rg $rg.Command @($rg.Arguments)) -eq '') 'the launch guard approves exactly the engine''s command'
    $refused = @(
        (& $guard $gateDef $rg.Command @($rg.Arguments)),                                                      # not built by the engine
        (& $guard $rg 'python.exe' @($rg.Arguments)),                                                 # another program
        (& $guard $rg (Join-Path $co 'afkmode.exe') @($rg.Arguments)),                                         # a program in the worktree
        (& $guard $rg $rg.Command (@($rg.Arguments) + @('--full'))),                                           # an extra argument
        (& $guard $rg $rg.Command @('check', 'run', '--project', $co, '--json', '--base', 'HEAD')),            # a ref, not a sha
        (& $guard $rg $rg.Command @('check', 'run', '--project', $co, '--json', '--session', '../x')),         # not a queue session
        (& $guard $rg $rg.Command @('check', 'run', '--project', (Join-Path $root 'elsewhere'), '--json', '--base', $base)))   # another project
    Assert-That (@($refused | Where-Object { $_ -match 'Project check refused' }).Count -eq $refused.Count) 'the approval is refused for a command the engine did not build, another program, extra arguments, a ref and another project'
    $linked = Join-Path $root 'wt-linked'
    $null = & $git $co @('worktree', 'add', '-q', '--detach', $linked, $base)
    $hostTool = Join-Path $co 'tools\afkmode.ps1'
    [IO.File]::WriteAllText($hostTool, "exit 0`n")
    try {
        $inHost = Resolve-QueueCheckProgram -Gate @{ Command = $hostTool } -RepoRoot $linked
        $relative = Resolve-QueueCheckProgram -Gate @{ Command = 'tools\afkmode.exe' } -RepoRoot $linked
        $cmdName = Resolve-QueueCheckProgram -Gate @{ Command = (Join-Path $root 'stub\afkmode.cmd') } -RepoRoot $linked
        $good = Resolve-QueueCheckProgram -Gate @{ Command = $stub } -RepoRoot $linked
        $hostDirectory = Get-QueueCheckHostDirectory -RepoRoot $linked
    }
    finally { [IO.File]::Delete($hostTool); $null = & $git $co @('worktree', 'remove', $linked) }
    Assert-That ($inHost.Problem -match 'host checkout' -and $relative.Problem -match 'relative path' -and $cmdName.Problem -match 'not afkmode' -and $good.Path -eq $stub -and $hostDirectory -eq $state) `
        'the check runner is never a program under the host checkout (so no linked folder either), a relative path or a .cmd; host-run processes start in the host run folder, outside the worktree'
    $dirtyGuard = & {
        function Invoke-QueueProcessSweep { }
        $worker = Join-Path $co 'afkmode.ps1'
        [IO.File]::WriteAllText($worker, "exit 0`n")
        try {
            $inWork = Invoke-QueueGate -RepoRoot $co -Gate (@(Set-QueueCheckBaseline -Gates @(@{ Name = 'Project checks'; Kind = 'check'; Command = $worker; TimeoutMinutes = 1 }) -Baseline (New-QueueCheckBaseline -Mode base -Base $base))[0]) -LogPath (& $log 'inwork')
            $python = Invoke-QueueGate -RepoRoot $co -Gate (@(Set-QueueCheckBaseline -Gates @(@{ Name = 'Project checks'; Kind = 'check'; Command = 'python' }) -Baseline (New-QueueCheckBaseline -Mode base -Base $base))[0]) -LogPath (& $log 'python')
            $none = Invoke-QueueGate -RepoRoot $co -Gate $gateDef -LogPath (& $log 'nobaseline')
            $control = & { try { Assert-QueueGodotLaunch -Command 'python' -Arguments @('tools/run_godot_checks.py'); '' } catch { $_.Exception.Message } }
            [pscustomobject]@{ InWork = $inWork; Python = $python; None = $none; Control = $control }
        }
        finally { Remove-Item -LiteralPath $worker -ErrorAction SilentlyContinue }
    }
    Assert-That ($dirtyGuard.InWork.Kind -eq 'refused' -and $dirtyGuard.InWork.Detail -match 'inside the task worktree' -and $dirtyGuard.Python.Kind -eq 'refused' -and $dirtyGuard.None.Kind -eq 'refused' -and $dirtyGuard.None.Detail -match 'needs a baseline') `
        'a program found in the worktree, a command that is not afkmode and a gate without a baseline are refused before any process starts'
    Assert-That ($dirtyGuard.Control -match 'Indirect queued Godot gate refused') 'the approval is not a general exception: an ordinary gate that routes a game launch through python is still refused'
    Assert-That (@(& $calls).Count -eq 0) 'a refused project check starts no process'

    # ---- The gate against a baseline: clean, violating, existing debt ----
    $result = & {
        function Invoke-QueueProcessSweep { }
        $r = [ordered]@{}
        $byBase = New-QueueCheckBaseline -Mode base -Base $base
        $run = { param($Baseline, $Name, $Def = $gateDef) Invoke-QueueGate -RepoRoot $co -Gate (@(Set-QueueCheckBaseline -Gates @($Def) -Baseline $Baseline))[0] -LogPath (& $log $Name) }
        $r.Clean = & $run $byBase 'clean'
        # the snapshot comes first, then the worker's change
        $r.Init = Initialize-QueueCheckBaseline -Work $co -StateRoot $state -IssueNumber 7001 -BaseSha $base -Gate $gateDef
        [IO.File]::WriteAllText((Join-Path $co 'new.txt'), "a new VIOLATION`nfine`n")
        $r.BySession = & $run $r.Init 'session'
        $r.ByBase = & $run $byBase 'base'
        Remove-Item -LiteralPath (Join-Path $co 'new.txt')
        $r.Again = Initialize-QueueCheckBaseline -Work $co -StateRoot $state -IssueNumber 7001 -BaseSha $base -Gate $gateDef
        $env:AFKMODE_STUB_MODE = 'error'
        $r.Error = & $run $byBase 'error'
        $env:AFKMODE_STUB_MODE = $null
        $r.Missing = & $run $byBase 'missing' @{ Name = 'Project checks'; Kind = 'check'; Command = (Join-Path $root 'nowhere\afkmode.exe'); TimeoutMinutes = 1 }
        $r.Lost = & $run (New-QueueCheckBaseline -Mode session -Session 'queue-7999-deadbeef0000' -Base $base) 'lost'
        $r
    }
    Assert-That ($result.Clean.Passed -and $result.Clean.Kind -eq 'passed' -and $result.Clean.Detail -match '0 blocking finding\(s\)' -and $result.Clean.Detail -match '1 existing finding\(s\) not blocking') `
        'a clean change passes, and a finding that was already in the base is reported as debt, not as a failure'
    Assert-That ($result.Init.Mode -eq 'session' -and $result.Init.Session -eq ('queue-7001-' + $base.Substring(0, 12)) -and (Test-Path -LiteralPath (Join-Path $state ('check-baselines\queue-7001-' + $base.Substring(0, 12) + '.json')))) `
        'the engine snapshots the clean worktree before the worker starts, in a session named after the issue and the base, and records it'
    foreach ($o in @($result.BySession, $result.ByBase)) {
        Assert-That ((-not $o.Passed) -and $o.Kind -eq 'failed' -and $o.Detail -match 'FAIL stub: new\.txt:1: \[error no-violation\]' -and $o.Detail -notmatch 'FAIL stub: debt\.txt' -and $o.Signature -eq 'failed:stub|no-violation|new.txt|a new VIOLATION' -and
            (Get-QueueGateFailureClass -Outcome $o) -eq 'source') ("a violating change blocks against the {0}: the finding is in the outcome, the old debt is not, and it is a source failure" -f $(if ($o -eq $result.BySession) { 'snapshot' } else { 'base commit' }))
    }
    $firstCalls = @(& $calls)
    Assert-That (($firstCalls -join "`n") -match '(?s)check snapshot --project [^\n]+ --session queue-7001-[0-9a-f]{12}\n.*check run --project [^\n]+ --json --session queue-7001-' -and $result.Again.Mode -eq 'session') `
        'the gate compares with the session snapshot (--session), and an earlier snapshot of the same base is kept for the next run'
    Assert-That ((Format-QueueGateDiagnosis -Outcome $result.BySession -Class 'source') -match 'project check blocks this change') 'the diagnosis names a project check and tells the worker not to edit the check'
    Assert-That ($result.Error.Kind -eq 'check-error' -and (Get-QueueGateFailureClass -Outcome $result.Error) -eq 'infra' -and $result.Error.Detail -match 'stub setup failure') 'a check that cannot run (exit 2) is an infrastructure failure, never a fix round'
    Assert-That ($result.Missing.Kind -eq 'missing' -and (Get-QueueGateFailureClass -Outcome $result.Missing) -eq 'infra') 'a missing afkmode is an infrastructure failure'
    $lostCalls = @(& $calls | Where-Object { $_ -match 'queue-7999|--base' })
    Assert-That ($result.Lost.Passed -and @($lostCalls | Where-Object { $_ -match '--session queue-7999' }).Count -eq 1 -and @($lostCalls | Where-Object { $_ -match '^check run .*--base' }).Count -ge 3) `
        'a session snapshot that is gone is not the task''s fault: the gate compares with the base commit once'

    # ---- Fallback baselines ----
    $fallback = & {
        $env:AFKMODE_STUB_SNAPSHOT = 'fail'
        try { $failed = Initialize-QueueCheckBaseline -Work $co -StateRoot $state -IssueNumber 7002 -BaseSha $base -Gate $gateDef } finally { $env:AFKMODE_STUB_SNAPSHOT = $null }
        [IO.File]::WriteAllText((Join-Path $co 'wip.txt'), "work in progress`n")
        try { $dirty = Initialize-QueueCheckBaseline -Work $co -StateRoot $state -IssueNumber 7003 -BaseSha $base -Gate $gateDef } finally { Remove-Item -LiteralPath (Join-Path $co 'wip.txt') }
        $gone = Initialize-QueueCheckBaseline -Work $co -StateRoot $state -IssueNumber 7004 -BaseSha $base -Gate @{ Name = 'Project checks'; Kind = 'check'; Command = (Join-Path $root 'nowhere\afkmode.exe') }
        [pscustomobject]@{ Failed = $failed; Dirty = $dirty; Gone = $gone }
    }
    Assert-That ($fallback.Failed.Mode -eq 'base' -and $fallback.Failed.Base -eq $base -and $fallback.Failed.Note -match 'snapshot failed' -and $fallback.Dirty.Mode -eq 'base' -and $fallback.Dirty.Note -match 'already held edits' -and $fallback.Gone.Mode -eq 'base') `
        'a failed snapshot, a worktree that already holds edits and a missing program fall back to comparing with the base commit'

    # ---- Reuse on an unchanged tree ----
    $reuse = & {
        function Invoke-QueueProcessSweep { }
        $byBase = New-QueueCheckBaseline -Mode base -Base $base
        $gate = @(Set-QueueCheckBaseline -Gates @($gateDef) -Baseline $byBase)
        $cfg = & $cfgOf $gate
        $go = {
            param($Gates, [string]$Name)
            $plan = Get-QueueGateReusePlan -RepoRoot $co -Gates $Gates -StateRoot $state -Config $cfg -Tree (Get-QueueContentTree -RepoRoot $co)
            Invoke-QueueGateCached -RepoRoot $co -Gate $Gates[0] -LogPath (& $log $Name) -RunId 'cg' -Plan $plan -IssueNumber 7005
        }
        $before = @(& $runsOf (& $calls)).Count
        $first = & $go $gate 'reuse1'
        $second = & $go $gate 'reuse2'
        $afterSame = @(& $runsOf (& $calls)).Count
        # a worker writes the git-ignored local layer: it is ignored (the engine sets AFKMODE_IGNORE_PROJECT_LOCAL), so the same gate
        [IO.File]::WriteAllText((Join-Path $co '.afkmode\local.yml'), "check: {timeout_seconds: 5}`n")
        $third = & $go $gate 'reuse3'
        Remove-Item -LiteralPath (Join-Path $co '.afkmode\local.yml')
        # the same tree against another baseline commit is another input, and so is a snapshot of the same base commit
        $standalone = [string](& $git $co @('commit-tree', '-m', 'standalone', ([string](& $git $co @('rev-parse', 'HEAD^{tree}')))))
        $other = @(Set-QueueCheckBaseline -Gates @($gateDef) -Baseline (New-QueueCheckBaseline -Mode base -Base $standalone))
        $fourth = & $go $other 'reuse4'
        $session = @(Set-QueueCheckBaseline -Gates @($gateDef) -Baseline (New-QueueCheckBaseline -Mode session -Session ('queue-7001-' + $base.Substring(0, 12)) -Base $base))
        $fifth = & $go $session 'reuse5'
        # a newer afkmode is another gate
        $env:AFKMODE_STUB_VERSION = '2.0'
        Clear-QueueCheckDigestCache
        try { $sixth = & $go $gate 'reuse6' } finally { $env:AFKMODE_STUB_VERSION = $null }
        [pscustomobject]@{ First = $first; Second = $second; Third = $third; Fourth = $fourth; Fifth = $fifth; Sixth = $sixth; Runs = ($afterSame - $before); RunsAll = (@(& $runsOf (& $calls)).Count - $before) }
    }
    Assert-That ($reuse.First.Passed -and $null -eq $reuse.First.PSObject.Properties['Reused'] -and $reuse.Second.Passed -and $null -ne $reuse.Second.PSObject.Properties['Reused'] -and $reuse.Runs -eq 1) `
        'an unchanged tree against the same baseline is not checked again: the earlier pass is reused'
    Assert-That ($null -ne $reuse.Third.PSObject.Properties['Reused']) 'a project-local layer a worker wrote is ignored: it neither changes the check nor buys a different gate'
    Assert-That ($null -eq $reuse.Fourth.PSObject.Properties['Reused'] -and $null -eq $reuse.Fifth.PSObject.Properties['Reused'] -and $null -eq $reuse.Sixth.PSObject.Properties['Reused'] -and $reuse.RunsAll -eq 4) `
        'another baseline commit, a session snapshot of the same commit and another afkmode version are different inputs: the check runs again'
    $checkLines = @([IO.File]::ReadAllLines((Join-Path $stubState 'env.log')) | Where-Object { $_ -match '^(check (run|list|snapshot)|version|config) ' -or $_ -match '^version \|' -or $_ -match '^config ' })
    Assert-That ($checkLines.Count -gt 5 -and @($checkLines | Where-Object { $_ -notmatch 'ignore_local=1 \| nodefcwd=1 \| nobytecode=1 \| pycache=\S*check-pycache' }).Count -eq 0 -and @($checkLines | Where-Object { $_ -match [regex]::Escape("cwd=$co") }).Count -eq 0) `
        'every afkmode process the engine starts ignores the project-local layer, never searches its working folder for programs, and does not run in the worktree'

    # ---- The result of a run, read strictly ----
    $mk = {
        param([string]$Text, [int]$Code)
        $f = Join-Path $root ('out-' + [guid]::NewGuid().ToString('N') + '.txt')
        [IO.File]::WriteAllText($f, $Text)
        New-QueueCheckOutcome -Gate @{ Name = 'Project checks'; CheckBaseline = (New-QueueCheckBaseline -Mode base -Base $base) } -ExitCode $Code -Seconds 1 -StdoutPath $f -StderrPath ''
    }
    $okReport = '{"schema":"afkmode.findings/1","status":"passed","findings":[],"debt":[]}'
    $errorReport = { param($kind) '{"schema":"afkmode.findings/1","status":"error","kind":"' + $kind + '","message":"stub","findings":[]}' }
    $noisy = & $mk "warming up the provider`n$okReport`n" 0
    $notReport = & $mk 'all good' 0
    $otherSchema = & $mk '{"schema":"something.else/1","status":"passed"}' 0
    $timedOut = & $mk (& $errorReport 'timeout') 2
    $setup = & $mk (& $errorReport 'setup') 2
    Assert-That ($noisy.Passed -and (-not $notReport.Passed) -and $notReport.Kind -eq 'check-error' -and (-not $otherSchema.Passed) -and $otherSchema.Kind -eq 'check-error') `
        'the report is the last JSON line of the output, and a pass needs an afkmode.findings report: an exit 0 with other output is a check error, never a pass'
    Assert-That ($timedOut.Kind -eq 'timeout' -and (Get-QueueGateFailureClass -Outcome $timedOut) -eq 'source' -and (Get-QueueGateFailureClass -Outcome $timedOut -Unchanged) -eq 'stall' -and
        $setup.Kind -eq 'check-error' -and (Get-QueueGateFailureClass -Outcome $setup) -eq 'infra' -and (Format-QueueGateDiagnosis -Outcome $timedOut -Class 'source') -match 'ran out of its own time') `
        'a check that timed out is the existing timeout kind (a fix round first, a stall when it repeats); a setup failure stays infrastructure'

    # ---- The check's own policy: protected paths, decided from git before any check starts ----
    $policy = & {
        function Invoke-QueueProcessSweep { }
        $byBase = New-QueueCheckBaseline -Mode base -Base $base
        $gateOf = { param($extra) $g = @{} + $gateDef; foreach ($k in $extra.Keys) { $g[$k] = $extra[$k] }; (@(Set-QueueCheckBaseline -Gates @($g) -Baseline $byBase))[0] }
        $run = { param($Name, $extra) Invoke-QueueGate -RepoRoot $co -Gate (& $gateOf $extra) -LogPath (& $log $Name) }
        $r = [ordered]@{}
        $r.Plain = & $run 'policy-plain' @{}
        [IO.File]::AppendAllText((Join-Path $co 'tools\run_engine.py'), "# changed`n")
        $before = @(& $runsOf (& $calls)).Count
        $r.Provider = & $run 'policy-provider' @{}
        $r.Launched = @(& $runsOf (& $calls)).Count - $before
        $r.ProviderPaths = @(Get-QueueCheckPolicyChanges -RepoRoot $co -Base $base -Gate $gateDef -Program $stub)
        $null = & $git $co @('checkout', '--', 'tools/run_engine.py')
        [IO.File]::AppendAllText((Join-Path $co '.afkmode\config.yml'), "# changed`n")
        $r.Config = & $run 'policy-config' @{}
        $null = & $git $co @('checkout', '--', '.afkmode/config.yml')
        # a sibling the program imports sits in the program's folder
        [IO.File]::WriteAllText((Join-Path $co 'tools\helper.py'), "x = 1`n")
        $r.Sibling = & $run 'policy-sibling' @{}
        [IO.File]::Delete((Join-Path $co 'tools\helper.py'))
        # a file outside every protected folder, then one an explicit ProtectedPaths glob names
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $co 'data')
        [IO.File]::WriteAllText((Join-Path $co 'data\ui.json'), "{}`n")
        [IO.File]::WriteAllText((Join-Path $co 'docs.md'), "unrelated`n")
        $r.Unrelated = & $run 'policy-unrelated' @{}
        $r.Explicit = & $run 'policy-explicit' @{ ProtectedPaths = @('data/*.json') }
        $r.ExplicitFolder = & $run 'policy-explicit-folder' @{ ProtectedPaths = @('data/') }
        [IO.File]::Delete((Join-Path $co 'docs.md')); [IO.File]::Delete((Join-Path $co 'data\ui.json'))
        # a configuration that cannot be read stops the run: infrastructure, nothing launched
        [IO.File]::WriteAllText((Join-Path $co 'docs.md'), "unrelated`n")
        $env:AFKMODE_STUB_CONFIG = 'fail'
        $before = @(& $runsOf (& $calls)).Count
        try { $r.Unreadable = & $run 'policy-unreadable' @{}; $r.UnreadableLaunched = @(& $runsOf (& $calls)).Count - $before } finally { $env:AFKMODE_STUB_CONFIG = $null }
        [IO.File]::Delete((Join-Path $co 'docs.md'))
        # the argument forms: ./ and res:// prefixes, a -m module, a folder, an explicit file in the base config
        $pr = Join-Path $root 'policy-forms'
        $null = New-Item -ItemType Directory -Path $pr
        foreach ($a in @(@('init', '-q', '-b', 'main'), @('config', 'user.name', 'Queue Test'), @('config', 'user.email', 'queue@example.invalid'), @('config', 'commit.gpgsign', 'false'), @('config', 'core.autocrlf', 'false'))) { $null = & $git $pr $a }
        foreach ($d in 'a', 'b', 'pkg', 'rules', 'godot', 'other') { $null = New-Item -ItemType Directory -Path (Join-Path $pr $d) }
        foreach ($f in 'a\x.py', 'b\y.py', 'pkg\mod.py', 'rules\r.json', 'godot\pre.gd', 'project.godot', 'other\z.txt') { [IO.File]::WriteAllText((Join-Path $pr $f), "x`n") }
        $null = New-Item -ItemType Directory -Path (Join-Path $pr '.afkmode')
        [IO.File]::WriteAllText((Join-Path $pr '.afkmode\config.yml'), "check:`n  checks:`n    - name: one`n      command: [python, ./a/x.py, --flag=value]`n      inputs: [project.godot]`n    - name: two`n      command: [godot, --script, 'res://godot/pre.gd']`n    - name: three`n      command: [python, -m, pkg.mod]`n    - name: four`n      command: [python, rules]`n")
        $null = & $git $pr @('add', '-A'); $null = & $git $pr @('commit', '-q', '-m', 'base')
        $b0 = [string](& $git $pr @('rev-parse', 'HEAD'))
        $hit = @{}
        foreach ($f in 'a\new.py', 'godot\new.gd', 'pkg\new.py', 'rules\sub\deep.json', 'project.godot', 'other\z.txt', 'b\y.py') {
            $full = Join-Path $pr $f
            $null = New-Item -ItemType Directory -Force -Path (Split-Path $full -Parent)
            [IO.File]::AppendAllText($full, "# t`n")
            $hit[$f] = @(Get-QueueCheckPolicyChanges -RepoRoot $pr -Base $b0 -Gate $gateDef -Program $stub).Count -gt 0
            $null = & $git $pr @('reset', '-q', '--hard'); $null = & $git $pr @('clean', '-q', '-fd')
        }
        $r.Forms = $hit
        [pscustomobject]$r
    }
    Assert-That ($policy.Plain.Passed -and $policy.Unrelated.Passed -and $policy.Provider.Kind -eq 'policy-changed' -and (-not $policy.Provider.Passed) -and (Get-QueueGateFailureClass -Outcome $policy.Provider) -eq 'policy' -and
        $policy.Provider.Detail -match 'tools/run_engine.py' -and @($policy.ProviderPaths) -contains 'tools/run_engine.py' -and $policy.Config.Kind -eq 'policy-changed' -and $policy.Config.Detail -match '\.afkmode/config\.yml') `
        'a change to .afkmode/ or to the folder of a program the base check configuration runs is refused (policy-changed, for the owner); an unrelated change passes'
    Assert-That ($policy.Launched -eq 0 -and $policy.Sibling.Kind -eq 'policy-changed' -and $policy.Sibling.Detail -match 'tools/helper.py') `
        'the refusal happens before any check process starts, and a new file beside the program (a module it imports) is as protected as the program'
    Assert-That ($policy.Explicit.Kind -eq 'policy-changed' -and $policy.Explicit.Detail -match 'data/ui.json' -and $policy.ExplicitFolder.Kind -eq 'policy-changed') `
        "the gate's ProtectedPaths (a glob, a folder) protect the files a check reads"
    Assert-That ($policy.Unreadable.Kind -eq 'check-error' -and (-not $policy.Unreadable.Passed) -and $policy.UnreadableLaunched -eq 0 -and (Get-QueueGateFailureClass -Outcome $policy.Unreadable) -eq 'infra') `
        'a base check configuration that cannot be read stops the run as infrastructure (fail closed), with nothing launched'
    $forms = $policy.Forms
    Assert-That ($forms['a\new.py'] -and $forms['godot\new.gd'] -and $forms['pkg\new.py'] -and $forms['rules\sub\deep.json'] -and (-not $forms['project.godot']) -and (-not $forms['other\z.txt']) -and (-not $forms['b\y.py'])) `
        "./path, res://path, -m module and folder arguments each protect their folder; an input listed in the config (project.godot) and unrelated folders do not ($(($forms.Keys | ForEach-Object { "$_=$($forms[$_])" }) -join ', '))"

    # ---- A task's baseline is forgotten when the task ends ----
    $forgot = & {
        function Invoke-QueueProcessSweep { }
        $a = Initialize-QueueCheckBaseline -Work $co -StateRoot $state -IssueNumber 7020 -BaseSha $base -Gate $gateDef
        $recordA = Join-Path $state ('check-baselines\' + $a.Session + '.json')
        $storedA = Join-Path $stubState ('sessions\' + $a.Session + '.json')
        $had = (Test-Path -LiteralPath $recordA) -and (Test-Path -LiteralPath $storedA)
        $done = @(Remove-QueueCheckBaselines -StateRoot $state -IssueNumber 7020 -Work $co -Command $stub)
        $b = Initialize-QueueCheckBaseline -Work $co -StateRoot $state -IssueNumber 7021 -BaseSha $base -Gate $gateDef
        $recordB = Join-Path $state ('check-baselines\' + $b.Session + '.json')
        $old = Read-QueueJson -Path $recordB
        $old.at = (Get-Date).AddDays(-9).ToString('o')
        Write-QueueJson -Path $recordB -Value $old
        $c = Initialize-QueueCheckBaseline -Work $co -StateRoot $state -IssueNumber 7022 -BaseSha $base -Gate $gateDef
        $swept = @(Remove-QueueCheckBaselines -StateRoot $state -OlderThan (Get-Date).AddDays(-3) -Command $stub)
        [pscustomobject]@{ Had = $had; Done = $done; RecordGone = -not (Test-Path -LiteralPath $recordA); StoredGone = -not (Test-Path -LiteralPath $storedA); Swept = $swept
            OldGone = -not (Test-Path -LiteralPath $recordB); FreshKept = (Test-Path -LiteralPath (Join-Path $state ('check-baselines\' + $c.Session + '.json'))); SessionB = $b.Session }
    }
    Assert-That ($forgot.Had -and @($forgot.Done).Count -eq 1 -and $forgot.RecordGone -and $forgot.StoredGone) 'a task that ends without a kept worktree has its check session and baseline record deleted (afkmode check forget)'
    Assert-That (@($forgot.Swept) -contains $forgot.SessionB -and $forgot.OldGone -and $forgot.FreshKept) 'the hourly sweep removes a stale baseline and leaves a recent one'

    # ---- Whole tasks through the real host: completion, fast-forward publication, attempt limit ----
    $env:AGENT_QUEUE_FAKE_GITHUB = Join-Path $root 'gh'
    $env:AGENT_QUEUE_RUNNER = Join-Path $QueueDir 'tests\Stub-AgentRunner.ps1'
    $env:AGENT_QUEUE_DISABLE_LIVE_REFINEMENT = '1'
    $meta = { param([string]$Extra = '') "``````yaml`nqueue_schema: 1`npriority: 5`ndifficulty: low`nrun_tests: false`ntarget_branch: main`n``````n$Extra" }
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
    $remoteTip = { (& $git $co @('ls-remote', 'origin', 'refs/heads/main')).Split("`t")[0] }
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
        $task = {
            param([int]$N, [string]$Sequence, [int]$Rounds = 0, [int]$MaxAttempts = 2, [bool]$WithImport = $false)
            New-QueueFakeIssue -Number $N -Title "[agent-task] project check scenario $N" -Body (& $meta "STUB_SEQUENCE: $Sequence")
            $callsBefore = @(& $calls).Count
            $tipBefore = & $remoteTip
            $outcome = Invoke-QueueTask -RepoRoot $co -Repository 'owner/repo' -Config (& $hostCfg $MaxAttempts $WithImport) -IssueNumber $N -Worktree -StateRoot $state -AccountPin 'codex:test' -MaxFixRounds $Rounds -RunId ("20261206-130000-{0}aa" -f $N) -StartBranch 'main'
            $mine = @(@(& $calls) | Select-Object -Skip $callsBefore)
            [pscustomobject]@{ Outcome = $outcome; Calls = $mine; TipBefore = $tipBefore; TipAfter = (& $remoteTip); Labels = @(Get-LabelNames -Issue (Get-QueueIssue -Repository 'owner/repo' -Number $N)); Attempts = $(
                    $counter = Join-Path $co ".agent-scratch\stub-attempts-$N.txt"; if (Test-Path -LiteralPath $counter) { [int]([IO.File]::ReadAllText($counter)) } else { 0 }) }
        }
        [pscustomobject]@{
            Clean = (& $task 7101 'finish')
            Fixed = (& $task 7102 'violate,clean' 2)
            Spent = (& $task 7103 'violate,violate,violate,violate' 3 1)
            Refused = (& $task 7104 'commit-violate' 0)
            Forward = (& $task 7105 'commit-clean' 0)
            Integrated = (& $task 7106 'advance' 0)
            FixAtPublication = (& $task 7107 'commit-violate,commit-fix' 2)
            SharedLimit = (& $task 7108 'violate,commit-violate,commit-violate' 3 1)
            PolicyConfig = (& $task 7109 'edit-config' 0)
            PolicyProvider = (& $task 7110 'edit-provider' 0)
            PolicyPublication = (& $task 7111 'commit-edit-config' 0)
            Infra = $(
                $env:AFKMODE_STUB_MODE = 'error'
                try { & $task 7112 'finish' 2 } finally { $env:AFKMODE_STUB_MODE = $null })
            RequiresDirty = (& $task 7113 'finish' 0 2 $true)
            RequiresForward = (& $task 7114 'commit-clean' 0 2 $true)
            MergedBaseline = (& $task 7115 'advance-commit-violate,clean' 2)
        }
    }
    $c = $flow.Clean
    Assert-That ($c.Outcome.Outcome -eq 'done' -and $c.TipAfter -ne $c.TipBefore -and $c.Labels -contains 'agent:done' -and @($c.Calls | Where-Object { $_ -match '^check snapshot .* --session queue-7101-' }).Count -eq 1 -and
        @(& $runsOf $c.Calls).Count -eq 2 -and (@(& $runsOf $c.Calls)[0]) -match '--session queue-7101-' -and (@(& $runsOf $c.Calls)[1]) -match '--base [0-9a-f]{40}$') `
        "a clean run_tests: false task is checked against its snapshot, then once for real against the upstream it lands on (a pass against the snapshot is not reused for it), and publishes ($($c.Outcome.Outcome): $($c.Outcome.Reason))"
    Assert-That ((@(& $comments 7101 'Project check passed')).Count -ge 1 -and (@(& $comments 7101 '1 existing finding\(s\) not blocking')).Count -ge 1) 'the step comment on the issue reports the pass and the debt that did not block'
    $f = $flow.Fixed
    $fixedText = (@(& $comments 7102 'FAIL stub: viol-7102\.txt:1') | Select-Object -First 1)
    Assert-That ($f.Outcome.Outcome -eq 'done' -and $f.Attempts -eq 2 -and $f.TipAfter -ne $f.TipBefore -and $null -ne $fixedText -and @(& $runsOf $f.Calls).Count -eq 3 -and
        (@($f.Calls | Where-Object { $_ -match '^check snapshot ' }).Count -eq 1) -and ([string]$fixedText.body) -match 'project check blocks this change') `
        "a violating change is blocked before it is committed and goes back to the worker with the finding; the repaired change publishes ($($f.Outcome.Outcome): $($f.Outcome.Reason))"
    $s = $flow.Spent
    Assert-That ($s.Outcome.Outcome -eq 'blocked' -and $s.Attempts -eq 2 -and $s.TipAfter -eq $s.TipBefore -and $s.Labels -contains 'agent:source-failed' -and @(& $runsOf $s.Calls).Count -eq 2) `
        "the attempt limit holds: with MaxAttempts 1 the worker is sent back once, the second failure is parked as agent:source-failed and nothing is published ($($s.Outcome.Outcome): $($s.Outcome.Reason); worker runs $($s.Attempts))"
    $r = $flow.Refused
    Assert-That ($r.Outcome.Outcome -eq 'blocked' -and $r.Labels -contains 'agent:source-failed' -and $r.Labels -notcontains 'agent:ready' -and $r.TipAfter -eq $r.TipBefore -and @(& $runsOf $r.Calls).Count -eq 1 -and (@(& $runsOf $r.Calls)[0]) -match '--base ' -and
        (@(& $comments 7104 'Publication gate .Project checks. failed')).Count -ge 1 -and @(& $comments 7104 'agent-queue-preserved branch=agent-recovery/7104/').Count -ge 1) `
        "a fast-forward with run_tests: false that the worker committed itself is still gated against the upstream, refused on a finding, kept on a recovery ref and nothing is pushed ($($r.Outcome.Outcome): $($r.Outcome.Reason))"
    $w = $flow.Forward
    Assert-That ($w.Outcome.Outcome -eq 'done' -and $w.TipAfter -ne $w.TipBefore -and @(& $runsOf $w.Calls).Count -eq 1 -and (@(& $runsOf $w.Calls)[0]) -match '--base ' -and @($w.Calls | Where-Object { $_ -match '^check snapshot ' }).Count -eq 1) `
        "a clean fast-forward with run_tests: false is checked at publication (one run against the upstream) and published ($($w.Outcome.Outcome): $($w.Outcome.Reason))"
    $i6 = $flow.Integrated
    $upstreamOfMerge = & $git $co @('rev-parse', ($i6.TipAfter + '^2'))
    Assert-That ($i6.Outcome.Outcome -eq 'done' -and $i6.TipAfter -ne $i6.TipBefore -and @(& $runsOf $i6.Calls).Count -eq 2 -and (@(& $runsOf $i6.Calls)[0]) -match '--session ' -and (@(& $runsOf $i6.Calls)[1]) -match ('--base ' + $upstreamOfMerge + '$')) `
        "when upstream moved, the integrated candidate is checked against that upstream (not reused from the snapshot run), and another task's finding in it is debt, not this task's ($($i6.Outcome.Outcome): $($i6.Outcome.Reason))"
    $i7 = $flow.FixAtPublication
    Assert-That ($i7.Outcome.Outcome -eq 'done' -and $i7.Attempts -eq 2 -and @(& $runsOf $i7.Calls).Count -eq 2 -and (@(& $runsOf $i7.Calls | Where-Object { $_ -match '--base ' }).Count -eq 2) -and $i7.TipAfter -ne $i7.TipBefore) `
        "a project check that fails on the fast-forward at publication sends the worker back (a fix round counted against the shared limit); the repaired commit publishes ($($i7.Outcome.Outcome): $($i7.Outcome.Reason))"
    $i8 = $flow.SharedLimit
    Assert-That ($i8.Outcome.Outcome -eq 'blocked' -and $i8.Attempts -eq 2 -and $i8.Labels -contains 'agent:source-failed' -and $i8.Labels -notcontains 'agent:ready' -and $i8.TipAfter -eq $i8.TipBefore) `
        "completion and publication share the check's attempt limit: one fix round at completion leaves none at publication, and the failure parks as agent:source-failed without a release ($($i8.Outcome.Outcome): $($i8.Outcome.Reason); worker runs $($i8.Attempts))"
    foreach ($pair in @(@($flow.PolicyConfig, 7109, 'completion'), @($flow.PolicyProvider, 7110, 'completion'), @($flow.PolicyPublication, 7111, 'publication'))) {
        $t = $pair[0]
        Assert-That ($t.Outcome.Outcome -eq 'blocked' -and $t.Labels -contains 'agent:blocked' -and $t.Labels -notcontains 'agent:ready' -and $t.Labels -notcontains 'agent:source-failed' -and $t.TipAfter -eq $t.TipBefore -and $t.Attempts -eq 1 -and
            (@(& $comments $pair[1] "own policy changed|changed the project check's own policy")).Count -ge 1) `
            ("a task that changes the check's own policy parks for the owner at $($pair[2]) (agent:blocked, no fix round, nothing published) ($($t.Outcome.Outcome): $($t.Outcome.Reason))")
    }
    $inf = $flow.Infra
    Assert-That ($inf.Outcome.Outcome -eq 'blocked' -and $inf.Labels -contains 'agent:infra-blocked' -and $inf.Attempts -eq 1 -and $inf.TipAfter -eq $inf.TipBefore -and @(& $runsOf $inf.Calls).Count -eq 1) `
        "a check that cannot run (exit 2) parks the task as agent:infra-blocked with no fix round and nothing published ($($inf.Outcome.Outcome): $($inf.Outcome.Reason))"
    $order = { param($t) @($t.Calls | ForEach-Object { if ($_ -eq 'import') { 'import' } elseif ($_ -match '^check run ') { 'run' } }) -join ',' }
    $rd = $flow.RequiresDirty
    $rf = $flow.RequiresForward
    Assert-That ($rd.Outcome.Outcome -eq 'done' -and (& $order $rd) -eq 'import,run,run' -and $rf.Outcome.Outcome -eq 'done' -and (& $order $rf) -eq 'import,run') `
        "the gate a check Requires runs first, with run_tests: false, at completion and on a fast-forward, and is reused instead of run twice (completion: $(& $order $rd); fast-forward: $(& $order $rf); $($rd.Outcome.Outcome), $($rf.Outcome.Outcome))"
    $mb = $flow.MergedBaseline
    $mbRuns = @(& $runsOf $mb.Calls)
    $landed = [string](& $git $remote @('log', '-1', '--format=%H', '--grep', 'during #7115', 'main'))
    Assert-That ($mb.Outcome.Outcome -eq 'done' -and $mb.Attempts -eq 2 -and $mbRuns.Count -ge 2 -and $mbRuns[0] -match '--base ' -and $mbRuns[1] -match '--base [0-9a-f]{40}$' -and ($mbRuns[1] -replace '^.*--base ', '') -ceq $landed -and $landed.Length -eq 40 -and $mbRuns[1] -notmatch '--session') `
        "once the worktree holds a merge with upstream, the checks of the fix round compare with that upstream (the commit another task landed), not with the pre-merge snapshot ($($mb.Outcome.Outcome): $($mb.Outcome.Reason); $($mbRuns -join ' / '))"
    $snapshotFirst = $true
    foreach ($t in @($flow.Clean, $flow.Fixed, $flow.Spent, $flow.Refused, $flow.Forward)) {
        $i = [array]::FindIndex([string[]]@($t.Calls), [Predicate[string]]{ param($l) $l -match '^check snapshot ' })
        $j = [array]::FindIndex([string[]]@($t.Calls), [Predicate[string]]{ param($l) $l -match '^check run ' })
        if ($i -lt 0 -or ($j -ge 0 -and $i -gt $j)) { $snapshotFirst = $false }
    }
    Assert-That $snapshotFirst 'the snapshot is taken before the first check of every task'
}
finally {
    foreach ($name in $prior.Keys) { [Environment]::SetEnvironmentVariable($name, $prior[$name]) }
}
}
