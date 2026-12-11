param([Parameter(Mandatory)][string]$QueueDir, [Parameter(Mandatory)][string]$Scratch)

# What being shared by several projects adds: the engine API check, shared account state, engine repairs
# filed in another repository, and the pinned launcher (rollback, origin/main only, latest engine, stale settings).

Write-Host 'Shared engine: projects'
$engineDir = [IO.Path]::GetFullPath((Join-Path $QueueDir '..\..'))
$root = Join-Path $Scratch 'engine'
$utf8 = [Text.UTF8Encoding]::new($false)
# The startup check resolves its own project through afkmode: the fixture's pre-resolved settings must not leak in.
$saved = Set-QueueEnvironment @{ AGENT_QUEUE_PROJECT_ROOT = $null; AGENT_QUEUE_SHARED_STATE = $null; AGENT_QUEUE_CONFIG_JSON = $null; AGENT_QUEUE_CONFIG_JSON_ROOT = $null }
$projectConfig = @'
queue:
  Project: { Name: ProjectA, EngineApi: 2, MarkerPrefix: project-a-queue }
  Accounts:
    - { Provider: claude, Name: main, Home: "~/.example-main" }
  Gates:
    - { Name: Check, Scope: game, Command: powershell.exe, Arguments: [-NoProfile], TimeoutMinutes: 1 }
'@
$savedPath = $env:PATH
try {
    $apiProject = Join-Path $root 'api'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $apiProject '.afkmode')
    [IO.File]::WriteAllText((Join-Path $apiProject '.afkmode\config.yml'), $projectConfig, $utf8)
    $env:AGENT_QUEUE_PROJECT_ROOT = $apiProject
    $startup = Invoke-TestNative powershell.exe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $QueueDir 'Test-EngineStartup.ps1'))
    $env:AGENT_QUEUE_PROJECT_ROOT = $null
    Assert-That ($startup.ExitCode -eq 1 -and $startup.Output -match 'needs engine API 2') 'the startup check loads the engine and refuses a project that needs another engine API'

    Write-Host 'Shared engine: account state'
    $env:AGENT_QUEUE_SHARED_STATE = Join-Path $root 'shared'
    $a = Join-Path $root 'state-a'; $b = Join-Path $root 'state-b'
    foreach ($s in $a, $b) {
        $null = New-Item -ItemType Directory -Force -Path $s
        Register-QueueStateRoot -StateRoot $s
    }
    function Get-QueueSlotRecords { param($StateRoot) if ($StateRoot -eq $b) { [pscustomobject]@{ run_id = 'r'; phase = 'agent'; account = 'codex:x' } } }
    function Test-QueueSlotAlive { param($Record) $true }
    Assert-That ((Get-QueueInFlightAccounts -StateRoot $a)['codex:x'] -eq 1) 'a run of one game counts against the account in the other'
    . (Join-Path $QueueDir 'AgentQueue.Slots.ps1')
    function Get-QueueEngineCheckout { '' }
    $env:AGENT_QUEUE_SHARED_STATE = $null

    Write-Host 'Shared engine: repairs'
    $repairConfig = @{ Repair = @{ Enabled = $true; MaxOpen = 1; EngineRepository = 'owner/engine' } }
    $durable = Join-Path $root 'durable'
    $null = New-Item -ItemType Directory -Force -Path $durable
    $file = { param($repository, $signature)
        New-QueueRepairIssue -Repository $repository -StateRoot $durable -Title 'x' -Body 'b' -Signature $signature -Affected @(7) -Config $repairConfig -RepairTarget 'engine' -RepairFile 'AgentQueue.Task.ps1' }
    $first = & $file 'owner/one' 'sig'
    $prefixBefore = $script:QueueMarkerPrefix
    $script:QueueMarkerPrefix = 'other-queue'
    $second = & $file 'owner/two' 'sig'
    $script:QueueMarkerPrefix = $prefixBefore
    $capped = & $file 'owner/two' 'sig2'
    Assert-That ($first.State -eq 'filed' -and $first.Repository -eq 'owner/engine' -and $second.State -eq 'existing' -and $second.Number -eq $first.Number -and $capped.Number -eq 0) 'two projects share one engine repair, and the cap holds'
    $engineIssue = Invoke-QueueInRepository -Repository 'owner/engine' -HomeRepository 'owner/one' -Action { Get-QueueIssue -Repository 'owner/engine' -Number $first.Number }
    Assert-That ((Get-LabelNames -Issue $engineIssue) -notcontains 'agent:ready') 'an engine repair is filed for a person: no label that makes a queue pick it up'

    Write-Host 'Shared engine: pinned launcher'
    $engRepo = Join-Path $root 'engine-repo'
    $eng = Join-Path $engRepo 'queue'
    $q = Join-Path $eng 'tools\queue'
    $null = New-Item -ItemType Directory -Force -Path $q
    Copy-Item -LiteralPath (Join-Path $engineDir 'Launch-AgentQueue.ps1') -Destination $eng
    Copy-Item -LiteralPath (Join-Path $QueueDir 'AgentQueue.GitHubAuth.ps1') -Destination $q
    Copy-Item -LiteralPath (Join-Path $QueueDir 'AgentQueue.Config.ps1') -Destination $q
    Copy-Item -LiteralPath (Join-Path $QueueDir 'AgentQueue.NativeArguments.ps1') -Destination $q
    Copy-Item -LiteralPath (Join-Path $QueueDir 'queue.defaults.psd1') -Destination $q
    $git = { $r = Invoke-TestNative git (@('-C', $engRepo, '-c', 'user.name=t', '-c', 'user.email=t@t') + $args); if ($r.ExitCode -ne 0) { throw $r.Output }; $r.Output.Trim() }
    $null = Invoke-TestNative git @('init', '-q', '-b', 'main', $engRepo)
    # The engine's origin: a local bare repository, so the launcher's fetch of the latest engine is real.
    $engOrigin = Join-Path $root 'engine-origin.git'
    $null = Invoke-TestNative git @('init', '-q', '--bare', '-b', 'main', $engOrigin)
    $null = & $git remote add origin $engOrigin
    $commit = {
        param([string]$Label, [int]$CheckExit, [switch]$Local)
        [IO.File]::WriteAllText((Join-Path $q 'Test-EngineStartup.ps1'), "exit $CheckExit")
        [IO.File]::WriteAllText((Join-Path $q 'START_AGENT_QUEUE.cmd'), "@echo off`r`necho RAN-$Label %*`r`necho CFGROOT=%AGENT_QUEUE_CONFIG_JSON_ROOT%`r`nif exist ""%AGENT_QUEUE_CONFIG_JSON%"" (echo CFGEXISTS=yes) else (echo CFGEXISTS=no)`r`necho $Label>""%AGENT_QUEUE_STARTED_FILE%""`r`nexit /b 0`r`n")
        $null = & $git add -A; $null = & $git commit -q -m $Label
        $sha = & $git rev-parse HEAD
        if (-not $Local) { $null = & $git push -q origin HEAD:main; $null = & $git update-ref refs/remotes/origin/main $sha }
        $sha
    }
    $broken = & $commit 'broken' 1
    $one = & $commit 'one' 0
    $unpushed = & $commit 'unpushed' 0 -Local
    $null = & $git reset -q --hard $one
    $null = & $git update-ref refs/remotes/origin/main $broken   # this machine has not seen 'one' yet: only the launcher's fetch finds it
    $project = Join-Path $root 'some project'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $project '.afkmode')
    # The project is its own git checkout behind a local bare origin (the launcher compares its settings with the
    # remote before a start); every settings change is committed and pushed, so a start finds them current.
    $projectOrigin = Join-Path $root 'project-origin.git'
    $pgit = { param([string[]]$A) $r = Invoke-TestNative git (@('-C', $project, '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false') + $A); if ($r.ExitCode -ne 0) { throw $r.Output }; $r.Output.Trim() }
    $null = Invoke-TestNative git @('init', '-q', '--bare', '-b', 'main', $projectOrigin)
    $null = Invoke-TestNative git @('init', '-q', '-b', 'main', $project)
    $null = & $pgit @('remote', 'add', 'origin', $projectOrigin)
    $setPin = { param([string]$Pin)
        [IO.File]::WriteAllText((Join-Path $project '.afkmode\config.yml'), "queue:`n  Engine:`n    Checkout: '$engRepo'`n    Pin: `"$Pin`"`n", $utf8)
        $null = & $pgit @('add', '-A', '.afkmode'); $null = & $pgit @('commit', '-q', '--allow-empty', '-m', 'settings'); $null = & $pgit @('push', '-q', 'origin', 'main') }
    & $setPin ''
    $env:AGENT_QUEUE_SHARED_STATE = Join-Path $root 'shared'
    $launchIn = { param([string]$Dir, [string[]]$More = @())
        Invoke-TestNative powershell.exe (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $eng 'Launch-AgentQueue.ps1'), '-Project', $Dir) + $More) -Seconds 60 }
    $copies = Join-Path $project '.agent-run\engine'
    $lastGood = { [IO.File]::ReadAllText((Join-Path $copies 'last-good')).Trim() }
    $alone = & $launchIn $project @('-Pin', $broken)
    Assert-That ($alone.ExitCode -ne 0 -and -not $alone.Output.Contains('RAN-') -and ($alone.Output -replace '\s+', ' ').Contains('no earlier engine')) 'with no earlier engine a failed check runs nothing and says so'
    $auto = & $launchIn $project @('/once', '/poll:60')
    Assert-That ($auto.ExitCode -eq 0 -and $auto.Output.Contains('RAN-one /once /poll:60') -and (& $lastGood) -eq $one -and $auto.Output -match 'CFGEXISTS=yes' -and $auto.Output.Contains('CFGROOT=' + $project) -and
        @(Get-ChildItem -LiteralPath $copies -Filter 'settings-*.json' -ErrorAction SilentlyContinue).Count -eq 0) 'with no pin a start fetches and runs the latest origin/main with its run''s settings file, which becomes last-good, and the settings file is removed when it ends'
    $back = & $launchIn $project @('-Pin', $broken)
    Assert-That ($back.ExitCode -eq 0 -and $back.Output.Contains('ENGINE ROLLBACK') -and $back.Output.Contains('RAN-one')) 'a failed startup check falls back to the last good engine'
    $away = & $launchIn $project @('-Pin', $unpushed)
    Assert-That ($away.Output.Contains('not on origin/main') -and -not $away.Output.Contains('RAN-unpushed') -and $away.Output.Contains('RAN-one')) 'a commit that is not on origin/main never runs'

    # Stale project settings: a clone that is behind its origin's settings is refused at a start.
    $staleProject = Join-Path $root 'stale project'
    $null = Invoke-TestNative git @('clone', '-q', $projectOrigin, $staleProject)
    & $setPin $one   # the origin moves on; the clone does not
    $refused = & $launchIn $staleProject @('-Pin', $one, '/once')
    Assert-That ($refused.ExitCode -ne 0 -and -not $refused.Output.Contains('RAN-') -and ($refused.Output -replace '\s+', ' ') -match 'differ from origin/main') 'a start on settings behind the remote is refused with a non-zero exit and runs nothing'
}
finally { $env:PATH = $savedPath; $null = Set-QueueEnvironment $saved }
