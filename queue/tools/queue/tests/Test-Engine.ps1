param([Parameter(Mandatory)][string]$QueueDir, [Parameter(Mandatory)][string]$Scratch)

# What being shared by several projects adds: layered config, project identity, hooks, shared account
# state, the path fence, engine repairs filed in another repository, and the pinned launcher's rollback.

Write-Host 'Shared engine: projects'
$engineDir = [IO.Path]::GetFullPath((Join-Path $QueueDir '..\..'))
$root = Join-Path $Scratch 'engine'
$utf8 = [Text.UTF8Encoding]::new($false)
# Each probe resolves its own project through afkmode: the fixture's pre-resolved settings must not leak in.
$saved = Set-QueueEnvironment @{ AGENT_QUEUE_PROJECT_ROOT = $null; AGENT_QUEUE_SHARED_STATE = $null; AGENT_QUEUE_CONFIG_JSON = $null; AGENT_QUEUE_CONFIG_JSON_ROOT = $null }
# Two projects of one engine: one with a host artifact (hooks beside its settings), one bound to a repository
# with its own model tiers and refusals. Their settings are the `queue:` section of .afkmode/config.yml.
$projectConfigs = [ordered]@{
    ProjectA = @'
queue:
  Project: { Name: ProjectA, EngineApi: 1, MarkerPrefix: project-a-queue }
  TrustedAuthors: [owner-a]
  Repair: { Enabled: true, MaxOpen: 2, EngineRepository: example/engine }
  MapProof: { Enabled: true, Artifact: data/levels/levels.json, InputPaths: [src/sim/] }
  Accounts:
    - { Provider: claude, Name: main, Home: "~/.example-main" }
  Gates:
    - { Name: Check, Scope: game, Command: powershell.exe, Arguments: [-NoProfile], TimeoutMinutes: 1 }
'@
    ProjectB = @'
queue:
  Project: { Name: ProjectB, EngineApi: 1, MarkerPrefix: project-b-queue, RefusedCommands: '(?i)\bgodot\b', RefusedGateCommands: '(?i)^godot' }
  Repository: example/b
  DefaultBranch: main
  WorkerDeniedPaths: ["~/.ssh", "{checkout}/private"]
  Models:
    claude:
      low: { Model: example-low, Effort: medium }
      high: { Model: example-high, Effort: high }
      modeling: { Model: example-modeling, Effort: high }
  Accounts:
    - { Provider: claude, Name: main, Home: "~/.example-main" }
  Gates:
    - { Name: Queue checks, Scope: queue, Command: powershell.exe, Arguments: [-NoProfile], TimeoutMinutes: 1 }
'@
}
$projectCopy = {
    param([string]$Name, [string]$To)
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $To '.afkmode'), (Join-Path $To 'tools\queue')
    [IO.File]::WriteAllText((Join-Path $To '.afkmode\config.yml'), $projectConfigs[$Name], $utf8)
    if ($Name -eq 'ProjectA') { Copy-Item -LiteralPath (Join-Path $engineDir 'tests\fixtures\artifact\queue.hooks.ps1') -Destination (Join-Path $To 'tools\queue') }
}
$probe = @'
param([string]$QueueDir)
Set-StrictMode -Version Latest; $ErrorActionPreference = 'Stop'
foreach ($m in 'Common', 'Accounts', 'Git', 'LiveRefinement', 'Task', 'Process') { . (Join-Path $QueueDir "AgentQueue.$m.ps1") }
$c = Get-QueueConfig
Write-Output ([ordered]@{ name = $script:QueueProject.Name; prefix = $script:QueueMarkerPrefix; gates = @($c.Gates | ForEach-Object { $_.Name })
    allowed = @($script:QueueProject.AllowedPaths); modeling = [bool]$c.Models.claude.ContainsKey('modeling'); authors = @($c.TrustedAuthors)
    artifact = [bool](Get-QueueHostArtifactSettings -Config $c).Enabled; engine = [string]$c.Repair.EngineRepository
    refused = [string]$env:AGENT_QUEUE_REFUSED_COMMANDS; repo = [string]$(if ($c.ContainsKey('Repository')) { $c.Repository } else { '' })
    denied = @(Get-QueueWorkerDeniedPaths -Config $c -Checkout 'C:\example').Count; gateRefusal = [string]$script:QueueProject.RefusedGateCommands } | ConvertTo-Json -Compress)
'@
$null = New-Item -ItemType Directory -Force -Path $root
$probePath = Join-Path $root 'probe.ps1'
[IO.File]::WriteAllText($probePath, $probe, $utf8)
$seen = @{}
$savedPath = $env:PATH
try {
    foreach ($name in $projectConfigs.Keys) {
        $project = Join-Path $root $name
        & $projectCopy $name $project
        $env:AGENT_QUEUE_PROJECT_ROOT = $project
        $check = Invoke-TestNative powershell.exe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $QueueDir 'Test-EngineStartup.ps1'))
        Assert-That ($check.ExitCode -eq 0) "${name}: startup check ($($check.Output.Trim()))"
        $out = Invoke-TestNative powershell.exe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $probePath, '-QueueDir', $QueueDir)
        try { $seen[$name] = $out.Output | ConvertFrom-Json } catch { Assert-That $false "${name}: probe ($($out.Output))" }
    }
    Assert-That ($seen.ProjectA.prefix -eq 'project-a-queue' -and $seen.ProjectB.prefix -eq 'project-b-queue') 'each project keeps its issue markers'
    Assert-That ($seen.ProjectA.artifact -and -not $seen.ProjectB.artifact) 'only the project with host-artifact hooks has the map proof'
    Assert-That ($seen.ProjectB.modeling -and @($seen.ProjectB.authors).Count -eq 0 -and $seen.ProjectB.refused -match 'godot') 'a project keeps its own model tiers, authors and refused commands'
    Assert-That (@($seen.ProjectA.gates) -notcontains 'Queue checks' -and $seen.ProjectA.engine -eq 'example/engine' -and -not $seen.ProjectA.repo) 'an unbound project knows where engine repairs go'
    Assert-That ($seen.ProjectB.repo -eq 'example/b' -and $seen.ProjectB.denied -eq 2 -and $seen.ProjectB.gateRefusal -match 'godot' -and -not $seen.ProjectB.engine -and @($seen.ProjectB.allowed).Count -eq 0) 'a bound project carries its repository, denied paths and gate refusals, and has no engine repository unless it sets one'

    $bad = Join-Path $root 'bad'
    & $projectCopy 'ProjectA' $bad
    $badConfig = Join-Path $bad '.afkmode\config.yml'
    $good = [IO.File]::ReadAllText($badConfig)
    $env:AGENT_QUEUE_PROJECT_ROOT = $bad
    $refused = foreach ($text in $good.Replace('EngineApi: 1', 'EngineApi: 2'), $good.Replace('EngineApi: 1', 'Surprise: 1'), $good.Replace('project-a-queue', 'Bad Prefix')) {
        [IO.File]::WriteAllText($badConfig, $text, $utf8)
        (Invoke-TestNative powershell.exe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $QueueDir 'Test-EngineStartup.ps1'))).ExitCode
    }
    Assert-That ((@($refused) -join ',') -eq '1,1,1') 'another engine API, an unknown setting and an unsafe marker are refused'
    $env:AGENT_QUEUE_PROJECT_ROOT = $null
    $noCommand = Join-Path $root 'no-afkmode'
    $null = New-Item -ItemType Directory -Force -Path $noCommand
    $env:AGENT_QUEUE_PROJECT_ROOT = $bad
    $env:PATH = $noCommand + ';' + (@($env:PATH -split ';' | Where-Object { $_ -and -not (Test-Path -LiteralPath (Join-Path $_ 'afkmode.exe')) -and -not (Test-Path -LiteralPath (Join-Path $_ 'afkmode.cmd')) }) -join ';')
    $closed = Invoke-TestNative powershell.exe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $QueueDir 'Test-EngineStartup.ps1'))
    $env:PATH = $savedPath
    $env:AGENT_QUEUE_PROJECT_ROOT = $null
    Assert-That ($closed.ExitCode -eq 1 -and $closed.Output -match "'afkmode' command was not found") 'without the afkmode command the engine fails closed and says what to install'

    Write-Host 'Shared engine: account state'
    $env:AGENT_QUEUE_PROJECT_ROOT = $null
    $env:AGENT_QUEUE_SHARED_STATE = Join-Path $root 'shared'
    $a = Join-Path $root 'state-a'; $b = Join-Path $root 'state-b'
    foreach ($s in $a, $b) {
        $null = New-Item -ItemType Directory -Force -Path $s
        Register-QueueStateRoot -StateRoot $s
    }
    Assert-That ((Get-QueueAccountStateRoot -RunRoot $a) -eq (Get-QueueAccountStateRoot -RunRoot $b) -and @(Get-QueueKnownStateRoots -StateRoot $a).Count -eq 2) 'two projects share one account state and know each other'
    function Get-QueueSlotRecords { param($StateRoot) if ($StateRoot -eq $b) { [pscustomobject]@{ run_id = 'r'; phase = 'agent'; account = 'codex:x' } } }
    function Test-QueueSlotAlive { param($Record) $true }
    Assert-That ((Get-QueueInFlightAccounts -StateRoot $a)['codex:x'] -eq 1) 'a run of one game counts against the account in the other'
    . (Join-Path $QueueDir 'AgentQueue.Slots.ps1')
    function Get-QueueEngineCheckout { $holdRepo }
    $env:AGENT_QUEUE_SHARED_STATE = $null

    Write-Host 'Shared engine: repairs'
    $repairConfig = @{ Repair = @{ Enabled = $true; MaxOpen = 1; EngineRepository = 'owner/engine' } }
    $durable = Join-Path $root 'durable'
    $null = New-Item -ItemType Directory -Force -Path $durable
    $file = { param($repository, $signature, $target, $config = $repairConfig)
        New-QueueRepairIssue -Repository $repository -StateRoot $durable -Title 'x' -Body 'b' -Signature $signature -Affected @(7) -Config $config -RepairTarget $target -RepairFile 'AgentQueue.Task.ps1' }
    $first = & $file 'owner/one' 'sig' 'engine'
    $prefixBefore = $script:QueueMarkerPrefix
    $script:QueueMarkerPrefix = 'other-queue'
    $second = & $file 'owner/two' 'sig' 'engine'
    $script:QueueMarkerPrefix = $prefixBefore
    $capped = & $file 'owner/two' 'sig2' 'engine'
    $game = & $file 'owner/one' 'sig' 'game'
    Assert-That ($first.State -eq 'filed' -and $first.Repository -eq 'owner/engine' -and $second.State -eq 'existing' -and $second.Number -eq $first.Number) 'two projects share one engine repair'
    Assert-That ($capped.Number -eq 0 -and $game.State -eq 'filed' -and $game.Repository -eq 'owner/one') 'the cap counts per repository; a project fault stays in the project'
    $enginePath = Join-Path $env:AGENT_QUEUE_FAKE_GITHUB 'owner_engine'
    $engineIssue = Invoke-QueueInRepository -Repository 'owner/engine' -HomeRepository 'owner/one' -Action { Get-QueueIssue -Repository 'owner/engine' -Number $first.Number }
    $body = [string]$engineIssue.body
    Assert-That ((Test-Path -LiteralPath $enginePath) -and $body.Contains('Tasks held until this lands: 1') -and -not $body.Contains('owner/one') -and $body.Contains('Change only the shared queue engine')) 'the engine repair counts the held tasks without naming a project repository, and limits its scope to the engine'
    Assert-That ((Get-LabelNames -Issue $engineIssue) -notcontains 'agent:ready') 'an engine repair is filed for a person: no label that makes a queue pick it up'
    $auto = & $file 'owner/one' 'sig-auto' 'engine' @{ Repair = @{ Enabled = $true; MaxOpen = 3; EngineRepository = 'owner/engine'; EngineAutoQueue = $true } }
    $autoIssue = Invoke-QueueInRepository -Repository 'owner/engine' -HomeRepository 'owner/one' -Action { Get-QueueIssue -Repository 'owner/engine' -Number $auto.Number }
    Assert-That ($auto.State -eq 'filed' -and (Get-LabelNames -Issue $autoIssue) -contains 'agent:ready') 'Repair.EngineAutoQueue makes the engine repair claimable like any task'
    $none = & $file 'owner/one' 'sig-none' 'engine' @{ Repair = @{ Enabled = $true; MaxOpen = 1 } }
    Assert-That ($none.Number -eq 0 -and $none.State -match 'EngineRepository') 'without Repair.EngineRepository an engine fault is not filed anywhere (the caller parks the task)'

    # The engine commits a hold is compared by: real ones in a throwaway checkout (c2 descends from c1).
    $holdRepo = Join-Path $root 'hold-engine'
    $null = New-Item -ItemType Directory -Force -Path $holdRepo
    $holdGit = { $r = Invoke-TestNative git (@('-C', $holdRepo, '-c', 'user.name=t', '-c', 'user.email=t@t') + $args); if ($r.ExitCode -ne 0) { throw $r.Output }; $r.Output.Trim() }
    $null = & $holdGit init -q -b main
    $null = & $holdGit commit -q --allow-empty -m one; $c1 = & $holdGit rev-parse HEAD
    $null = & $holdGit commit -q --allow-empty -m two; $c2 = & $holdGit rev-parse HEAD
    $snapshotNow = [pscustomobject]@{ commit = $c1; hash = 'h' }
    . (Join-Path $QueueDir 'AgentQueue.Slots.ps1')
    function Get-QueueEngineCheckout { $holdRepo }
    function Get-QueueEngineSnapshot { $snapshotNow }
    Set-QueueHold -StateRoot $durable -IssueNumber 7 -RepairIssue $first.Number -RepairRepository 'owner/engine' -Reason 'sig'
    $when = Get-Date '2026-12-01 12:00'
    $close = { param($reason) Invoke-QueueInRepository -Repository 'owner/engine' -HomeRepository 'owner/one' -Action {
            Update-QueueFakeIssue -Number $first.Number -Action { param($i) $i.state = 'CLOSED'
                $i | Add-Member -NotePropertyName closedAt -NotePropertyValue ($when.ToString('o')) -Force
                $i | Add-Member -NotePropertyName stateReason -NotePropertyValue $reason -Force } } }
    $poll = { @(Update-QueueHolds -StateRoot $durable -Repository 'owner/one' -WatcherStarted $when.AddHours(1)) }
    $open = @(& $poll)
    & $close 'COMPLETED'
    $sameEngine = @(& $poll)
    $snapshotNow = [pscustomobject]@{ commit = $c2; hash = 'h2' }
    $newEngine = @(& $poll)
    Assert-That ($open.Count -eq 0 -and $sameEngine.Count -eq 0 -and ($newEngine -join ',') -eq '7') 'an engine hold ends when the repair is closed as completed and the running engine descends from the one it was held under'
    $snapshotNow = [pscustomobject]@{ commit = $c1; hash = 'h' }
    Set-QueueHold -StateRoot $durable -IssueNumber 7 -RepairIssue $first.Number -RepairRepository 'owner/engine' -Reason 'sig'
    & $close 'NOT_PLANNED'
    Assert-That ((@(& $poll) -join ',') -eq '7') 'a repair closed as not planned releases its hold'
    . (Join-Path $QueueDir 'AgentQueue.Slots.ps1')
    function Get-QueueEngineCheckout { $holdRepo }
    $decision = { param($target, $file) [pscustomobject]@{ repair_target = $target; repair_file = $file } }
    Assert-That ((Get-QueueDecisionField (& $decision 'engine' 'a') 'repair_target') -eq 'engine' -and (Get-QueueDecisionField ([pscustomobject]@{}) 'repair_target') -eq '') 'a decision without a target means the project'

    Write-Host 'Shared engine: pinned launcher'
    $engRepo = Join-Path $root 'engine-repo'
    $eng = Join-Path $engRepo 'queue'
    $q = Join-Path $eng 'tools\queue'
    $null = New-Item -ItemType Directory -Force -Path $q
    Copy-Item -LiteralPath (Join-Path $engineDir 'Launch-AgentQueue.ps1') -Destination $eng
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
        param([string]$Label, [int]$CheckExit, [int]$RunExit, [string]$Message, [string]$NewTool = '')
        [IO.File]::WriteAllText((Join-Path $q 'Test-EngineStartup.ps1'), "exit $CheckExit")
        [IO.File]::WriteAllText((Join-Path $q 'Show-Label.ps1'), "Write-Host ""TOOL-$Label `$args""")
        if ($NewTool) { [IO.File]::WriteAllText((Join-Path $q "$NewTool.ps1"), "Write-Host ""NEWTOOL-$Label""") }
        $run = if ($RunExit -eq 0) { "echo $Label>""%AGENT_QUEUE_STARTED_FILE%""`r`n" } else { '' }
        [IO.File]::WriteAllText((Join-Path $q 'START_AGENT_QUEUE.cmd'), "@echo off`r`necho RAN-$Label %*`r`necho CFGFILE=%AGENT_QUEUE_CONFIG_JSON%`r`necho CFGROOT=%AGENT_QUEUE_CONFIG_JSON_ROOT%`r`nif exist ""%AGENT_QUEUE_CONFIG_JSON%"" (echo CFGEXISTS=yes) else (echo CFGEXISTS=no)`r`n$($run)exit /b $RunExit`r`n")
        $null = & $git add -A; $null = & $git commit -q -m $Message
        $sha = & $git rev-parse HEAD
        $null = & $git push -q origin HEAD:main
        $null = & $git update-ref refs/remotes/origin/main $sha
        $sha
    }
    $one = & $commit 'one' 0 0 'first'
    $crash = & $commit 'crash' 0 3 'crashes'
    $broken = & $commit 'broken' 1 0 'fails its check'
    $null = & $git commit -q --allow-empty -m 'not pushed'
    $unpushed = & $git rev-parse HEAD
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
    $launch = { param([string]$Sha, [string[]]$More = @())
        Invoke-TestNative powershell.exe (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $eng 'Launch-AgentQueue.ps1'), '-Project', $project, '-Pin', $Sha) + $More) -Seconds 60 }
    $copies = Join-Path $project '.agent-run\engine'
    $alone = & $launch $broken
    Assert-That ($alone.ExitCode -ne 0 -and -not $alone.Output.Contains('RAN-') -and ($alone.Output -replace '\s+', ' ').Contains('no earlier engine')) ('with no earlier engine a failed check runs nothing and says so{0}' -f $(if ($alone.ExitCode -eq 0 -or -not (($alone.Output -replace '\s+', ' ').Contains('no earlier engine'))) { ' (exit ' + $alone.ExitCode + '; output: ' + (($alone.Output -replace '\s+', ' ').Trim()) + ')' } else { '' }))
    $ok = & $launch $one @('/once', '/poll:60')
    $record = [IO.File]::ReadAllText((Join-Path $copies "$one\engine-snapshot.json")) | ConvertFrom-Json
    Assert-That ($ok.ExitCode -eq 0 -and $ok.Output.Contains('RAN-one /once /poll:60') -and $record.commit -eq $one -and $record.hash -and $record.source -eq 'afkmode/queue' -and
        [IO.File]::ReadAllText((Join-Path $copies 'last-good')).Trim() -eq $one) 'the pinned copy runs and becomes last-good, and records the engine identity'
    Assert-That ($ok.Output -match 'CFGEXISTS=yes' -and $ok.Output -match 'CFGFILE=.*settings-\d+-\d+\.json' -and $ok.Output.Contains('CFGROOT=' + $project) -and @(Get-ChildItem -LiteralPath $copies -Filter 'settings-*.json' -ErrorAction SilentlyContinue).Count -eq 0) 'the watcher gets its run''s settings file for its project root, and the launcher removes it when it ends'
    & $setPin $one
    $configured = Invoke-TestNative powershell.exe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $eng 'Launch-AgentQueue.ps1'), '-Project', $project, '/once', '/poll:60')
    Assert-That ($configured.ExitCode -eq 0 -and $configured.Output.Contains('RAN-one /once /poll:60')) 'without -Pin the launcher runs queue.Engine.Pin and passes every argument on'
    & $setPin $crash
    [IO.File]::WriteAllText((Join-Path $copies 'current'), "$one`n")
    $stopCurrent = Invoke-TestNative powershell.exe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $eng 'Launch-AgentQueue.ps1'), '-Project', $project, '/stop')
    Assert-That ($stopCurrent.ExitCode -eq 0 -and $stopCurrent.Output.Contains('RAN-one /stop') -and -not $stopCurrent.Output.Contains('RAN-crash')) 'a command about a running watcher uses the engine that watcher runs, not the configured pin'
    Remove-Item -LiteralPath (Join-Path $copies 'current')
    & $setPin ''
    $back = & $launch $broken
    Assert-That ($back.ExitCode -eq 0 -and $back.Output.Contains('ENGINE ROLLBACK') -and $back.Output.Contains('RAN-one')) 'a failed startup check falls back to the last good engine'
    $early = & $launch $crash
    Assert-That ($early.ExitCode -eq 0 -and $early.Output.Contains('RAN-crash') -and $early.Output.Contains('RAN-one') -and
        [IO.File]::ReadAllText((Join-Path $copies 'last-good')).Trim() -eq $one) 'an early crash falls back once and never becomes last-good'
    $status = & $launch $crash @('/stop')
    Assert-That ($status.ExitCode -eq 3 -and -not $status.Output.Contains('RAN-one')) 'a failing command is not a crashed watcher'
    $away = & $launch $unpushed
    Assert-That ($away.Output.Contains('not on origin/main') -and $away.Output.Contains('RAN-one')) 'a commit that is not on origin/main never runs'
    [IO.File]::AppendAllText((Join-Path $copies "$one\tools\queue\START_AGENT_QUEUE.cmd"), "rem changed`r`n")
    $again = & $launch $one
    Assert-That ($again.ExitCode -eq 0 -and $again.Output.Contains('was changed since it was made') -and
        -not [IO.File]::ReadAllText((Join-Path $copies "$one\tools\queue\START_AGENT_QUEUE.cmd")).Contains('rem changed')) 'a changed engine copy is made again before it runs'
    [IO.File]::WriteAllText((Join-Path $copies 'last-good'), "not a sha`n")
    [IO.File]::WriteAllText((Join-Path $copies 'current'), "stale leftover`n")
    $leftover = & $launch $one @('/once', '/poll:60')
    Assert-That ($leftover.ExitCode -eq 0 -and $leftover.Output.Contains('RAN-one') -and ($leftover.Output -replace '\s+', ' ') -match 'does not hold a full commit sha') 'a leftover pin file that holds no sha is treated as absent: the start goes on and says so'
    $leftoverStop = & $launch $one @('/stop')
    Assert-That ($leftoverStop.ExitCode -eq 0 -and $leftoverStop.Output.Contains('RAN-one /stop')) 'a command about a running watcher also survives a garbled current pin'

    Write-Host 'Shared engine: latest-engine selection'
    Remove-Item -LiteralPath (Join-Path $copies 'current')
    $launchAuto = { param([string[]]$More = @())
        Invoke-TestNative powershell.exe (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $eng 'Launch-AgentQueue.ps1'), '-Project', $project) + $More) -Seconds 60 }
    $two = & $commit 'two' 0 0 'second good engine' 'New-Tool'
    $null = & $git update-ref refs/remotes/origin/main $one   # this machine has not seen 'two' yet: only the launcher's fetch finds it
    $auto = & $launchAuto @('/once')
    Assert-That ($auto.ExitCode -eq 0 -and $auto.Output.Contains('RAN-two /once') -and $auto.Output.Contains("ENGINE: $($two.Substring(0, 7)) (latest origin/main; updated from $($one.Substring(0, 7)))") -and
        [IO.File]::ReadAllText((Join-Path $copies 'last-good')).Trim() -eq $two) 'with no pin a start fetches and runs the latest origin/main, and says it updated'
    $null = & $commit 'three' 0 0 'third engine'
    $null = & $git update-ref refs/remotes/origin/main $two
    $null = & $git remote set-url origin (Join-Path $root 'no-such-origin.git')
    $offline = & $launchAuto @('/once')
    $null = & $git remote set-url origin $engOrigin
    Assert-That ($offline.ExitCode -eq 0 -and $offline.Output.Contains('RAN-two /once') -and ($offline.Output -replace '\s+', ' ') -match 'could not fetch origin/main' -and $offline.Output.Contains('unchanged')) 'when the fetch fails the start runs the latest engine this machine has and reports the fallback'
    $null = & $commit 'bad' 1 0 'latest fails its check'
    $rolled = & $launchAuto @('/once')
    Assert-That ($rolled.ExitCode -eq 0 -and $rolled.Output.Contains('ENGINE ROLLBACK') -and $rolled.Output.Contains('RAN-two /once') -and -not $rolled.Output.Contains('RAN-bad')) 'a latest engine that fails its startup check rolls back to the last good one'
    [IO.File]::WriteAllText((Join-Path $copies 'current'), "$one`n")
    $watcherCommands = @('/status', '/pause', '/stop') | ForEach-Object { [pscustomobject]@{ Argument = $_; Result = (& $launchAuto @($_)) } }
    Assert-That (@($watcherCommands | Where-Object { $_.Result.ExitCode -ne 0 -or -not $_.Result.Output.Contains("RAN-one $($_.Argument)") }).Count -eq 0 -and
        [IO.File]::ReadAllText((Join-Path $copies 'last-good')).Trim() -eq $two) 'commands about the running watcher keep its engine when a newer one is the latest, and never make it last-good'
    $tool = & $launchAuto @('/tool:Show-Label', 'a')
    $newTool = & $launchAuto @('/tool:New-Tool')
    $noTool = & $launchAuto @('/tool:No-Such-Tool')
    Assert-That ($tool.ExitCode -eq 0 -and $tool.Output.Contains('TOOL-one a') -and $newTool.Output.Contains('NEWTOOL-two') -and $noTool.ExitCode -ne 0 -and $noTool.Output.Contains('No-Such-Tool')) '/tool:<Name> runs a script of the running engine, a newer one from the selected engine, and refuses an unknown name'
    Remove-Item -LiteralPath (Join-Path $copies 'current')
    & $setPin $one
    $override = & $launchAuto @('/once')
    Assert-That ($override.ExitCode -eq 0 -and $override.Output.Contains('RAN-one /once') -and $override.Output.Contains('queue.Engine.Pin')) 'queue.Engine.Pin overrides the latest engine and says so'
    & $setPin ''

    # Stale project settings: a clone that is behind its origin's settings is refused at a start, never for a helper command.
    $staleProject = Join-Path $root 'stale project'
    $null = Invoke-TestNative git @('clone', '-q', $projectOrigin, $staleProject)
    & $setPin $crash   # the origin moves on; the clone does not
    $launchStale = { param([string[]]$More) Invoke-TestNative powershell.exe (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $eng 'Launch-AgentQueue.ps1'), '-Project', $staleProject, '-Pin', $one) + $More) -Seconds 60 }
    $refused = & $launchStale @('/once')
    Assert-That ($refused.ExitCode -ne 0 -and -not $refused.Output.Contains('RAN-') -and ($refused.Output -replace '\s+', ' ') -match 'differ from origin/main' -and $refused.Output -match 'config\.yml') 'a start on settings behind the remote is refused with a non-zero exit and runs nothing'
    $helpers = @('/stop', '/status', '/dry-run', '/?') | ForEach-Object { [pscustomobject]@{ Argument = $_; Result = (& $launchStale @($_)) } }
    Assert-That (@($helpers | Where-Object { $_.Result.ExitCode -ne 0 -or -not $_.Result.Output.Contains("RAN-one $($_.Argument)") }).Count -eq 0) 'helper commands (/stop, /status, /dry-run, /?) are not checked and run'
    $allowed = & $launchStale @('/allow-stale-settings', '/once')
    Assert-That ($allowed.ExitCode -eq 0 -and $allowed.Output -match '(?m)^RAN-one /once\s*$' -and ($allowed.Output -replace '\s+', ' ') -match 'differ from origin/main') '/allow-stale-settings starts with a warning and is not passed to the engine'
    $allowedSwitch = & $launchStale @('-AllowStaleSettings', '/once')
    Assert-That ($allowedSwitch.ExitCode -eq 0 -and $allowedSwitch.Output -match '(?m)^RAN-one /once\s*$') '-AllowStaleSettings starts too'
    $null = Invoke-TestNative git @('-C', $staleProject, 'pull', '-q', '--ff-only')
    $current = & $launchStale @('/once')
    Assert-That ($current.ExitCode -eq 0 -and $current.Output -match '(?m)^RAN-one /once\s*$') 'after a fast-forward the start goes through'
}
finally { $env:PATH = $savedPath; $null = Set-QueueEnvironment $saved }
