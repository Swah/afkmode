[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('publication', 'gate', 'agent', 'ownership', 'host', 'stopissue', 'abort')][string]$Scenario,
    [Parameter(Mandatory)][string]$Scratch,
    [int]$Seconds = 30,
    [string]$Go = ''
)

# Nothing runs until the supervisor has put this process in its test job (Test-AgentQueue.ps1).
$signal = $null
try { $signal = [Threading.EventWaitHandle]::OpenExisting($Go) } catch { }
if ($null -eq $signal -or -not $signal.WaitOne(15000)) { Write-Host "  FAIL scenario '$Scenario' was never released into the test job; it ran nothing"; exit 1 }
$signal.Dispose()

# One scenario of the opt-in queue smoke. Run only by `Test-AgentQueue.ps1 -Smoke`, which starts each
# scenario as its own process inside a test-owned job object with a hard deadline (ending the job
# ends everything the scenario started, even after an exception) and holds the whole smoke to 180 s.
# Offline: a fake GitHub in JSON files, the stub runner (tests\Stub-AgentRunner.ps1), disposable bare
# remotes, all under Scratch.
#   publication  a refused verification publishes nothing and keeps the work on a recovery ref
#   gate         a hung gate times out and leaves neither itself nor its child running
#   agent        an agent that exits leaving a child on its output pipe returns control; the child stops
#   ownership    cleanup stops this run's processes and spares the owner's and another live run's
#   host         a real parallel host: claim -> stub -> commit -> publish for one task (a failing game
#                gate skipped for its non-game change); the time budget stops a hung worker on its
#                own and its child goes; then stop-now stops the busy third worker, keeps its work
#                unpublished, and every worktree goes. Each stage runs only when every check before
#                it passed: a failed claim/publish or budget stop ends the scenario there.
#   stopissue    three busy slots: stop-issue parks #1 (work kept, agent:blocked, not reclaimed) and
#                discards #2 (no recovery ref, worktree and branch gone) while #3 runs on untouched;
#                a request for an earlier run is dropped; resume-issue restores #1's work.
#   abort        Ctrl+C sent to a real watcher's console stops both busy workers (one editing its
#                worktree through a child) at once, keeps their work and hands the issues back; a
#                hard-killed watcher takes every worker with it (its lifetime job); a paused restart
#                recovers the killed runs once and claims nothing twice.
# Exit code: the number of failed checks.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
foreach ($module in 'Common', 'Accounts', 'Git', 'LiveRefinement', 'Task', 'Process', 'Worktree', 'Slots', 'Review', 'Judgment', 'Checkin', 'Budget', 'Handover', 'Host') {
    . (Join-Path $PSScriptRoot "AgentQueue.$module.ps1")
}
$script:failures = 0
function Assert-That {
    param([bool]$Condition, [string]$Message)
    if ($Condition) { Write-Host "  ok   $Message" } else { Write-Host "  FAIL $Message" -ForegroundColor Red; $script:failures++ }
    return $Condition
}
# The scenario's own deadline, one second inside the supervisor's.
$script:deadline = (Get-Date).AddSeconds([Math]::Max(1, $Seconds - 1))
function Wait-SmokeUntil {
    <# Polls Condition until it holds or Seconds (capped by the scenario deadline) pass. #>
    param([scriptblock]$Condition, [int]$Seconds)
    $until = (Get-Date).AddSeconds($Seconds)
    if ($until -gt $script:deadline) { $until = $script:deadline }
    while ($true) {
        if (& $Condition) { return $true }
        if ((Get-Date) -ge $until) { return $false }
        Start-Sleep -Milliseconds 250
    }
}
function Get-SmokeProcesses {
    <# Live processes whose command line names one of Needles. #>
    param([string[]]$Needles)
    return @(Get-QueueProcessSnapshot | Where-Object {
            $cmd = [string]$_.Command
            $_.Id -ne $PID -and @($Needles | Where-Object { $_ -and $cmd.IndexOf($_, [StringComparison]::OrdinalIgnoreCase) -ge 0 }).Count -gt 0 })
}
function Invoke-TestNative {
    <# A child process with a hard deadline; killed (with its tree) when it overruns. #>
    param([string]$File, [string[]]$Arguments, [int]$Seconds = 20)
    $psi = New-Object Diagnostics.ProcessStartInfo $File, ((@($Arguments) | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' ')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($Seconds * 1000)) {
        try { $p.Kill() } catch { }
        return [pscustomobject]@{ ExitCode = -1; Output = "timed out after $Seconds s" }
    }
    $p.WaitForExit()
    return [pscustomobject]@{ ExitCode = $p.ExitCode; Output = ($out.Result + $err.Result) }
}
$env:XDG_CONFIG_HOME = $Scratch
$git = { param([string]$At, [string[]]$A) Invoke-QueueGitChecked -RepoRoot $At -Arguments (@('-c', 'user.name=queue-test', '-c', 'user.email=test@invalid', '-c', 'commit.gpgsign=false') + $A) }
function New-SmokeRemote {
    <# A bare remote and one clone with a base commit pushed; returns the clone. #>
    param([string]$Dir, [hashtable]$Files)
    $null = New-Item -ItemType Directory -Force -Path $Dir
    $remote = Join-Path $Dir 'o.git'; $clone = Join-Path $Dir 'm'
    $null = & $git $Dir @('init', '--bare', '-q', '-b', 'main', $remote)
    $null = & $git $Dir @('clone', '-q', $remote, $clone)
    foreach ($kv in @(@('user.name', 'queue-test'), @('user.email', 'test@invalid'), @('commit.gpgsign', 'false'))) { $null = & $git $clone (@('config') + $kv) }
    foreach ($name in $Files.Keys) {
        $path = Join-Path $clone $name
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path)
        [IO.File]::WriteAllText($path, $Files[$name], [Text.UTF8Encoding]::new($false))
    }
    $null = & $git $clone @('add', '-A'); $null = & $git $clone @('commit', '-q', '-m', 'base'); $null = & $git $clone @('push', '-q', 'origin', 'main')
    return $clone
}
function Remove-SmokeWorktrees {
    <# Removes the slot worktrees a scenario's fixture repo (Repo) registered, by exact path, and only
       those inside this scenario's folder (Inside); then prunes. Junctions inside are unlinked first,
       so the removal never follows one. These are test-owned: the stopped work they hold is already
       on a recovery ref, so a dirty one is removed with --force. Runs on success and failure. #>
    param([string]$Repo, [string]$Inside)
    if (-not $Repo -or -not (Test-Path -LiteralPath (Join-Path $Repo '.git'))) { return }
    $listed = Invoke-QueueGit -RepoRoot $Repo -Arguments @('worktree', 'list', '--porcelain')
    $repoFull = [IO.Path]::GetFullPath($Repo).TrimEnd('\')
    $prefix = [IO.Path]::GetFullPath($Inside).TrimEnd('\') + '\'
    foreach ($line in @(([string]$listed.Output) -split "`r?`n" | Where-Object { $_ -like 'worktree *' })) {
        $full = [IO.Path]::GetFullPath($line.Substring(9).Replace('/', '\')).TrimEnd('\')
        if ([string]::Equals($full, $repoFull, [StringComparison]::OrdinalIgnoreCase) -or -not $full.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { continue }
        if (Test-Path -LiteralPath $full) { foreach ($link in @(Find-QueueReparseDirectories -Root $full -Depth 8)) { try { $null = Remove-QueueReparseDirectory -Path $link } catch { } } }
        $removed = Invoke-QueueGit -RepoRoot $Repo -Arguments @('worktree', 'remove', '--force', $full)
        if ($removed.ExitCode -ne 0) { Write-Host "  could not remove the smoke worktree ${full}: $($removed.Output)" }
        else { Write-Host "  removed the smoke worktree $full" }
    }
    $null = Invoke-QueueGit -RepoRoot $Repo -Arguments @('worktree', 'prune')
}
$smokeFiles = @{ 'shared.txt' = "base`n"; '.gitignore' = ".agent-run/`n.agent-scratch/`ntools/editor/`n"; '.gitattributes' = "* text eol=lf`n" }
$started = New-Object System.Collections.Generic.List[object]
$main = ''   # the host scenario's fixture repo, whose slot worktrees the finally block removes
$dir = Join-Path $Scratch $Scenario.Substring(0, 1)
$null = New-Item -ItemType Directory -Force -Path $dir

try {
    if ($env:AGENT_QUEUE_TEST_HANG -eq $Scenario) {
        # Proof of the supervisor's deadline: hang with a child of our own until the job ends us both.
        $null = Start-Process powershell.exe -WindowStyle Hidden -ArgumentList '-NoProfile', '-Command', "Start-Sleep 600 # queue-test-hang $Scratch"
        Start-Sleep -Seconds 600
    }
    switch ($Scenario) {
        'publication' {
            $pub = New-SmokeRemote -Dir $dir -Files $smokeFiles
            $remoteBefore = & $git $pub @('rev-parse', 'origin/main')
            [IO.File]::WriteAllText((Join-Path $pub 'task.txt'), "finished task`n")
            $null = & $git $pub @('add', '-A'); $null = & $git $pub @('commit', '-q', '-m', 'task')
            $task = & $git $pub @('rev-parse', 'HEAD')
            $refused = Publish-QueueBranch -RepoRoot $pub -Branch main -RecoveryBranch 'agent-recovery/9/smoke' -WaitSeconds 5 -Verify { throw 'gate refusal (smoke)' }
            $null = & $git $pub @('fetch', '-q', 'origin')
            $null = Assert-That (-not $refused.Ok -and (& $git $pub @('rev-parse', 'origin/main')) -eq $remoteBefore) 'a failed verification publishes nothing to the target'
            $kept = (Invoke-QueueGit -RepoRoot $pub -Arguments @('ls-remote', 'origin', "refs/heads/$($refused.Recovery)")).Output
            $null = Assert-That ($refused.Recovery -and ([string]$kept).Contains($task)) 'the refused work is kept on a pushed recovery ref'
        }

        'gate' {
            $tag = "qsmoke-gate-$PID"
            $hung = @{ Name = 'hung'; Command = 'powershell.exe'; TimeoutMinutes = 0.05
                Arguments = @('-NoProfile', '-Command', ("Start-Process powershell -WindowStyle Hidden -ArgumentList '-NoProfile','-Command','Start-Sleep 600 # $tag'; Write-Output 'started'; Start-Sleep 600")) }
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $out = Invoke-QueueGate -RepoRoot $dir -Gate $hung -LogPath (Join-Path $dir 'hung') -RunId 'smoke-gate' -ProcessLogPath (Join-Path $dir 'processes.log') -CloseGraceSeconds 1
            $watch.Stop()
            $null = Assert-That ((-not $out.Passed) -and $out.Detail -match 'Timed out' -and $watch.Elapsed.TotalSeconds -lt 15) ("a hung gate fails on its own timeout ({0:n0} s)" -f $watch.Elapsed.TotalSeconds)
            $null = Assert-That (@(Get-SmokeProcesses -Needles @($tag)).Count -eq 0) 'nothing the hung gate started is left running'
        }

        'agent' {
            if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Write-Host '  skip node is not on PATH'; break }
            $marker = "qsmoke-agent-$PID"
            # A fake Codex CLI behind a .cmd shim (like an npm install): writes its result, then exits
            # while a detached child keeps its output pipe open, the way a finished task used to hang the host.
            [IO.File]::WriteAllText((Join-Path $dir 'codex.cmd'), "@node `"%~dp0codex.js`" %*`r`n", [Text.UTF8Encoding]::new($false))
            [IO.File]::WriteAllText((Join-Path $dir 'codex.js'), @"
const fs = require('fs'); const { spawn } = require('child_process');
const args = process.argv.slice(2); const chunks = [];
if (process.env.AGENT_QUEUE_AGENT !== '1' || !args.includes('windows.sandbox="unelevated"')) process.exit(2);
process.stdin.on('data', (c) => chunks.push(c));
process.stdin.on('end', () => {
  const prompt = Buffer.concat(chunks).toString('utf8');
  spawn('powershell', ['-NoProfile', '-Command', 'Start-Sleep 600 # $marker'], { stdio: ['ignore', 'inherit', 'inherit'], detached: true }).unref();
  fs.writeFileSync(args[args.indexOf('--output-last-message') + 1], JSON.stringify({ status: 'completed', summary: 'prompt=' + prompt.trim() }));
  process.exit(0);
});
"@, [Text.UTF8Encoding]::new($false))
            [IO.File]::WriteAllText((Join-Path $dir 'prompt.md'), 'smoke prompt', [Text.UTF8Encoding]::new($false))
            $env:CODEX_CLI_PATH = Join-Path $dir 'codex.cmd'
            $env:AGENT_QUEUE_WINDOWS_SANDBOX = 'unelevated'
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $run = @(& (Join-Path $PSScriptRoot 'Invoke-AgentRunner.ps1') -Runtime codex -RepoRoot $dir -PromptPath (Join-Path $dir 'prompt.md') `
                    -ResultPath (Join-Path $dir 'result.json') -EventsPath (Join-Path $dir 'events.jsonl') -StderrPath (Join-Path $dir 'stderr.log') `
                    -SchemaPath (Join-Path $PSScriptRoot 'task-result.schema.json') -FinishedGraceSeconds 5 -LeftoverGraceSeconds 2) | Select-Object -Last 1
            $watch.Stop()
            $result = Read-QueueJson -Path (Join-Path $dir 'result.json')
            $null = Assert-That ($null -ne $result -and [string]$result.summary -match 'INSIDE THIS AGENT SESSION' -and [string]$result.summary -match 'smoke prompt$' -and $run.ExitCode -eq 0) 'the agent got the write preflight and its task prompt; its result and exit code are kept'
            $null = Assert-That ($watch.Elapsed.TotalSeconds -lt 8) ("the host gets control back although a child holds the agent's output ({0:n0} s)" -f $watch.Elapsed.TotalSeconds)
            $null = Wait-SmokeUntil -Seconds 3 -Condition { @(Get-SmokeProcesses -Needles @($marker)).Count -eq 0 }
            $null = Assert-That (@(Get-SmokeProcesses -Needles @($marker)).Count -eq 0) "the agent's leftover child is stopped"
        }

        'ownership' {
            if (-not (Get-Command node -ErrorAction SilentlyContinue)) { Write-Host '  skip node is not on PATH'; break }
            # A stand-in Godot (a copy of node named like the checkout's Godot), started with and without
            # run markers. Only what a marker proves is stopped.
            $godotDir = Join-Path $dir 'tools\editor\godot'
            $null = New-Item -ItemType Directory -Force -Path $godotDir
            $fakeGodot = Join-Path $godotDir 'Godot_v0-fake_win64_console.exe'
            Copy-Item -LiteralPath (Get-Command node).Source -Destination $fakeGodot
            $startFake = {
                param([string]$Tag, [string]$Marker = '', [string]$Exe = $fakeGodot)
                $psi = New-Object Diagnostics.ProcessStartInfo $Exe, ('-e "setTimeout(() => {{}}, 600000)" -- --path "{0}" {1}' -f $dir, $Tag)
                $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.WorkingDirectory = $dir
                # Inside a real queue run this smoke itself carries a marker; the "owner's" processes must not.
                if ($psi.EnvironmentVariables.ContainsKey($script:QueueRunMarkerName)) { $psi.EnvironmentVariables.Remove($script:QueueRunMarkerName) }
                if ($Marker) { $psi.EnvironmentVariables[$script:QueueRunMarkerName] = $Marker }
                $p = [Diagnostics.Process]::Start($psi); $started.Add($p); $p
            }
            $runA = 'own-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
            $markerA = New-QueueRunMarker -RunId $runA -Role 'agent' -Checkout $dir
            $otherHost = & $startFake 'other-host' '' (Get-Command node).Source
            $markerOther = 'run=own-other|host={0}@{1}|role=agent|checkout={2}' -f $otherHost.Id, [AgentQueueHost.ProcessControl2]::CreationUtcTicks($otherHost.Id), $dir
            $gone = Start-Process powershell -ArgumentList '-NoProfile', '-Command', 'exit 0' -WindowStyle Hidden -PassThru
            $null = $gone.Handle
            $goneTicks = [AgentQueueHost.ProcessControl2]::CreationUtcTicks($gone.Id)
            $gone.WaitForExit()
            $markerDead = 'run=own-dead|host={0}@{1}|role=agent|checkout={2}' -f $gone.Id, $goneTicks, $dir
            $godotA = & $startFake 'run-a' $markerA
            $owner = & $startFake 'owner-editor' ''
            $otherRun = & $startFake 'other-run' $markerOther
            $deadRun = & $startFake 'dead-run' $markerDead
            $ready = Wait-SmokeUntil -Seconds 5 -Condition { (Get-QueueProcessMarker -Id $godotA.Id).State -eq 'marked' -and (Get-QueueProcessMarker -Id $owner.Id).State -eq 'unmarked' }
            if (Assert-That $ready 'the marker is read back from a process''s own environment (and its absence from the owner''s)') {
                # The per-test helper every agent runs after a test, as a child carrying run A's marker.
                $helper = Invoke-TestNative -File 'powershell.exe' -Seconds 15 -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command',
                    ("`$env:{0}='{1}'; & '{2}' -GraceSeconds 1" -f $script:QueueRunMarkerName, $markerA, (Join-Path $PSScriptRoot 'Stop-QueueTestProcesses.ps1')))
                $null = Wait-SmokeUntil -Seconds 3 -Condition { $godotA.HasExited }
                $null = Assert-That ($helper.ExitCode -eq 0 -and $godotA.HasExited) 'the per-test helper stops this run''s Godot'
                $null = Assert-That ((-not $owner.HasExited) -and (-not $otherRun.HasExited) -and (-not $deadRun.HasExited)) 'it spares the owner''s Godot and other runs'' Godot'
                # The next task's stale sweep: a finished run's leftover (its host is gone) goes, a live worker's stays.
                $null = @(Invoke-QueueProcessSweep -Stale -Checkout $dir -RunId 'own-next' -LogPath (Join-Path $dir 'processes.log') -Phase 'before the task' -GraceSeconds 1 -Quiet)
                $null = Wait-SmokeUntil -Seconds 3 -Condition { $deadRun.HasExited }
                $null = Assert-That ($deadRun.HasExited -and (-not $owner.HasExited) -and (-not $otherRun.HasExited)) 'the stale sweep stops a crashed run''s leftover and spares the owner and a live worker'
            }
        }

        'host' {
            $h = $dir
            $main = New-SmokeRemote -Dir $h -Files ($smokeFiles + @{ 'tools\editor\engine.txt' = 'shared engine' })
            $state = Join-Path $main '.agent-run'
            $env:AGENT_QUEUE_FAKE_GITHUB = Join-Path $h 'gh'
            $env:AGENT_QUEUE_RUNNER = Join-Path $PSScriptRoot 'tests\Stub-AgentRunner.ps1'
            $env:AGENT_QUEUE_QUOTA_BLIND = '1'
            $env:AGENT_QUEUE_DISABLE_LIVE_REFINEMENT = '1'
            # One watcher, no rival claim to wait for: a 1 s settle instead of 8 s per claim.
            $env:AGENT_QUEUE_CLAIM_SETTLE_SECONDS = '1'
            # Gate slots of its own: never wait on the live queue's host-wide gate mutexes.
            $env:AGENT_QUEUE_GATE_NAMESPACE = 'AgentQueueHostSmoke-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
            $env:AGENT_QUEUE_CONFIG = Join-Path $h 'queue.config.psd1'
            [IO.File]::WriteAllText($env:AGENT_QUEUE_CONFIG, @"
@{
    TitlePrefix = '[agent-task]'; TrustedAuthors = @(); DefaultBranch = 'main'; AutoOrder = @('claude', 'codex')
    Accounts = @(@{ Provider = 'claude'; Name = 'a'; Home = '$h\ha' }, @{ Provider = 'codex'; Name = 'c'; Home = '$h\hc' })
    Models = @{ claude = @{ low = @{ Model = 'stub'; Effort = 'low' }; high = @{ Model = 'stub'; Effort = 'low' } }
                codex = @{ low = @{ Model = 'stub'; Effort = 'low' }; high = @{ Model = 'stub'; Effort = 'low' } } }
    Project = @{ Name = 'smoke'; EngineApi = 1; LinkedFolders = @('tools/editor') }
    Parallel = 3; GateConcurrency = 1; Review = `$false; MaxFixRounds = 0; Judgment = @{ Enabled = `$false }
    # The hung worker (#3, budget_minutes 0.1) is stopped at its limit with no grace or extension.
    RunBudget = @{ Enabled = `$true; FinishGraceMinutes = 0; MaxExtensions = 0 }
    # Gate selection on the real host path: the stub edits only stub-<n>.txt, declared non-game here,
    # so the failing game gate must be skipped and #1 (whose file is queue tooling here) gets the probe.
    NonGamePaths = @('stub-1.txt', 'stub-2.txt', 'stub-3.txt'); GameInputPaths = @(); QueuePaths = @('stub-1.txt')
    Gates = @(@{ Name = 'game gate'; Scope = 'game'; Command = 'powershell.exe'; Arguments = @('-NoProfile', '-Command', 'exit 1'); TimeoutMinutes = 1 },
              @{ Name = 'queue probe'; Scope = 'queue'; Command = 'powershell.exe'; Arguments = @('-NoProfile', '-Command', 'exit 0'); TimeoutMinutes = 1 })
}
"@, [Text.UTF8Encoding]::new($false))
            $meta = { param([int]$Priority, [string]$Extra = '', [string]$Text = '') "``````yaml`nqueue_schema: 1`npriority: $Priority`ndifficulty: low`nagent: any`nrun_tests: true`n$Extra``````n`n$Text" }
            New-QueueFakeIssue -Number 1 -Title '[agent-task] one' -Body (& $meta 10 '' 'plain')
            New-QueueFakeIssue -Number 2 -Title '[agent-task] two (busy)' -Body (& $meta 20 '' 'STUB_SLOW')
            New-QueueFakeIssue -Number 3 -Title '[agent-task] three (hangs)' -Body (& $meta 30 "budget_minutes: 0.1`nbudget_reason: smoke budget timeout`n" 'STUB_HANG')
            $driver = Join-Path $h 'driver.ps1'
            [IO.File]::WriteAllText($driver, @"
`$ErrorActionPreference = 'Stop'
foreach (`$m in 'Common', 'Accounts', 'Git', 'LiveRefinement', 'Task', 'Process', 'Worktree', 'Slots', 'Review', 'Judgment', 'Checkin', 'Budget', 'Handover', 'Host') { . (Join-Path '$PSScriptRoot' "AgentQueue.`$m.ps1") }
Invoke-QueueParallelHost -RepoRoot '$main' -Repository 'owner/repo' -Config (Get-QueueConfig) -Parallel 3 -StartBranch main -PollSeconds 5 -TickSeconds 1
"@, [Text.UTF8Encoding]::new($false))
            $hostLog = Join-Path $h 'host.log'
            $hostProc = Start-Process -FilePath (Get-Command powershell.exe).Source -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $driver)) `
                -RedirectStandardOutput $hostLog -RedirectStandardError "$hostLog.err" -WindowStyle Hidden -PassThru
            $started.Add($hostProc)
            $issue = { param($n) Get-QueueIssue -Repository 'owner/repo' -Number $n }
            $bodies = { param($n) @(@((& $issue $n).comments) | ForEach-Object { [string]$_.body }) }
            $busy = {
                $rec = Get-QueueSlotRecord -StateRoot $state -IssueNumber 2
                $null -ne $rec -and [string]$rec.phase -eq 'agent' -and $rec.PSObject.Properties.Name -contains 'events' -and
                    (Test-Path -LiteralPath ([string]$rec.events)) -and ([IO.File]::ReadAllText([string]$rec.events) -match 'slow part')
            }
            # The hung worker's first run: remember its pid while it is in phase 'agent', and see its
            # child once (so "the child is gone" below cannot pass on a needle that never matched).
            # The child's command line names its worktree, which lies under this smoke's own fixture:
            # another smoke running at the same time has a different fixture and is never counted.
            $hangChild = "stub-hang-child $h"
            $hung = @{ run = ''; pid = 0; childSeen = $false }
            $budgetStopped = {
                $rec = Get-QueueSlotRecord -StateRoot $state -IssueNumber 3
                if (-not $hung.run -and $null -ne $rec -and [string]$rec.phase -eq 'agent' -and [int]$rec.pid -gt 0) { $hung.run = [string]$rec.run_id; $hung.pid = [int]$rec.pid }
                if ($hung.run -and -not $hung.childSeen) { $hung.childSeen = @(Get-SmokeProcesses -Needles @($hangChild)).Count -gt 0 }
                $hung.run -and @(& $bodies 3 | Where-Object { $_ -match "preserved branch=agent-recovery/3/$([regex]::Escape($hung.run))" }).Count -ge 1
            }
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $wave = Wait-SmokeUntil -Seconds 45 -Condition { $null = & $budgetStopped; $hostProc.HasExited -or ([string](& $issue 1).state -eq 'CLOSED' -and (& $busy) -and (& $budgetStopped)) }
            # Stages, each only when everything before it passed: the first wave settled; #1 claimed,
            # gated and published; #3 budget-stopped with its processes gone; then stop-now on #2.
            $ok = Assert-That ($wave -and -not $hostProc.HasExited) ("the first wave settled with the host running: #1 closed, #3 budget-stopped, #2 busy ({0:n0} s)" -f $watch.Elapsed.TotalSeconds)
            if (-not $ok) {
                Write-Host ("       host running: {0}; #1 closed: {1}; #3 budget-stopped: {2}; #2 busy: {3}" -f (-not $hostProc.HasExited),
                    ([string](& $issue 1).state -eq 'CLOSED'), [bool](& $budgetStopped), [bool](& $busy))
            }
            if ($ok) {
                $ok = Assert-That ((Get-LabelNames -Issue (& $issue 1)) -contains 'agent:done') 'the host claimed #1, ran its stub and finished it'
            }
            if ($ok) {
                $null = & $git $main @('fetch', '-q', 'origin')
                $published = [string](Invoke-QueueGit -RepoRoot $main -Arguments @('log', '--format=%s', 'origin/main')).Output
                $claims = @(& $bodies 1 | Where-Object { $_ -match 'agent-queue-claim run=' }).Count
                $ok = Assert-That ($published -match 'Stub change for #1' -and $claims -eq 1) '#1 was claimed once and published to the target through the lease'
                $done1 = (& $bodies 1 | Where-Object { $_ -match 'agent-queue-done' }) -join "`n"
                $ok = (Assert-That ($done1 -match 'queue probe: passed' -and $done1 -match 'game gate: skipped') 'the host ran only the gate the change needed: the queue probe ran, the failing game gate was skipped (and said so)') -and $ok
                $step1 = @(& $bodies 1 | Where-Object { $_ -match 'agent-queue-step kind=gates round=1 ' })
                $ok = (Assert-That ($step1.Count -eq 1 -and $step1[0] -match 'Host gates, round 1: passed' -and $step1[0] -match 'queue probe: passed') 'the gate run was posted on the issue as its own step comment when it happened') -and $ok
            }
            if ($ok) {
                $null = Wait-SmokeUntil -Seconds 3 -Condition { $null -eq (Get-Process -Id $hung.pid -ErrorAction SilentlyContinue) -and @(Get-SmokeProcesses -Needles @($hangChild)).Count -eq 0 }
                $ok = Assert-That ($null -eq (Get-Process -Id $hung.pid -ErrorAction SilentlyContinue)) 'the time budget stopped the hung worker of #3 on its own (work kept on agent-recovery/3/<run>) and its process is gone'
                $ok = (Assert-That ($hung.childSeen -and @(Get-SmokeProcesses -Needles @($hangChild)).Count -eq 0) ("the child the hung worker started (seen while it ran: {0}) is gone" -f $hung.childSeen)) -and $ok
            }
            if ($ok) { $ok = Assert-That (& $busy) '#2''s worker is busy, ready for stop-now' }
            if (-not $ok) { Write-Host '  skip the later stages (stop-now): a prerequisite above failed' }
            else {
                $stoppedRun = [string](Get-QueueSlotRecord -StateRoot $state -IssueNumber 2).run_id
                $workerPid = [int](Get-QueueSlotRecord -StateRoot $state -IssueNumber 2).pid
                $null = Request-QueueStopNow -StateRoot $state
                $watch.Restart()
                if (Assert-That (Wait-SmokeUntil -Seconds 30 -Condition { $hostProc.HasExited }) ("after stop-now the host stopped the busy worker, handed it over and exited ({0:n0} s)" -f $watch.Elapsed.TotalSeconds)) {
                    $null = & $git $main @('fetch', '-q', 'origin')
                    $unpublished = (Invoke-QueueGit -RepoRoot $main -Arguments @('cat-file', '-e', 'origin/main:stub-2.txt')).ExitCode -ne 0
                    $null = Assert-That ($unpublished -and [string](& $issue 2).state -eq 'OPEN') 'the stopped work of #2 was not published and the task stays open'
                    $null = Assert-That (@(& $bodies 2 | Where-Object { $_ -match "preserved branch=agent-recovery/2/$stoppedRun" }).Count -ge 1) 'its work was kept on agent-recovery/2/<run> with the preserved marker'
                    $null = Assert-That ($workerPid -gt 0 -and $null -eq (Get-Process -Id $workerPid -ErrorAction SilentlyContinue) -and @(Get-SmokeProcesses -Needles @($h)).Count -eq 0) 'no slot, worker or hand-over process of the fixture is left running'
                    $worktrees = [string](Invoke-QueueGit -RepoRoot $main -Arguments @('worktree', 'list', '--porcelain')).Output
                    $null = Assert-That (@($worktrees -split "`n" | Where-Object { $_ -like 'worktree *' }).Count -eq 1 -and -not (Test-Path (Get-QueueStopNowPath -StateRoot $state)) -and
                        (Test-Path (Join-Path $main 'tools\editor\engine.txt'))) 'every slot worktree was removed (the shared tools\editor survived) and the stop-now request was cleared'
                }
            }
            if ($script:failures -gt 0) { Write-Host "  host log: $hostLog; slot logs: $(Join-Path $state 'slots')" }
        }

        'stopissue' {
            $h = $dir
            $main = New-SmokeRemote -Dir $h -Files ($smokeFiles + @{ 'tools\editor\engine.txt' = 'shared engine' })
            $state = Join-Path $main '.agent-run'
            $env:AGENT_QUEUE_FAKE_GITHUB = Join-Path $h 'gh'
            $env:AGENT_QUEUE_RUNNER = Join-Path $PSScriptRoot 'tests\Stub-AgentRunner.ps1'
            $env:AGENT_QUEUE_QUOTA_BLIND = '1'
            $env:AGENT_QUEUE_DISABLE_LIVE_REFINEMENT = '1'
            # One watcher, no rival claim to wait for: a 1 s settle instead of 8 s per claim.
            $env:AGENT_QUEUE_CLAIM_SETTLE_SECONDS = '1'
            $env:AGENT_QUEUE_GATE_NAMESPACE = 'AgentQueueHostSmoke-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
            $env:AGENT_QUEUE_CONFIG = Join-Path $h 'queue.config.psd1'
            [IO.File]::WriteAllText($env:AGENT_QUEUE_CONFIG, @"
@{
    TitlePrefix = '[agent-task]'; TrustedAuthors = @(); DefaultBranch = 'main'; AutoOrder = @('claude', 'codex')
    Accounts = @(@{ Provider = 'claude'; Name = 'a'; Home = '$h\ha' }, @{ Provider = 'codex'; Name = 'c'; Home = '$h\hc' })
    Models = @{ claude = @{ low = @{ Model = 'stub'; Effort = 'low' }; high = @{ Model = 'stub'; Effort = 'low' } }
                codex = @{ low = @{ Model = 'stub'; Effort = 'low' }; high = @{ Model = 'stub'; Effort = 'low' } } }
    Project = @{ Name = 'smoke'; EngineApi = 1; LinkedFolders = @('tools/editor') }
    Parallel = 3; GateConcurrency = 1; Review = `$false; MaxFixRounds = 0; Judgment = @{ Enabled = `$false }
    RunBudget = @{ Enabled = `$false }
    Gates = @()
}
"@, [Text.UTF8Encoding]::new($false))
            $meta = { param([int]$Priority, [string]$Text) "``````yaml`nqueue_schema: 1`npriority: $Priority`ndifficulty: low`nagent: any`nrun_tests: false`n``````n`n$Text" }
            New-QueueFakeIssue -Number 1 -Title '[agent-task] one (keeps editing; stopped, kept)' -Body (& $meta 10 'STUB_EDIT')
            New-QueueFakeIssue -Number 2 -Title '[agent-task] two (busy; stopped, discarded)' -Body (& $meta 20 'STUB_SLOW')
            New-QueueFakeIssue -Number 3 -Title '[agent-task] three (busy; keeps running)' -Body (& $meta 30 'STUB_SLOW')
            $driver = Join-Path $h 'driver.ps1'
            [IO.File]::WriteAllText($driver, @"
`$ErrorActionPreference = 'Stop'
foreach (`$m in 'Common', 'Accounts', 'Git', 'LiveRefinement', 'Task', 'Process', 'Worktree', 'Slots', 'Review', 'Judgment', 'Checkin', 'Budget', 'Handover', 'Host') { . (Join-Path '$PSScriptRoot' "AgentQueue.`$m.ps1") }
Invoke-QueueParallelHost -RepoRoot '$main' -Repository 'owner/repo' -Config (Get-QueueConfig) -Parallel 3 -StartBranch main -PollSeconds 2 -TickSeconds 1
"@, [Text.UTF8Encoding]::new($false))
            $hostLog = Join-Path $h 'host.log'
            $hostProc = Start-Process -FilePath (Get-Command powershell.exe).Source -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $driver)) `
                -RedirectStandardOutput $hostLog -RedirectStandardError "$hostLog.err" -WindowStyle Hidden -PassThru
            $started.Add($hostProc)
            $issue = { param($n) Get-QueueIssue -Repository 'owner/repo' -Number $n }
            $bodies = { param($n) @(@((& $issue $n).comments) | ForEach-Object { [string]$_.body }) }
            $labels = { param($n) @(Get-LabelNames -Issue (& $issue $n)) }
            $claims = { param($n) @(& $bodies $n | Where-Object { $_ -match 'agent-queue-claim run=' }).Count }
            $rec = { param($n) Get-QueueSlotRecord -StateRoot $state -IssueNumber $n }
            $busy = { param($n) $r = & $rec $n; $null -ne $r -and [string]$r.phase -eq 'agent' -and [int]$r.pid -gt 0 -and (Test-QueueSlotAlive -Record $r) }
            $alive = { param([int]$ProcessId) $null -ne (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) }
            $editChild = "stub-edit-child $(Get-QueueTaskWorktreePath -RepoRoot $main -IssueNumber 1)"
            $ok = Assert-That (Wait-SmokeUntil -Seconds 25 -Condition { (& $busy 1) -and (& $busy 2) -and (& $busy 3) -and @(Get-SmokeProcesses -Needles @($editChild)).Count -gt 0 }) 'three slots are busy (#1 keeps editing through a child)'
            if ($ok) {
                $run1 = [string](& $rec 1).run_id; $run2 = [string](& $rec 2).run_id
                $pid2 = [int](& $rec 2).pid; $pid3 = [int](& $rec 3).pid; $run3 = [string](& $rec 3).run_id
                # 1. Park #1: only its slot stops; its work is kept; it is not claimed again.
                $null = Request-QueueIssueStop -StateRoot $state -IssueNumber 1 -Reason 'smoke: wrong account'
                $parked = Wait-SmokeUntil -Seconds 15 -Condition { (& $labels 1) -contains 'agent:blocked' -and $null -eq (& $rec 1) }
                $ok = Assert-That ($parked -and @(& $bodies 1 | Where-Object { $_ -match "preserved branch=agent-recovery/1/$([regex]::Escape($run1))-stopped" -and $_ -match 'wrong account' }).Count -eq 1) 'stop-issue #1: its work is kept on agent-recovery/1/<run>-stopped and it is parked agent:blocked with the reason'
                $null = Wait-SmokeUntil -Seconds 3 -Condition { @(Get-SmokeProcesses -Needles @($editChild)).Count -eq 0 }
                $ok = (Assert-That (@(Get-SmokeProcesses -Needles @($editChild)).Count -eq 0 -and (& $alive $pid2) -and (& $alive $pid3) -and
                        -not (Test-Path (Join-Path $state 'STOP_NOW')) -and -not (Test-Path (Join-Path $state 'STOP_AFTER_CURRENT'))) "#1's worker and child are gone; #2 and #3 run on (same processes); no global stop flag") -and $ok
                Start-Sleep -Seconds 4
                $ok = (Assert-That ((& $claims 1) -eq 1 -and -not $hostProc.HasExited) 'the parked issue is not claimed again and the watcher keeps going') -and $ok
            }
            if ($ok) {
                # 2. Discard #2: its run's work is deleted, nothing is kept or published.
                $null = Request-QueueIssueStop -StateRoot $state -IssueNumber 2 -Mode discard
                $discarded = Wait-SmokeUntil -Seconds 15 -Condition { (& $labels 2) -contains 'agent:blocked' -and $null -eq (& $rec 2) }
                $remoteRefs = [string](Invoke-QueueGit -RepoRoot $main -Arguments @('ls-remote', 'origin', 'refs/heads/agent-recovery/2/*')).Output
                $localBranch = (Invoke-QueueGit -RepoRoot $main -Arguments @('rev-parse', '--verify', '--quiet', 'refs/heads/queue/issue-2')).ExitCode -eq 0
                $ok = Assert-That ($discarded -and -not $remoteRefs.Trim() -and -not $localBranch -and -not (Test-Path (Get-QueueTaskWorktreePath -RepoRoot $main -IssueNumber 2)) -and
                    (Get-QueuePreservedBranch -Issue (& $issue 2)) -eq '' -and -not (& $alive $pid2) -and (& $alive $pid3)) 'stop-issue #2:discard deletes its worktree and task branch, keeps no recovery ref, and #3 runs on'
                # 3. A request for an earlier run of #3 is dropped; #3 is untouched.
                Write-QueueJson -Path (Get-QueueIssueStopPath -StateRoot $state -IssueNumber 3) -Value ([ordered]@{ issue = 3; run_id = 'an-earlier-run'; mode = 'discard'; reason = ''; requested = '' })
                $null = Wait-SmokeUntil -Seconds 6 -Condition { -not (Test-Path (Get-QueueIssueStopPath -StateRoot $state -IssueNumber 3)) }
                $ok = (Assert-That (-not (Test-Path (Get-QueueIssueStopPath -StateRoot $state -IssueNumber 3)) -and (& $alive $pid3) -and [string](& $rec 3).run_id -eq $run3) 'a stop request for an earlier run is dropped, and the live run is untouched') -and $ok
            }
            if ($ok) {
                # 4. Requeue #1: the next claim restores its kept work.
                Add-QueueIssueComment -Repository 'owner/repo' -Number 1 -Body '**Requeued by the owner (resume-issue).**'
                Set-QueueIssueLabels -Repository 'owner/repo' -Number 1 -Add @('agent:ready') -Remove @('agent:blocked')
                $packet = Join-Path (Get-QueueTaskWorktreePath -RepoRoot $main -IssueNumber 1) '.agent-run\current-task.md'
                $back = Wait-SmokeUntil -Seconds 15 -Condition { (& $claims 1) -eq 2 -and (& $busy 1) -and (Test-Path -LiteralPath $packet) }
                $null = Assert-That ($back -and [IO.File]::ReadAllText($packet) -match 'A previous attempt left partial work' -and (& $alive $pid3)) 'after resume-issue #1 is claimed again and its kept work is restored'
            }
            if ($script:failures -gt 0) { Write-Host "  host log: $hostLog; slot logs: $(Join-Path $state 'slots')" }
        }

        'abort' {
            $h = $dir
            $main = New-SmokeRemote -Dir $h -Files ($smokeFiles + @{ 'tools\editor\engine.txt' = 'shared engine' })
            $state = Join-Path $main '.agent-run'
            $env:AGENT_QUEUE_FAKE_GITHUB = Join-Path $h 'gh'
            $env:AGENT_QUEUE_RUNNER = Join-Path $PSScriptRoot 'tests\Stub-AgentRunner.ps1'
            $env:AGENT_QUEUE_QUOTA_BLIND = '1'
            $env:AGENT_QUEUE_DISABLE_LIVE_REFINEMENT = '1'
            # One watcher, no rival claim to wait for: a 1 s settle instead of 8 s per claim.
            $env:AGENT_QUEUE_CLAIM_SETTLE_SECONDS = '1'
            $env:AGENT_QUEUE_GATE_NAMESPACE = 'AgentQueueHostSmoke-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
            $env:AGENT_QUEUE_CONFIG = Join-Path $h 'queue.config.psd1'
            [IO.File]::WriteAllText($env:AGENT_QUEUE_CONFIG, @"
@{
    TitlePrefix = '[agent-task]'; TrustedAuthors = @(); DefaultBranch = 'main'; AutoOrder = @('claude', 'codex')
    Accounts = @(@{ Provider = 'claude'; Name = 'a'; Home = '$h\ha' }, @{ Provider = 'codex'; Name = 'c'; Home = '$h\hc' })
    Models = @{ claude = @{ low = @{ Model = 'stub'; Effort = 'low' }; high = @{ Model = 'stub'; Effort = 'low' } }
                codex = @{ low = @{ Model = 'stub'; Effort = 'low' }; high = @{ Model = 'stub'; Effort = 'low' } } }
    Project = @{ Name = 'smoke'; EngineApi = 1; LinkedFolders = @('tools/editor') }
    Parallel = 2; GateConcurrency = 1; Review = `$false; MaxFixRounds = 0; Judgment = @{ Enabled = `$false }
    RunBudget = @{ Enabled = `$false }
    Gates = @()
}
"@, [Text.UTF8Encoding]::new($false))
            $meta = { param([int]$Priority, [string]$Text) "``````yaml`nqueue_schema: 1`npriority: $Priority`ndifficulty: low`nagent: any`nrun_tests: false`n``````n`n$Text" }
            New-QueueFakeIssue -Number 1 -Title '[agent-task] one (keeps editing)' -Body (& $meta 10 'STUB_EDIT')
            New-QueueFakeIssue -Number 2 -Title '[agent-task] two (busy)' -Body (& $meta 20 'STUB_SLOW')
            $driver = Join-Path $h 'driver.ps1'
            [IO.File]::WriteAllText($driver, @"
`$ErrorActionPreference = 'Stop'
foreach (`$m in 'Common', 'Accounts', 'Git', 'LiveRefinement', 'Task', 'Process', 'Worktree', 'Slots', 'Review', 'Judgment', 'Checkin', 'Budget', 'Handover', 'Host') { . (Join-Path '$PSScriptRoot' "AgentQueue.`$m.ps1") }
# A terminal delivers Ctrl+C to a watcher; this test's own parent may run with Ctrl+C ignored, a flag
# children inherit, so the driver turns Ctrl+C handling back on as an ordinary console has it.
Add-Type -Name SmokeConsole -Namespace AgentQueue -MemberDefinition '[DllImport("kernel32.dll")] public static extern bool SetConsoleCtrlHandler(IntPtr h, bool add);'
`$null = [AgentQueue.SmokeConsole]::SetConsoleCtrlHandler([IntPtr]::Zero, `$false)
Write-Host "WATCHER PID `$PID"
Invoke-QueueParallelHost -RepoRoot '$main' -Repository 'owner/repo' -Config (Get-QueueConfig) -Parallel 2 -StartBranch main -PollSeconds 2 -TickSeconds 1
"@, [Text.UTF8Encoding]::new($false))
            # Like START_AGENT_QUEUE.cmd: cmd runs the watcher in a console of its own (no window, never
            # this test's console), so a Ctrl+C sent to it reaches only that console.
            $hostLog = ''
            $launch = {
                param([string]$Name)
                $script:hostLog = Join-Path $h "$Name.log"
                $ps = (Get-Command powershell.exe).Source
                $psi = New-Object Diagnostics.ProcessStartInfo (Join-Path $env:SystemRoot 'System32\cmd.exe'), ('/d /s /c ""{0}" -NoProfile -ExecutionPolicy Bypass -File "{1}" >> "{2}" 2>&1"' -f $ps, $driver, $script:hostLog)
                $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
                $p = [Diagnostics.Process]::Start($psi); $started.Add($p); $p
            }
            $ctrlC = Join-Path $h 'ctrlc.ps1'
            [IO.File]::WriteAllText($ctrlC, @'
param([int]$TargetPid)
Add-Type @"
using System; using System.Runtime.InteropServices;
public static class SmokeCtrlC {
    [DllImport("kernel32.dll")] public static extern bool FreeConsole();
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool AttachConsole(uint pid);
    [DllImport("kernel32.dll")] public static extern bool SetConsoleCtrlHandler(IntPtr handler, bool add);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool GenerateConsoleCtrlEvent(uint ctrlEvent, uint group);
}
"@
# Leave this helper's own console, join the watcher's, ignore the event here, send Ctrl+C to it.
$null = [SmokeCtrlC]::FreeConsole()
if (-not [SmokeCtrlC]::AttachConsole($TargetPid)) { exit 2 }
$null = [SmokeCtrlC]::SetConsoleCtrlHandler([IntPtr]::Zero, $true)
if (-not [SmokeCtrlC]::GenerateConsoleCtrlEvent(0, 0)) { exit 3 }
Start-Sleep -Milliseconds 300
exit 0
'@, [Text.UTF8Encoding]::new($false))
            $issue = { param($n) Get-QueueIssue -Repository 'owner/repo' -Number $n }
            $bodies = { param($n) @(@((& $issue $n).comments) | ForEach-Object { [string]$_.body }) }
            # The size of #1's edits file (0 once its worktree is gone).
            $edits = { $f = @(Get-ChildItem -LiteralPath (Join-Path $main '.agent-scratch\worktrees') -Recurse -Filter 'stub-1-edits.txt' -ErrorAction SilentlyContinue)
                $total = [long]0; foreach ($x in $f) { $total += [long]$x.Length }; $total }
            $busy = {
                param([string[]]$NotRuns = @())
                $r1 = Get-QueueSlotRecord -StateRoot $state -IssueNumber 1
                $r2 = Get-QueueSlotRecord -StateRoot $state -IssueNumber 2
                $null -ne $r1 -and $null -ne $r2 -and [string]$r1.phase -eq 'agent' -and [string]$r2.phase -eq 'agent' -and
                    @($NotRuns) -notcontains [string]$r1.run_id -and @($NotRuns) -notcontains [string]$r2.run_id -and
                    [int]$r1.pid -gt 0 -and [int]$r2.pid -gt 0 -and [long](& $edits) -gt 0 -and @(Get-SmokeProcesses -Needles @("stub-edit-child $h")).Count -gt 0
            }
            $fixtureProcesses = { @(Get-SmokeProcesses -Needles @($h) | Where-Object { [string]$_.Command -notmatch 'ctrlc\.ps1' }) }
            $stillEditing = { $a = [long](& $edits); Start-Sleep -Milliseconds 800; [long](& $edits) -ne $a }
            $runsOf = { @(1, 2 | ForEach-Object { [string](Get-QueueSlotRecord -StateRoot $state -IssueNumber $_).run_id }) }

            # 1. Ctrl+C in the watcher's console: every worker stops now, its work is kept, the issue
            #    goes back, and the watcher prints one line per slot.
            $readLog = { if (-not (Test-Path -LiteralPath $script:hostLog)) { return '' }
                $fs = [IO.File]::Open($script:hostLog, 'Open', 'Read', 'ReadWrite, Delete'); try { (New-Object IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() } }
            $first = & $launch 'host-ctrlc'
            $ok = Assert-That (Wait-SmokeUntil -Seconds 20 -Condition { & $busy }) 'two slots are busy (one keeps editing its worktree through a child)'
            if ($ok) {
                $runsA = & $runsOf
                $watch = [Diagnostics.Stopwatch]::StartNew()
                $sent = Invoke-TestNative -File 'powershell.exe' -Seconds 15 -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ctrlC, '-TargetPid', [string]$first.Id)
                $exited = Wait-SmokeUntil -Seconds 20 -Condition { $first.HasExited }
                $ok = Assert-That ($sent.ExitCode -eq 0 -and $exited) ("Ctrl+C ends the watcher ({0:n0} s)" -f $watch.Elapsed.TotalSeconds)
                $null = Wait-SmokeUntil -Seconds 3 -Condition { @(& $fixtureProcesses).Count -eq 0 }
                $ok = (Assert-That (@(& $fixtureProcesses).Count -eq 0 -and -not (& $stillEditing)) 'no worker or child of the fixture is left, and the worktree stopped changing') -and $ok
                $log = & $readLog
                $ok = (Assert-That ($log -match 'Queue stopped' -and $log -match "#1: stopped during 'agent'" -and $log -match "#2: stopped during 'agent'" -and $log -notmatch 'NOT stopped') 'the watcher printed a stop line per slot and no survivor') -and $ok
                $back = @(1, 2 | Where-Object { $n = $_; (Get-LabelNames -Issue (& $issue $n)) -contains 'agent:ready' -and
                        @(& $bodies $n | Where-Object { $_ -match "preserved branch=agent-recovery/$n/$([regex]::Escape($runsA[$n - 1]))-interrupted" }).Count -eq 1 })
                $ok = (Assert-That ($back.Count -eq 2) 'both issues are back to agent:ready with their work kept on agent-recovery/<n>/<run>-interrupted') -and $ok
            }
            # 2. A hard kill of the watcher (a closed window, Task Manager): the OS ends every worker.
            if ($ok) {
                $second = & $launch 'host-kill'
                $ok = Assert-That (Wait-SmokeUntil -Seconds 20 -Condition { & $busy -NotRuns $runsA }) 'a new watcher claims both again and they are busy'
                if ($ok) {
                    $runsB = & $runsOf
                    $null = Wait-SmokeUntil -Seconds 3 -Condition { $m = [regex]::Match((& $readLog), 'WATCHER PID (\d+)'); if ($m.Success) { $script:watcherPid = [int]$m.Groups[1].Value }; $m.Success }
                    $watcherPid = $script:watcherPid
                    Stop-Process -Id $watcherPid -Force
                    $watch = [Diagnostics.Stopwatch]::StartNew()
                    $gone = Wait-SmokeUntil -Seconds 10 -Condition { @(& $fixtureProcesses).Count -eq 0 }
                    $ok = Assert-That ($gone -and -not (& $stillEditing)) ("a killed watcher takes every worker and child with it ({0:n1} s), and the worktree stops changing" -f $watch.Elapsed.TotalSeconds)
                }
            }
            # 3. Restart (paused): the killed runs are recovered once, nothing is claimed twice.
            if ($ok) {
                [IO.File]::WriteAllText((Join-Path $state 'PAUSE'), '')
                $third = & $launch 'host-restart'
                $recovered = Wait-SmokeUntil -Seconds 20 -Condition {
                    @(1, 2 | Where-Object { $n = $_; (Get-LabelNames -Issue (& $issue $n)) -contains 'agent:ready' -and
                            @(& $bodies $n | Where-Object { $_ -match "agent-recovery/$n/$([regex]::Escape($runsB[$n - 1]))-interrupted" }).Count -eq 1 }).Count -eq 2 }
                $claims = @(1, 2 | ForEach-Object { @(& $bodies $_ | Where-Object { $_ -match 'agent-queue-claim run=' }).Count })
                $null = Assert-That ($recovered -and $claims[0] -eq 2 -and $claims[1] -eq 2 -and @(Get-QueueSlotRecords -StateRoot $state).Count -eq 0) ("the next start recovers the killed runs once and claims nothing while paused (claims: {0})" -f ($claims -join '/'))
                [IO.File]::WriteAllText((Join-Path $state 'STOP_AFTER_CURRENT'), '')
                $null = Assert-That (Wait-SmokeUntil -Seconds 10 -Condition { $third.HasExited }) 'and stops cleanly when asked to drain'
            }
            if ($script:failures -gt 0) { Write-Host "  host logs: $h\host-*.log; slot logs: $(Join-Path $state 'slots')" }
        }
    }
}
catch {
    $null = Assert-That $false ("{0} scenario aborted: {1} (line {2})" -f $Scenario, $_.Exception.Message, $_.InvocationInfo.ScriptLineNumber)
}
finally {
    # The supervisor's job ends anything left; this is only the scenario's own tidy-up.
    foreach ($p in $started) { try { if (-not $p.HasExited) { $p.Kill() } } catch { } }
    # Registered slot worktrees go by git, on success and failure alike; a failed run's logs are
    # copied out by the supervisor's cleanup part (Test-AgentQueue.ps1), never the worktrees.
    if ($main) { try { Remove-SmokeWorktrees -Repo $main -Inside $dir } catch { Write-Host "  smoke worktree cleanup failed: $($_.Exception.Message)" } }
}
exit ([Math]::Min($script:failures, 100))
