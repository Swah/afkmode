[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('agent', 'host')][string]$Scenario,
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
# ends everything the scenario started, even after an exception).
# Offline: a fake GitHub in JSON files, the stub runner (tests\Stub-AgentRunner.ps1), disposable bare
# remotes, all under Scratch.
#   agent  an agent that exits leaving a child on its output pipe returns control (a finished task
#          used to hang the host this way); the child stops
#   host   a real host end to end: claim -> stub -> gates (a failing game gate skipped for a non-game
#          change, the queue probe run) -> publish through the lease -> drain and exit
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
    TitlePrefix = '[agent-task]'; TrustedAuthors = @(); DefaultBranch = 'main'; AutoOrder = @('claude')
    Accounts = @(@{ Provider = 'claude'; Name = 'a'; Home = '$h\ha' })
    Models = @{ claude = @{ low = @{ Model = 'stub'; Effort = 'low' }; high = @{ Model = 'stub'; Effort = 'low' } } }
    Project = @{ Name = 'smoke'; EngineApi = 1; LinkedFolders = @('tools/editor') }
    Parallel = 2; GateConcurrency = 1; Review = `$false; MaxFixRounds = 0; Judgment = @{ Enabled = `$false }
    # Gate selection on the real host path: the stub edits only stub-1.txt, declared non-game and queue
    # tooling here, so the failing game gate must be skipped and the queue probe must run.
    NonGamePaths = @('stub-1.txt'); GameInputPaths = @(); QueuePaths = @('stub-1.txt')
    Gates = @(@{ Name = 'game gate'; Scope = 'game'; Command = 'powershell.exe'; Arguments = @('-NoProfile', '-Command', 'exit 1'); TimeoutMinutes = 1 },
              @{ Name = 'queue probe'; Scope = 'queue'; Command = 'powershell.exe'; Arguments = @('-NoProfile', '-Command', 'exit 0'); TimeoutMinutes = 1 })
}
"@, [Text.UTF8Encoding]::new($false))
            $meta = "``````yaml`nqueue_schema: 1`npriority: 10`ndifficulty: low`nagent: any`nrun_tests: true`n``````n`nplain"
            New-QueueFakeIssue -Number 1 -Title '[agent-task] one' -Body $meta
            $driver = Join-Path $h 'driver.ps1'
            [IO.File]::WriteAllText($driver, @"
`$ErrorActionPreference = 'Stop'
foreach (`$m in 'Common', 'Accounts', 'Git', 'LiveRefinement', 'Task', 'Process', 'Worktree', 'Slots', 'Review', 'Judgment', 'Checkin', 'Budget', 'Handover', 'Host') { . (Join-Path '$PSScriptRoot' "AgentQueue.`$m.ps1") }
Invoke-QueueParallelHost -RepoRoot '$main' -Repository 'owner/repo' -Config (Get-QueueConfig) -Parallel 2 -StartBranch main -PollSeconds 1 -TickSeconds 1
"@, [Text.UTF8Encoding]::new($false))
            $hostLog = Join-Path $h 'host.log'
            $hostProc = Start-Process -FilePath (Get-Command powershell.exe).Source -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $driver)) `
                -RedirectStandardOutput $hostLog -RedirectStandardError "$hostLog.err" -WindowStyle Hidden -PassThru
            $started.Add($hostProc)
            $issue = { param($n) Get-QueueIssue -Repository 'owner/repo' -Number $n }
            $bodies = { param($n) @(@((& $issue $n).comments) | ForEach-Object { [string]$_.body }) }
            $watch = [Diagnostics.Stopwatch]::StartNew()
            $closed = Wait-SmokeUntil -Seconds 40 -Condition { $hostProc.HasExited -or [string](& $issue 1).state -eq 'CLOSED' }
            if (Assert-That ($closed -and -not $hostProc.HasExited -and (Get-LabelNames -Issue (& $issue 1)) -contains 'agent:done') ("the host claimed #1, ran its stub and finished it ({0:n0} s)" -f $watch.Elapsed.TotalSeconds)) {
                $null = & $git $main @('fetch', '-q', 'origin')
                $published = [string](Invoke-QueueGit -RepoRoot $main -Arguments @('log', '--format=%s', 'origin/main')).Output
                $claims = @(& $bodies 1 | Where-Object { $_ -match 'agent-queue-claim run=' }).Count
                $null = Assert-That ($published -match 'Stub change for #1' -and $claims -eq 1) '#1 was claimed once and published to the target through the lease'
                $done1 = (& $bodies 1 | Where-Object { $_ -match 'agent-queue-done' }) -join "`n"
                $null = Assert-That ($done1 -match 'queue probe: passed' -and $done1 -match 'game gate: skipped') 'the host ran only the gate the change needed: the queue probe passed, the failing game gate was skipped'
                [IO.File]::WriteAllText((Join-Path $state 'STOP_AFTER_CURRENT'), '')
                $null = Assert-That (Wait-SmokeUntil -Seconds 10 -Condition { $hostProc.HasExited }) 'and the host stops cleanly when asked to drain'
                $end = Get-Content -LiteralPath (Join-Path $state 'queue-ledger.jsonl') -Encoding UTF8 | ForEach-Object { $_ | ConvertFrom-Json } |
                    Where-Object { $_.kind -eq 'slot-end' -and $_.issue -eq 1 } | Select-Object -Last 1
                $null = Assert-That ($end.title -eq (& $issue 1).title -and
                    (Test-Path -LiteralPath (Join-Path $state "slots\1-$($end.run).log")) -and
                    (Test-Path -LiteralPath (Join-Path $state "task-1-$($end.run)\events.jsonl"))) 'the dashboard retains the finished run title, trace and provider events after publication and cleanup'
                $report = & python -B (Join-Path $PSScriptRoot 'queue_stats.py') $state $state owner/repo --json | ConvertFrom-Json
                $attempt = $report.attempts[0]
                $null = Assert-That ($report.attempts.Count -eq 1 -and $attempt.published -and $attempt.repo -eq 'owner/repo' -and
                    $attempt.difficulty -eq 'low' -and $attempt.model -eq 'stub' -and $attempt.gates[0]) 'local history joins the actual model to the gated publication once, even with the legacy usage log present'
            }
            if ($script:failures -gt 0) { Write-Host "  host log: $hostLog; slot logs: $(Join-Path $state 'slots')" }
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
