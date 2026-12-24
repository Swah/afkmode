# Project checks as queue gates (README.md, "Project checks"). A gate with `Kind: check` runs the
# project's own check runner (`afkmode check run`) on the task's change:
#  - the engine builds the whole command line itself (the project's gate entry only names the gate), so a
#    project configuration, an issue or a worker never supplies arguments;
#  - the comparison point is a baseline (a snapshot taken in the task worktree before the worker starts, or
#    the task's base commit), so only what the task changed can block and existing debt never does;
#  - the program is resolved on the host (PATH or an absolute path outside the worktree), never from the
#    worktree a worker can edit, and the launch guard approves exactly this command shape
#    (Assert-QueueApprovedCheckLaunch) instead of treating it as an indirect game launch.
# Dot-sourced by AgentQueue.Git.ps1, whose Invoke-QueueGate, Select-QueueGates and gate-key functions call it.

$script:QueueCheckConfigDigests = @{}

function Test-QueueCheckGate {
    <# True for a gate entry of Kind: check. #>
    param($Gate)
    if ($Gate -is [System.Collections.IDictionary] -and $Gate.Contains('Kind')) { return ([string]$Gate['Kind'] -ceq 'check') }
    return $false
}

function Get-QueueCheckGates {
    <# The project-check gates of a configuration, in configured order. #>
    param($Config)
    $found = @()
    if ($Config -is [System.Collections.IDictionary] -and $Config.Contains('Gates')) {
        foreach ($gate in @($Config['Gates'])) { if (Test-QueueCheckGate $gate) { $found += $gate } }
    }
    return @($found)
}

function Get-QueueCheckGateSetting {
    param([Parameter(Mandatory)]$Gate, [Parameter(Mandatory)][string]$Name, $Default)
    if ($Gate -is [System.Collections.IDictionary] -and $Gate.Contains($Name) -and $null -ne $Gate[$Name] -and "$($Gate[$Name])" -ne '') { return $Gate[$Name] }
    return $Default
}

function Get-QueueCheckRequirements {
    <# The names of the gates a project check Requires (run, or reused on the same tree, before it). #>
    param($Gate)
    if ($Gate -is [System.Collections.IDictionary] -and $Gate.Contains('Requires') -and $null -ne $Gate['Requires']) { return @(@($Gate['Requires']) | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
    return @()
}

function Expand-QueueCheckRequirements {
    <# Selected plus every gate a selected project check Requires, in configuration order with each required gate ahead of
       the check that needs it, whatever scope would have skipped it. @() when no selected check requires anything. #>
    param([Parameter(Mandatory)]$Config, [object[]]$Selected = @())
    $all = @($Config.Gates)
    $byName = @{}
    foreach ($g in $all) { $byName[[string]$g.Name] = $g }
    $wanted = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($g in @($Selected)) { $null = $wanted.Add([string]$g.Name) }
    $any = $false
    foreach ($g in @($Selected)) {
        if (-not (Test-QueueCheckGate $g)) { continue }
        foreach ($r in @(Get-QueueCheckRequirements $g)) { if ($byName.ContainsKey($r)) { $null = $wanted.Add($r); $any = $true } }
    }
    if (-not $any) { return @() }
    $out = New-Object System.Collections.Generic.List[object]
    $done = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($g in $all) {
        $n = [string]$g.Name
        if (-not $wanted.Contains($n)) { continue }
        if (Test-QueueCheckGate $g) { foreach ($r in @(Get-QueueCheckRequirements $g)) { if ($byName.ContainsKey($r) -and $done.Add($r)) { $out.Add($byName[$r]) } } }
        if ($done.Add($n)) { $out.Add($g) }
    }
    return @($out.ToArray())
}

function Get-QueueAllGatesOrdered {
    <# Every configured gate (what runs when the changed paths cannot be listed), with each project check after the gates it
       Requires. #>
    param([Parameter(Mandatory)]$Config)
    $ordered = @(Expand-QueueCheckRequirements -Config $Config -Selected @($Config.Gates))
    if ($ordered.Count -gt 0) { return $ordered }
    return @($Config.Gates)
}

function Test-QueueShouldRunCheckGates {
    <# True when Kind: check gates (and their ProtectedPaths policy guard) should run for a task.
       By default, Kind: check gates run on default-branch tasks with run_tests: true, and are skipped
       on run_tests: false tasks or non-default experiment/* (and requires_human_test_after: true)
       branches unless explicitly opted in via issue metadata (`run_checks: true`) or gate setting
       (`AlwaysRun: true`). #>
    param(
        [Parameter(Mandatory)]$Config,
        [AllowEmptyString()][string]$Body = '',
        [AllowEmptyString()][string]$TargetBranch = '',
        [bool]$RunTests = $true
    )
    $checkGates = @(Get-QueueCheckGates -Config $Config)
    if ($checkGates.Count -eq 0) { return $false }
    if ($Body -and (Get-Command Test-QueueFlag -ErrorAction SilentlyContinue) -and (Test-QueueFlag -Body $Body -Name 'run_checks' -Default $false)) { return $true }
    foreach ($gate in $checkGates) {
        if ([bool](Get-QueueCheckGateSetting -Gate $gate -Name 'AlwaysRun' -Default $false)) { return $true }
    }
    if (-not $RunTests) { return $false }
    if ($Body -and (Get-Command Test-QueueRequiresHumanValidation -ErrorAction SilentlyContinue) -and (Test-QueueRequiresHumanValidation -Body $Body)) { return $false }
    if ($TargetBranch -match '(?i)^experiment/') { return $false }
    return $true
}

function Select-QueueCheckRunGates {
    <# Only the project checks of Gates and the gates they Require: what runs when run_tests asks for no build or test
       gates, and for a task commit that was already fully gated (a fast-forward at publication). #>
    param([object[]]$Gates = @())
    $need = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($g in @($Gates)) { if (Test-QueueCheckGate $g) { foreach ($r in @(Get-QueueCheckRequirements $g)) { $null = $need.Add($r) } } }
    return @(@($Gates) | Where-Object { (Test-QueueCheckGate $_) -or $need.Contains([string]$_.Name) })
}

function Select-QueuePublicationGates {
    <# The gates the publication verifier runs on a candidate. A project's check gates (and what they Require) alone judge the
       task's own commit when it lands as a fast-forward and was already gated in full, or when run_tests asked for no
       build or test gates; every other candidate (an integrated merge, any candidate after a publication gate failed
       with run_tests on, and every candidate of a project WITHOUT check gates) runs every selected gate. #>
    param([object[]]$Gates = @(), [bool]$HasCheckGates, [bool]$IsTaskCommit, [bool]$AfterPublicationFailure, [bool]$RunTests)
    if ($HasCheckGates -and $IsTaskCommit -and (-not $AfterPublicationFailure -or -not $RunTests)) { return @(Select-QueueCheckRunGates -Gates $Gates) }
    return @($Gates)
}

function Get-QueueCheckMaxAttempts {
    <# How many fix rounds a project check may cause in one run: the stricter of the gate's MaxAttempts
       (default 2) and the task's own fix-round limit, shared by completion and integration. #>
    param($Gates, [int]$MaxFixRounds = 2)
    $limit = $MaxFixRounds
    foreach ($gate in @($Gates)) {
        $own = 2
        try { $own = [int](Get-QueueCheckGateSetting -Gate $gate -Name 'MaxAttempts' -Default 2) } catch { $own = 2 }
        if ($own -lt $limit) { $limit = $own }
    }
    return [Math]::Max(0, $limit)
}

function Test-QueueCheckProgramName {
    <# The resolved program: afkmode.exe (the uv install) or afkmode.ps1, nothing else. #>
    param([string]$Path)
    return ([IO.Path]::GetFileName($Path) -match '^afkmode\.(exe|ps1)$')
}

function Get-QueueCheckHostRoot {
    <# The host (main) checkout a task worktree belongs to: the folder holding the shared .git. '' when it cannot be told. #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    try {
        $r = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--git-common-dir')
        if ($r.ExitCode -eq 0 -and ([string]$r.Output).Trim()) {
            $dir = ([string]$r.Output).Trim().Replace('/', '\')
            if (-not [IO.Path]::IsPathRooted($dir)) { $dir = Join-Path $RepoRoot $dir }
            $dir = [IO.Path]::GetFullPath($dir).TrimEnd('\')
            if ([IO.Path]::GetFileName($dir) -ieq '.git') { return (Split-Path -Parent $dir) }
        }
    }
    catch { }
    return ''
}

function Get-QueueCheckHostDirectory {
    <# Where host-owned check processes run: a folder outside the task worktree (the host checkout's run folder),
       so a program name resolves nowhere near the worker's files. In the legacy single-checkout mode (no worktree)
       the host checkout is the worktree and the run folder lies inside it: documented, see README.md. #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    $hostRoot = Get-QueueCheckHostRoot -RepoRoot $RepoRoot
    if ($hostRoot -and ([IO.Path]::GetFullPath($hostRoot).TrimEnd('\') -ine [IO.Path]::GetFullPath($RepoRoot).TrimEnd('\'))) { return (Get-QueueRunRoot -RepoRoot $hostRoot) }
    $parent = Split-Path -Parent ([IO.Path]::GetFullPath($RepoRoot).TrimEnd('\'))
    if ($parent -and (Test-Path -LiteralPath $parent -PathType Container)) { return $parent }
    return $RepoRoot
}

function Resolve-QueueCheckProgram {
    <# The check runner's full path: Gate.Command (an absolute path, or a bare name found on PATH; default afkmode).
       Returns @{ Path; Problem }. The leaf must be afkmode(.exe|.ps1), the name must not be a relative path, and the
       program must lie outside every task worktree and outside the host checkout (and so every LinkedFolders target
       under it): a worker edits those, so a program found there would be the worker's own. #>
    param([Parameter(Mandatory)]$Gate, [Parameter(Mandatory)][string]$RepoRoot)
    $name = [string](Get-QueueCheckGateSetting -Gate $Gate -Name 'Command' -Default 'afkmode')
    if ([IO.Path]::GetFileName($name) -notmatch '^afkmode(\.exe|\.ps1)?$') {
        return @{ Path = ''; Problem = "A Kind: check gate runs the afkmode check runner; Command '$name' is not afkmode. Leave Command out or point it at afkmode.exe." }
    }
    if (-not [IO.Path]::IsPathRooted($name) -and $name -match '[\\/]') {
        return @{ Path = ''; Problem = "Command '$name' is a relative path, which would resolve inside the worker's tree. Use a name on PATH or an absolute path." }
    }
    $path = ''
    if ([IO.Path]::IsPathRooted($name)) { if (Test-Path -LiteralPath $name -PathType Leaf) { $path = $name } }
    else {
        $names = if ($name -match '\.') { @($name) } else { @("$name.exe", "$name.ps1") }
        foreach ($candidate in $names) {
            $found = @(Get-Command $candidate -CommandType Application, ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1)
            if ($found.Count -gt 0) { $path = [string]$found[0].Source; break }
        }
    }
    if (-not $path) { return @{ Path = ''; Problem = '' } }
    $full = [IO.Path]::GetFullPath($path)
    if (-not (Test-QueueCheckProgramName $full)) {
        return @{ Path = ''; Problem = "The check runner resolves to $full; only afkmode.exe or afkmode.ps1 is run." }
    }
    $roots = @([IO.Path]::GetFullPath($RepoRoot))
    $hostRoot = Get-QueueCheckHostRoot -RepoRoot $RepoRoot
    if ($hostRoot) { $roots += [IO.Path]::GetFullPath($hostRoot); $roots += Get-QueueWorktreesRoot -RepoRoot $hostRoot }
    foreach ($root in $roots) {
        if ($full.StartsWith($root.TrimEnd('\', '/') + '\', [StringComparison]::OrdinalIgnoreCase)) {
            return @{ Path = ''; Problem = "The check runner resolves to $full, inside a task worktree or the host checkout; the host never runs a program a worker can edit or reach through a linked folder." }
        }
    }
    return @{ Path = $full; Problem = '' }
}

# ---- Baselines ---------------------------------------------------------------------------------

function Get-QueueCheckSessionId {
    param([Parameter(Mandatory)][int]$IssueNumber, [Parameter(Mandatory)][string]$BaseSha)
    return ('queue-{0}-{1}' -f $IssueNumber, $BaseSha.Substring(0, [Math]::Min(12, $BaseSha.Length)))
}

function New-QueueCheckBaseline {
    <# Mode 'session': compare with the snapshot Session (taken in the worktree, on Base, before the worker
       started). Mode 'base': compare with the commit Base. Base is always the commit the comparison point
       was taken at: it identifies the baseline in the reuse key. Head (optional, e.g. 'HEAD') restricts
       policy-change checks to the committed range Base..Head instead of the live working tree. #>
    param([Parameter(Mandatory)][ValidateSet('session', 'base')][string]$Mode, [string]$Session = '', [Parameter(Mandatory)][string]$Base, [string]$Note = '', [string]$Head = '')
    return @{ Mode = $Mode; Session = $Session; Base = $Base; Note = $Note; Head = $Head }
}

function Set-QueueCheckBaseline {
    <# The gates with every project-check gate carrying Baseline (a copy: the configuration is never changed);
       other gates pass through. A project-check gate without a baseline fails closed when it runs. #>
    param([object[]]$Gates = @(), [Parameter(Mandatory)]$Baseline)
    $out = @()
    foreach ($gate in @($Gates)) {
        if (Test-QueueCheckGate $gate) {
            $copy = @{}
            foreach ($key in @($gate.Keys)) { $copy[$key] = $gate[$key] }
            $copy['CheckBaseline'] = $Baseline
            $out += $copy
        }
        else { $out += $gate }
    }
    return @($out)
}

function Set-QueueCheckEnvironment {
    <# The environment of every host-run check process: the project-local config layer is ignored (a worker writes it,
       and it would change what the check runs), and the working folder is not searched for programs. #>
    param([Parameter(Mandatory)]$StartInfo)
    $StartInfo.EnvironmentVariables['AFKMODE_IGNORE_PROJECT_LOCAL'] = '1'
    $StartInfo.EnvironmentVariables['NoDefaultCurrentDirectoryInExePath'] = '1'
    # Python code a check runs must not leave bytecode a later run would import: none is written, and a cache that is
    # read lives in a folder only the host writes (the working folder, set before this call).
    $StartInfo.EnvironmentVariables['PYTHONDONTWRITEBYTECODE'] = '1'
    if ($StartInfo.WorkingDirectory) { $StartInfo.EnvironmentVariables['PYTHONPYCACHEPREFIX'] = Join-Path $StartInfo.WorkingDirectory 'check-pycache' }
}

function Invoke-QueueCheckProcess {
    <# One bounded run of the check runner (the snapshot, the config digest): returns ExitCode, Stdout, Stderr,
       TimedOut. A host-owned run: the GitHub credential and the project's gate environment are handled as for a gate. #>
    param([Parameter(Mandatory)][string]$Program, [string[]]$Arguments = @(), [Parameter(Mandatory)][string]$WorkingDirectory,
        [int]$TimeoutSeconds = 120, [string]$RunId = '')
    $file = $Program
    $all = @($Arguments)
    if ($Program -match '(?i)\.ps1$') { $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Program) + $all; $file = 'powershell.exe' }
    $psi = New-Object Diagnostics.ProcessStartInfo
    foreach ($name in @($script:QueueProject.GateEnvironment.Keys)) { $psi.EnvironmentVariables[$name] = [string]$script:QueueProject.GateEnvironment[$name] }
    $psi.EnvironmentVariables['AGENT_QUEUE_AGENT'] = '1'
    # A worktree never supplies settings through its git-ignored local.yml, and a program name never resolves
    # from the working folder (Set-QueueCheckEnvironment).
    $psi.FileName = $file
    $psi.Arguments = ($all | ForEach-Object { ConvertTo-NativeArgument ([string]$_) }) -join ' '
    $psi.WorkingDirectory = $WorkingDirectory
    Set-QueueCheckEnvironment -StartInfo $psi
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    if ($RunId -and (Get-Command New-QueueRunMarker -ErrorAction SilentlyContinue)) {
        $psi.EnvironmentVariables[$script:QueueRunMarkerName] = New-QueueRunMarker -RunId $RunId -Role ('check:' + [guid]::NewGuid().ToString('N').Substring(0, 8)) -Checkout $WorkingDirectory
    }
    Remove-QueueGitHubCredential -StartInfo $psi
    $process = New-Object Diagnostics.Process
    $process.StartInfo = $psi
    try {
        if (-not $process.Start()) { throw "Failed to start $file" }
        $out = $process.StandardOutput.ReadToEndAsync()
        $err = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill() } catch { }
            return [pscustomobject]@{ ExitCode = -1; Stdout = ''; Stderr = "timed out after ${TimeoutSeconds}s"; TimedOut = $true }
        }
        $process.WaitForExit()
        $null = [Threading.Tasks.Task]::WaitAll(@($out, $err), 5000)
        return [pscustomobject]@{ ExitCode = [int]$process.ExitCode; Stdout = [string]$out.Result; Stderr = [string]$err.Result; TimedOut = $false }
    }
    finally {
        try { if (-not $process.HasExited) { $process.Kill() } } catch { }
        $process.Dispose()
    }
}

function Initialize-QueueCheckBaseline {
    <# Takes the baseline of a task's check gates before its worker starts: `afkmode check snapshot` of the
       worktree while it still holds exactly the base commit. The session is named after the issue and the base,
       and recorded under StateRoot, so a later run of the same task on the same base reuses it (afkmode keeps
       an existing snapshot) and the work a worker, or a restore, adds afterwards is judged against it.
       Fallback, never an error: a worktree that already holds edits with no earlier snapshot of this base, a
       missing program or a failed snapshot compare with the base commit instead (Mode 'base'). #>
    param([Parameter(Mandatory)][string]$Work, [Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][int]$IssueNumber,
        [Parameter(Mandatory)][string]$BaseSha, [Parameter(Mandatory)]$Gate, [string]$RunId = '')
    # One baseline serves every check of the task: settings allow a single Kind: check gate, so Gate is that gate.
    $fallback = { param($why) New-QueueCheckBaseline -Mode base -Base $BaseSha -Note $why }
    $session = Get-QueueCheckSessionId -IssueNumber $IssueNumber -BaseSha $BaseSha
    $record = Join-Path (Join-Path $StateRoot 'check-baselines') "$session.json"
    $known = $null
    try { $known = Read-QueueJson -Path $record } catch { $known = $null }
    $kept = $null -ne $known -and [string]$known.base -ceq $BaseSha -and [string]$known.work -ieq [IO.Path]::GetFullPath($Work)
    $clean = $false
    try {
        $merging = (Invoke-QueueGit -RepoRoot $Work -Arguments @('rev-parse', '-q', '--verify', 'MERGE_HEAD')).ExitCode -eq 0
        $clean = (-not $merging) -and (Test-QueueWorkingTreeClean -RepoRoot $Work)
    }
    catch { $clean = $false }
    if (-not $clean) {
        if ($kept) { return (New-QueueCheckBaseline -Mode session -Session $session -Base $BaseSha -Note 'the snapshot of an earlier run on this base') }
        return (& $fallback 'the worktree already held edits and no earlier snapshot of this base exists')
    }
    $program = Resolve-QueueCheckProgram -Gate $Gate -RepoRoot $Work
    if (-not $program.Path) { return (& $fallback $(if ($program.Problem) { $program.Problem } else { 'the afkmode program was not found' })) }
    try {
        $seconds = [int](Get-QueueCheckGateSetting -Gate $Gate -Name 'SnapshotTimeoutSeconds' -Default 120)
        $run = Invoke-QueueCheckProcess -Program $program.Path -Arguments @('check', 'snapshot', '--project', $Work, '--session', $session) -WorkingDirectory (Get-QueueCheckHostDirectory -RepoRoot $Work) -TimeoutSeconds $seconds -RunId $RunId
        if ($run.ExitCode -ne 0) { return (& $fallback ("the snapshot failed (exit {0}): {1}" -f $run.ExitCode, ((($run.Stdout + ' ' + $run.Stderr).Trim()) -replace '\s+', ' '))) }
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $record)
        Write-QueueJson -Path $record -Value @{ session = $session; base = $BaseSha; work = [IO.Path]::GetFullPath($Work); issue = $IssueNumber; at = (Get-Date).ToString('o') }
        $created = $true
        try { $parsed = $run.Stdout.Trim() | ConvertFrom-Json; if ($null -ne $parsed -and $parsed.PSObject.Properties['created'] -and -not [bool]$parsed.created) { $created = $false } } catch { }
        $note = if ($created) { 'snapshot taken before the worker started' } else { 'an earlier snapshot of this session was kept (afkmode keeps an existing snapshot); it was not retaken now' }
        return (New-QueueCheckBaseline -Mode session -Session $session -Base $BaseSha -Note $note)
    }
    catch { return (& $fallback "the snapshot could not be taken: $($_.Exception.Message)") }
}

# ---- The command ------------------------------------------------------------------------------

function Resolve-QueueCheckGate {
    <# The runnable form of a project-check gate: Command and Arguments built here, ApprovedCheck set (only this
       function sets it). Returns @{ Gate } or @{ Outcome } (a missing or refused gate). #>
    param([Parameter(Mandatory)]$Gate, [Parameter(Mandatory)][string]$RepoRoot)
    $name = [string]$Gate['Name']
    $program = Resolve-QueueCheckProgram -Gate $Gate -RepoRoot $RepoRoot
    if ($program.Problem) { return @{ Outcome = (New-QueueGateOutcome -Name $name -Kind 'refused' -Detail $program.Problem) } }
    if (-not $program.Path) { return @{ Outcome = (New-QueueGateOutcome -Name $name -Kind 'missing' -Detail "Gate command not found: afkmode (install it on the host: the project's check runner).") } }
    $baseline = $null
    if ($Gate.Contains('CheckBaseline')) { $baseline = $Gate['CheckBaseline'] }
    if ($null -eq $baseline) {
        return @{ Outcome = (New-QueueGateOutcome -Name $name -Kind 'refused' -Detail 'A project check needs a baseline (the task snapshot or a base commit) and this caller gave none.') }
    }
    $arguments = @('check', 'run', '--project', [IO.Path]::GetFullPath($RepoRoot), '--json')
    if ([string]$baseline['Mode'] -eq 'session') { $arguments += @('--session', [string]$baseline['Session']) }
    else { $arguments += @('--base', [string]$baseline['Base']) }
    $resolved = @{}
    foreach ($key in @($Gate.Keys)) { $resolved[$key] = $Gate[$key] }
    $resolved['Command'] = $program.Path
    $resolved['Arguments'] = $arguments
    $resolved['ApprovedCheck'] = $true
    $minutes = 0.0
    if (-not $resolved.ContainsKey('TimeoutMinutes') -or -not [double]::TryParse([string]$resolved['TimeoutMinutes'], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$minutes) -or $minutes -le 0) { $resolved['TimeoutMinutes'] = 10 }
    return @{ Gate = $resolved }
}

function Assert-QueueApprovedCheckLaunch {
    <# The launch guard's explicit approval of a project check (AgentQueue.Godot.ps1 refuses indirect launches by
       pattern). Only the exact command the engine builds passes: the afkmode program, outside the worktree,
       `check run --project <worktree> --json` and one baseline (--session <queue session> or --base <sha>).
       Anything else, or a gate the engine did not resolve itself, is refused. #>
    param([Parameter(Mandatory)]$Gate, [Parameter(Mandatory)][string]$Command, [string[]]$Arguments = @(), [Parameter(Mandatory)][string]$RepoRoot)
    $approved = ($Gate -is [System.Collections.IDictionary] -and $Gate.Contains('ApprovedCheck') -and $Gate['ApprovedCheck'] -eq $true)
    if (-not $approved) { throw 'Project check refused: the engine did not build this command.' }
    if (-not (Test-QueueCheckProgramName $Command)) { throw "Project check refused: '$Command' is not the afkmode program." }
    $full = [IO.Path]::GetFullPath($Command)
    if ($full.StartsWith(([IO.Path]::GetFullPath($RepoRoot).TrimEnd('\', '/') + '\'), [StringComparison]::OrdinalIgnoreCase)) { throw 'Project check refused: the program lies inside the worktree.' }
    $a = @($Arguments | ForEach-Object { [string]$_ })
    $shape = $a.Count -eq 7 -and $a[0] -ceq 'check' -and $a[1] -ceq 'run' -and $a[2] -ceq '--project' -and $a[4] -ceq '--json' -and
        [string]::Equals([IO.Path]::GetFullPath($a[3]), [IO.Path]::GetFullPath($RepoRoot), [StringComparison]::OrdinalIgnoreCase) -and
        (($a[5] -ceq '--session' -and $a[6] -match '^queue-\d+-[0-9a-f]{4,64}$') -or ($a[5] -ceq '--base' -and $a[6] -match '^[0-9a-f]{40,64}$'))
    if (-not $shape) { throw "Project check refused: the arguments are not the engine's check command ($($a -join ' '))." }
}

# ---- The result -------------------------------------------------------------------------------

function Get-QueueCheckField {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property -or $null -eq $property.Value) { return $Default }
    return $property.Value
}

function ConvertFrom-QueueCheckOutput {
    <# The afkmode.findings/1 aggregate on a check run's stdout, or $null: the last line that is a JSON object (a
       provider or wrapper may print other lines before it), else the whole text. #>
    param([AllowEmptyString()][string]$Text)
    $trimmed = ([string]$Text).Trim()
    if (-not $trimmed) { return $null }
    $candidates = @()
    $lines = @($trimmed -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_.StartsWith('{') -and $_.EndsWith('}') })
    if ($lines.Count -gt 0) { $candidates += $lines[$lines.Count - 1] }
    $candidates += $trimmed
    foreach ($candidate in $candidates) {
        $report = $null
        try { $report = $candidate | ConvertFrom-Json } catch { continue }
        if ($null -ne $report -and [string](Get-QueueCheckField $report 'schema' '') -like 'afkmode.findings/*') { return $report }
    }
    return $null
}

function Format-QueueCheckFinding {
    param($Finding)
    $message = ([string](Get-QueueCheckField $Finding 'message' '')).TrimEnd('.')
    $line = '{0}:{1}: [{2} {3}] {4}.' -f (Get-QueueCheckField $Finding 'path' ''), (Get-QueueCheckField $Finding 'line' 0),
        (Get-QueueCheckField $Finding 'severity' 'error'), (Get-QueueCheckField $Finding 'rule' ''), $message
    $fix = [string](Get-QueueCheckField $Finding 'fix' '')
    if ($fix) { $line += " $fix" }
    return $line
}

function Test-QueueCheckFindingBlocks {
    param($Finding)
    return ([string](Get-QueueCheckField $Finding 'severity' 'error') -notin @('warning', 'advisory'))
}

function New-QueueCheckOutcome {
    <# The gate outcome of one check run: exit 0 passed (or skipped), 1 failed (blocking findings: a source
       failure for a worker), anything else 'check-error' (a setup or checker failure: infrastructure, never a
       fix round). Findings, each blocking one on a FAIL line, go into Detail, so they reach the issue's step
       comments and the worker's fix brief like any gate's output. Signature: the blocking findings without
       line numbers, stable across a worker's edits. #>
    param([Parameter(Mandatory)]$Gate, [int]$ExitCode, [int]$Seconds, [string]$StdoutPath, [string]$StderrPath)
    $name = [string]$Gate['Name']
    $text = ''
    if ($StdoutPath -and (Test-Path -LiteralPath $StdoutPath)) { $text = [IO.File]::ReadAllText($StdoutPath) }
    $report = ConvertFrom-QueueCheckOutput -Text $text
    $baseline = $Gate['CheckBaseline']
    $against = if ($null -eq $baseline) { '' } elseif ([string]$baseline['Mode'] -eq 'session') { "snapshot $($baseline['Session'])" } else { "base $([string]$baseline['Base'])" }
    $findings = @(); $warnings = @(); $debt = 0
    if ($null -ne $report) {
        foreach ($f in @(Get-QueueCheckField $report 'findings' @())) { if (Test-QueueCheckFindingBlocks $f) { $findings += $f } else { $warnings += $f } }
        $debt = @(Get-QueueCheckField $report 'debt' @()).Count
    }
    $lines = @()
    $status = [string](Get-QueueCheckField $report 'status' '')
    if ($null -ne $report -and ($ExitCode -eq 0 -or $ExitCode -eq 1)) {
        $changedCount = @(Get-QueueCheckField $report 'changed_paths' @()).Count
        $lines += ('Project check {0} after {1}s against {2}: {3} blocking finding(s), {4} warning(s), {5} existing finding(s) not blocking (debt), {6} changed path(s).' -f $(if ($status) { $status } else { 'exit ' + $ExitCode }), $Seconds, $against, $findings.Count, $warnings.Count, $debt, $changedCount)
        foreach ($f in $findings) { $lines += ('FAIL {0}: {1}' -f (Get-QueueCheckField $f 'check' 'check'), (Format-QueueCheckFinding $f)) }
        foreach ($f in $warnings) { $lines += ('warning {0}: {1}' -f (Get-QueueCheckField $f 'check' 'check'), (Format-QueueCheckFinding $f)) }
        $detail = $lines -join "`n"
        if ($ExitCode -eq 0) { return (New-QueueCheckGateResult -Outcome (New-QueueGateOutcome -Name $name -Kind 'passed' -ExitCode 0 -Seconds $Seconds -Detail $detail) -Report $report) }
        $signature = 'failed:' + ((@($findings | ForEach-Object { '{0}|{1}|{2}|{3}' -f (Get-QueueCheckField $_ 'check' ''), (Get-QueueCheckField $_ 'rule' ''), (Get-QueueCheckField $_ 'path' ''), (Get-QueueCheckField $_ 'subject' '') } | Sort-Object -Unique)) -join ';')
        return (New-QueueCheckGateResult -Outcome (New-QueueGateOutcome -Name $name -Kind 'failed' -ExitCode 1 -Seconds $Seconds -Signature $signature -Detail ($detail + "`nLog: $StdoutPath")) -Report $report)
    }
    # Setup or checker failure, a crash or output that is not a report: the machine or the check's own setup.
    $kind = [string](Get-QueueCheckField $report 'kind' '')
    $message = [string](Get-QueueCheckField $report 'message' '')
    $stderr = ''
    if ($StderrPath -and (Test-Path -LiteralPath $StderrPath)) { $stderr = ((Get-Content -LiteralPath $StderrPath -Tail 15 -Encoding UTF8) -join "`n").Trim() }
    if (-not $message) { $message = ((($text.Trim() -split "`r?`n") | Select-Object -Last 8) -join "`n") }
    $detail = "Project check could not run (exit $ExitCode after ${Seconds}s, against $against)" + $(if ($kind) { ": $kind" } else { '' }) + $(if ($message) { "`n$message" } else { '' }) + $(if ($stderr) { "`nstderr:`n$stderr" } else { '' }) + "`nLog: $StdoutPath"
    # A check that ran out of its own time is the check's timeout (a stall once it repeats), not a machine fault.
    # A timeout of one of afkmode's own git commands (its message starts with git) is not a check that ran long: infrastructure.
    $outKind = if ($kind -eq 'timeout' -and $message -notmatch '^git(\.exe)?\s') { 'timeout' } else { 'check-error' }
    $outcome = New-QueueGateOutcome -Name $name -Kind $outKind -ExitCode $ExitCode -Seconds $Seconds -Signature ($outKind + ':check:' + $kind) -Detail $detail
    return (New-QueueCheckGateResult -Outcome $outcome -Report $report -ErrorKind $kind)
}

function New-QueueCheckGateResult {
    param([Parameter(Mandatory)]$Outcome, $Report = $null, [string]$ErrorKind = '')
    $Outcome | Add-Member -NotePropertyName IsCheck -NotePropertyValue $true -Force
    $Outcome | Add-Member -NotePropertyName CheckErrorKind -NotePropertyValue $ErrorKind -Force
    return $Outcome
}

# ---- Policy changes -------------------------------------------------------------------------------

function ConvertTo-QueueCheckRepoPath {
    <# A command-line argument of a configured check as a repository-relative path with forward slashes, or '' when it
       cannot name one: ./ and ../ are resolved, res:// and {project_root}/${VAR}/ prefixes are dropped, --flag=value
       takes the value, a path outside the repository gives ''. #>
    param([string]$Entry, [Parameter(Mandatory)][string]$RepoRoot)
    $text = ([string]$Entry).Trim().Trim('"', "'")
    if ($text.StartsWith('-') -and $text.Contains('=')) { $text = $text.Substring($text.IndexOf('=') + 1).Trim('"', "'") }
    $text = $text.Replace('\', '/')
    if (-not $text -or $text.StartsWith('-')) { return '' }
    if ($text.StartsWith('res://', [StringComparison]::OrdinalIgnoreCase)) { $text = $text.Substring(6) }
    $text = [regex]::Replace($text, '^(\{project_root\}|\$\{[A-Za-z_][A-Za-z0-9_]*\}|\$[A-Za-z_][A-Za-z0-9_]*)/?', '', 'IgnoreCase')
    if ([IO.Path]::IsPathRooted($text)) {
        $root = ([IO.Path]::GetFullPath($RepoRoot).TrimEnd('\', '/') + '\').Replace('\', '/')
        $full = [IO.Path]::GetFullPath($text).Replace('\', '/')
        if (-not $full.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { return '' }
        $text = $full.Substring($root.Length)
    }
    $stack = New-Object System.Collections.Generic.List[string]
    foreach ($part in ($text -split '/')) {
        if (-not $part -or $part -eq '.') { continue }
        if ($part -eq '..') { if ($stack.Count -eq 0) { return '' }; $stack.RemoveAt($stack.Count - 1); continue }
        $stack.Add($part)
    }
    return ($stack.ToArray() -join '/')
}

function Get-QueueCheckConfiguredCommands {
    <# The argv of every check in the RESOLVED check configuration of the base commit (its committed .afkmode/config.yml
       plus the machine and profile layers, never the project-local one), as afkmode itself reads it: the base config is
       written to a scratch folder and `afkmode config --section check --json` resolves it. Throws when it cannot be read. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Base, [Parameter(Mandatory)][string]$Program)
    $directory = Get-QueueCheckHostDirectory -RepoRoot $RepoRoot
    $scratch = Join-Path $directory ('policy-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $scratch '.afkmode')
    try {
        $show = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('show', "${Base}:.afkmode/config.yml")
        if ($show.ExitCode -eq 0) { [IO.File]::WriteAllText((Join-Path $scratch '.afkmode\config.yml'), ([string]$show.Output + "`n"), [Text.UTF8Encoding]::new($false)) }
        $run = Invoke-QueueCheckProcess -Program $Program -Arguments @('config', '--section', 'check', '--json', '--project', $scratch) -WorkingDirectory $directory -TimeoutSeconds 60
        if ($run.ExitCode -ne 0) { throw "afkmode config exited $($run.ExitCode): $((($run.Stdout + ' ' + $run.Stderr).Trim()) -replace '\s+', ' ')" }
        $section = $run.Stdout.Trim() | ConvertFrom-Json
        $commands = @()
        if ($null -ne $section -and $section.PSObject.Properties['checks']) {
            foreach ($check in @($section.checks)) { if ($null -ne $check -and $check.PSObject.Properties['command']) { $commands += , @(@($check.command) | ForEach-Object { [string]$_ }) } }
        }
        return , $commands
    }
    finally { try { [IO.Directory]::Delete($scratch, $true) } catch { } }
}

function Get-QueueCheckAutoProtected {
    <# The repository paths the base configuration's check commands run or read: each argv entry (and a `-m` module, as
       pkg/mod.py or pkg/mod/) that names a file or folder in the base commit protects that file's whole folder, recursively;
       a folder argument protects itself; a file at the repository root protects only itself. Returns folder prefixes
       ('tools/afkmode/') and root files ('check.py'). #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Base, [Parameter(Mandatory)][string]$Program)
    $protected = New-Object System.Collections.Generic.List[string]
    $configured = Get-QueueCheckConfiguredCommands -RepoRoot $RepoRoot -Base $Base -Program $Program
    foreach ($argv in $configured) {
        $candidates = @()
        for ($i = 0; $i -lt $argv.Count; $i++) {
            $entry = [string]$argv[$i]
            if ($i -gt 0 -and [string]$argv[$i - 1] -ceq '-m' -and $entry -match '^[A-Za-z_][\w.]*$') {
                $module = $entry.Replace('.', '/')
                $candidates += "$module.py"; $candidates += $module
            }
            else {
                $path = ConvertTo-QueueCheckRepoPath -Entry $entry -RepoRoot $RepoRoot
                if ($path) { $candidates += $path }
            }
        }
        foreach ($path in $candidates) {
            $type = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('cat-file', '-t', "${Base}:$path")
            if ($type.ExitCode -ne 0) { continue }
            if (([string]$type.Output).Trim() -eq 'tree') { $protected.Add($path.TrimEnd('/') + '/') }
            else {
                $slash = $path.LastIndexOf('/')
                if ($slash -gt 0) { $protected.Add($path.Substring(0, $slash + 1)) } else { $protected.Add($path) }
            }
        }
    }
    return @($protected.ToArray() | Select-Object -Unique)
}

function Test-QueueCheckPathProtected {
    <# True when Path (repo-relative, forward slashes) is under a protected folder, equals a protected file, or matches a glob
       (`*` and `**` match across folders). A glob without wildcards names a file or a folder. #>
    param([Parameter(Mandatory)][string]$Path, [string[]]$Patterns = @())
    foreach ($raw in @($Patterns)) {
        $pattern = ([string]$raw).Replace('\', '/').Trim()
        if (-not $pattern) { continue }
        if ($pattern.IndexOfAny([char[]]@('*', '?', '[')) -ge 0) {
            if ($Path -like ($pattern -replace '\*\*', '*')) { return $true }
            continue
        }
        $folder = $pattern.TrimEnd('/')
        if ($Path -ieq $folder -or $Path.StartsWith($folder + '/', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-QueueCheckPolicyChanges {
    <# The paths the task changed since Base that the check trusts, found BEFORE any check process starts (git only): anything
       under .afkmode/, the gate's explicit ProtectedPaths, and the folder of every file or folder the base configuration's
       check commands run (Get-QueueCheckAutoProtected). When Head is supplied (e.g. 'HEAD' during publication), compares
       commit-to-commit (Base..Head) instead of the live working tree. The cheap sets are tested first; the configuration
       is read only when something else changed. Throws when the changed paths or the configuration cannot be read. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Base, [Parameter(Mandatory)]$Gate, [Parameter(Mandatory)][string]$Program, [string]$Head = '', [switch]$Detailed)
    $changed = @(Get-QueueChangedPaths -RepoRoot $RepoRoot -Base $Base -Head $Head)
    $hits = @()
    if ($changed.Count -gt 0) {
        $explicit = @('.afkmode/**', '.afkmode') + @(Get-QueueCheckGateSetting -Gate $Gate -Name 'ProtectedPaths' -Default @() | ForEach-Object { [string]$_ })
        $hits = @($changed | Where-Object { Test-QueueCheckPathProtected -Path ([string]$_).Replace('\', '/') -Patterns $explicit })
        if ($hits.Count -eq 0) {
            $auto = @(Get-QueueCheckAutoProtected -RepoRoot $RepoRoot -Base $Base -Program $Program)
            $hits = @($changed | Where-Object { Test-QueueCheckPathProtected -Path ([string]$_).Replace('\', '/') -Patterns $auto })
        }
    }
    if ($Detailed) {
        return [pscustomobject]@{
            Paths = @($hits)
            Base = $Base
            Head = $(if ($Head) { $Head } else { '<working-tree>' })
            TotalChangedCount = $changed.Count
        }
    }
    return @($hits)
}

function New-QueueCheckPolicyOutcome {
    <# policy-changed: the task changed the check's own configuration or a file it names, so a pass proves nothing.
       Parked for the owner (agent:blocked), never a fix round. #>
    param([Parameter(Mandatory)]$Gate, [Parameter(Mandatory)][string[]]$Paths, [int]$Seconds = 0, [string]$Base = '', [string]$Head = '', [int]$TotalChangedCount = -1)
    $context = @()
    if ($Base) { $context += "base=$Base" }
    if ($Head) { $context += "head=$Head" }
    if ($TotalChangedCount -ge 0) { $context += "changed_paths=$TotalChangedCount" }
    $contextLine = if ($context.Count -gt 0) { "`nComparison: $($context -join ', ')" } else { '' }
    $detail = "The project check's own policy changed in this task, so the check was not run:`n" + (@($Paths | Select-Object -First 20 | ForEach-Object { "  $_" }) -join "`n") +
        $(if (@($Paths).Count -gt 20) { "`n  ... and $(@($Paths).Count - 20) more" } else { '' }) + $contextLine +
        "`nThese paths are the check's own configuration or what its commands run (.afkmode/, the gate's ProtectedPaths, the folders of the programs the base configuration runs): a change to them needs the owner's review and its own task."
    $outcome = New-QueueGateOutcome -Name ([string]$Gate['Name']) -Kind 'policy-changed' -ExitCode 0 -Seconds $Seconds -Signature ('policy-changed:' + ((@($Paths | Sort-Object) | Select-Object -First 5) -join ';')) -Detail $detail
    return (New-QueueCheckGateResult -Outcome $outcome)
}

# ---- The reuse key -----------------------------------------------------------------------------

function Get-QueueCheckConfigDirectory {
    $override = [Environment]::GetEnvironmentVariable('AFKMODE_CONFIG_DIR')
    if ($override) { return $override }
    $appData = [Environment]::GetEnvironmentVariable('APPDATA')
    if ($appData) { return (Join-Path $appData 'afkmode') }
    return ''
}

function Clear-QueueCheckDigestCache { $script:QueueCheckConfigDigests = @{} }

function Get-QueueCheckConfigDigest {
    <# A digest of everything the check's result depends on besides the tree: the afkmode version, the resolved check
       list (`afkmode check list --json`) and the whole resolved configuration (`afkmode config --json`), both read with the
       project-local layer ignored. A changed check, path list, timeout, plugin default or machine setting is a different
       gate. Cached in this process by the config files' times (project, profile and machine layers). '' when
       it cannot be read (the gate then simply runs again). #>
    param([Parameter(Mandatory)]$Gate, [Parameter(Mandatory)][string]$RepoRoot)
    $stamp = $RepoRoot
    $files = @(Join-Path $RepoRoot '.afkmode\config.yml')
    $configDir = Get-QueueCheckConfigDirectory
    if ($configDir) { $files += @((Join-Path $configDir 'machine.yml'), (Join-Path $configDir 'profile.yml')) }
    foreach ($path in $files) {
        if (Test-Path -LiteralPath $path -PathType Leaf) { $item = Get-Item -LiteralPath $path; $stamp += "|{0}@{1}@{2}" -f $path, $item.Length, $item.LastWriteTimeUtc.Ticks }
    }
    $stamp += '|env:' + [Environment]::GetEnvironmentVariable('AFKMODE_CONFIG_DIR')
    # Kept for a few minutes only: a long-running watcher must notice an afkmode upgrade or a plugin change.
    $cached = $script:QueueCheckConfigDigests[$stamp]
    if ($null -ne $cached -and ((Get-Date) - $cached.At).TotalMinutes -lt 5) { return [string]$cached.Digest }
    $digest = ''
    try {
        $program = Resolve-QueueCheckProgram -Gate $Gate -RepoRoot $RepoRoot
        if ($program.Path) {
            $directory = Get-QueueCheckHostDirectory -RepoRoot $RepoRoot
            $texts = @()
            foreach ($arguments in @(@('version'), @('check', 'list', '--project', $RepoRoot, '--json'), @('config', '--project', $RepoRoot, '--json'))) {
                $run = Invoke-QueueCheckProcess -Program $program.Path -Arguments $arguments -WorkingDirectory $directory -TimeoutSeconds 60
                if ($run.ExitCode -ne 0 -or -not $run.Stdout.Trim()) { $texts = $null; break }
                $texts += $run.Stdout.Trim()
            }
            if ($null -ne $texts) { $digest = Get-QueueSha256Text -Text ($texts -join "`n--`n") }
        }
    }
    catch { $digest = '' }
    if ($digest) { $script:QueueCheckConfigDigests[$stamp] = @{ Digest = $digest; At = (Get-Date) } }
    return $digest
}

function Get-QueueCheckKeyParts {
    <# What a project check's result depends on besides the tree: the baseline (its mode, session and commit: a run
       against a session snapshot is not a run against the base) and the afkmode version and configuration. #>
    param([Parameter(Mandatory)]$Gate, [string]$RepoRoot = '')
    $baseline = $null
    if ($Gate -is [System.Collections.IDictionary] -and $Gate.Contains('CheckBaseline')) { $baseline = $Gate['CheckBaseline'] }
    $base = if ($null -eq $baseline) { 'no-baseline' } else { [string]$baseline['Base'] }
    $mode = if ($null -eq $baseline) { 'none' } else { [string]$baseline['Mode'] }
    $session = if ($null -eq $baseline) { '' } else { [string]$baseline['Session'] }
    $digest = if ($RepoRoot) { Get-QueueCheckConfigDigest -Gate $Gate -RepoRoot $RepoRoot } else { '' }
    if (-not $digest) { $digest = 'unreadable-' + [guid]::NewGuid().ToString('N') }   # never matches an earlier pass
    return @("check-base:$base", "check-mode:$mode", "check-session:$session", "check-config:$digest")
}

# ---- Forgetting a task's baseline -----------------------------------------------------------------

function Remove-QueueCheckBaselines {
    <# Deletes the check sessions (afkmode's snapshot of the task's base) and the baseline records of an issue (or, with
       OlderThan, every record older than that whose worktree is gone or not kept). Call it while the worktree still
       exists when it can. A failure is a warning, never an error: a leftover is swept later. #>
    param([Parameter(Mandatory)][string]$StateRoot, [int]$IssueNumber = 0, [string]$Work = '', [datetime]$OlderThan = [datetime]::MaxValue, [string]$Command = 'afkmode')
    $dir = Join-Path $StateRoot 'check-baselines'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $done = @()
    $filter = if ($IssueNumber -gt 0) { "queue-$IssueNumber-*.json" } else { 'queue-*.json' }
    foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter $filter -File -ErrorAction SilentlyContinue)) {
        $record = $null
        try { $record = Read-QueueJson -Path $file.FullName } catch { $record = $null }
        $recordWork = if ($null -ne $record -and $record.work) { [string]$record.work } else { '' }
        if ($Work -and $recordWork -and [IO.Path]::GetFullPath($recordWork) -ine [IO.Path]::GetFullPath($Work)) { continue }
        if ($OlderThan -ne [datetime]::MaxValue) {
            $at = $file.LastWriteTime
            try { if ($null -ne $record -and $record.at) { $at = [datetime]$record.at } } catch { }
            $kept = $recordWork -and (Test-Path -LiteralPath (Join-Path $recordWork '.agent-run\kept.json'))
            if (($at -gt $OlderThan) -or $kept) { continue }
        }
        $session = [IO.Path]::GetFileNameWithoutExtension($file.Name)
        try {
            if ($recordWork) {
                $program = Resolve-QueueCheckProgram -Gate @{ Command = $Command } -RepoRoot $(if (Test-Path -LiteralPath $recordWork) { $recordWork } else { $StateRoot })
                if ($program.Path) {
                    $run = Invoke-QueueCheckProcess -Program $program.Path -Arguments @('check', 'forget', '--project', $recordWork, '--session', $session) -WorkingDirectory $StateRoot -TimeoutSeconds 60
                    if ($run.ExitCode -ne 0) { Write-Warning "Could not forget check session ${session}: $($run.Stdout) $($run.Stderr)" }
                }
            }
            [IO.File]::Delete($file.FullName)
            $done += $session
        }
        catch { Write-Warning "Could not remove the check baseline ${session}: $($_.Exception.Message)" }
    }
    return @($done)
}
