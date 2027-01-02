Set-StrictMode -Version Latest

# Shared helpers: native commands, GitHub, issue metadata, queue state files. Everything here is
# PowerShell 5.1 compatible (the cmd launchers start Windows PowerShell).

$script:QueueLabels = @(
    @{ Name = 'agent:ready';         Color = '0E8A16'; Description = 'Implementation-ready task waiting for the local agent queue' },
    @{ Name = 'agent:running';       Color = 'FBCA04'; Description = 'Currently owned by the local agent queue' },
    @{ Name = 'agent:done';          Color = '1D76DB'; Description = 'Implemented, checked, committed and closed' },
    @{ Name = 'agent:blocked';       Color = 'D73A4A'; Description = 'The task needs a decision or a missing prerequisite' },
    @{ Name = 'agent:infra-blocked'; Color = 'BFDADC'; Description = 'Queue, tooling or machine problem; work is preserved' },
    @{ Name = 'agent:source-failed'; Color = 'E99695'; Description = 'Tests or host checks failed after implementation; work is preserved' },
    @{ Name = 'agent:checkpoint-after'; Color = '5319E7'; Description = 'Stop the queue after this task completes' },
    @{ Name = 'decision:accept'; Color = '0E8A16'; Description = 'Implement the recommendation' },
    @{ Name = 'decision:alt-1'; Color = '1D76DB'; Description = 'Implement alternative 1' },
    @{ Name = 'decision:alt-2'; Color = '1D76DB'; Description = 'Implement alternative 2' },
    @{ Name = 'decision:alt-3'; Color = '1D76DB'; Description = 'Implement alternative 3' },
    @{ Name = 'decision:amend'; Color = 'FBCA04'; Description = 'Implement the owner amendment' },
    @{ Name = 'decision:reject'; Color = 'D73A4A'; Description = 'Close the decision without implementation' },
    # A finished experiment (requires_human_test_after: true): published to its own branch with its
    # screenshots in the completion comment, left open for the owner to merge or close. Never claimed.
    @{ Name = 'agent:needs-human-validation'; Color = 'C5DEF5'; Description = 'Experiment finished on its own branch; the owner validates, merges or closes it' }
)
$script:QueueBlockedLabels = @('agent:blocked', 'agent:infra-blocked', 'agent:source-failed')
$script:QueueValidationLabel = 'agent:needs-human-validation'
# Host-internal branch namespaces and the usual default branches: never an experiment's target.
$script:QueueExperimentReservedBranches = @('main', 'master', 'HEAD')
$script:QueueExperimentReservedPrefixes = @('agent-recovery/', 'agent-publication/', 'queue/issue-', 'orch/issue-', 'refs/')
# Each project keeps the marker prefix its open issues already carry (Project.MarkerPrefix).
$script:QueueMarkerPrefix = 'agent-queue'
# Claims are comments; watchers that claim within this many seconds of each other race, and the
# earliest wins. A watcher waits QueueClaimSettleSeconds before checking, so a rival's comment is visible.
$script:QueueClaimWindowSeconds = 120
$script:QueueClaimSettleSeconds = 8

function Disable-QueueConsoleQuickEdit {
    <# In a console with QuickEdit on, one click in the window starts a selection, and every write
       to the console then blocks until Esc: the host freezes mid-run and looks stuck. The queue
       window is for watching, so selection is turned off there (right-click paste still works).
       Returns $true when it changed something. #>
    if (-not ('AgentQueueHost.ConsoleMode' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace AgentQueueHost {
    public static class ConsoleMode {
        [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr GetStdHandle(int which);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetConsoleMode(IntPtr handle, out uint mode);
        [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetConsoleMode(IntPtr handle, uint mode);
        public static bool DisableQuickEdit() {
            IntPtr input = GetStdHandle(-10);
            uint mode;
            if (!GetConsoleMode(input, out mode)) return false;
            const uint QuickEdit = 0x40, ExtendedFlags = 0x80;
            if ((mode & QuickEdit) == 0) return false;
            return SetConsoleMode(input, (mode & ~QuickEdit) | ExtendedFlags);
        }
    }
}
'@
    }
    try { return [AgentQueueHost.ConsoleMode]::DisableQuickEdit() } catch { return $false }
}

function Read-QueueEventsTail {
    <# The last Tail lines of a worker's events file, read from its last TailBytes only. Lines longer
       than MaxLineChars (tool output carrying a screenshot) are dropped. `Get-Content -Tail` on a
       15 MB events file with multi-MB lines ran for 10+ minutes of silent CPU, so never use it here. #>
    param([string]$Path, [int]$Tail = 400, [int]$TailBytes = 4MB, [int]$MaxLineChars = 200000)
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return @() }
    $text = ''
    try {
        $fs = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try {
            $start = [Math]::Max([long]0, $fs.Length - $TailBytes)
            [void]$fs.Seek($start, [IO.SeekOrigin]::Begin)
            $buffer = New-Object byte[] ([int]($fs.Length - $start))
            $read = 0
            while ($read -lt $buffer.Length) { $n = $fs.Read($buffer, $read, $buffer.Length - $read); if ($n -le 0) { break }; $read += $n }
            $text = [Text.Encoding]::UTF8.GetString($buffer, 0, $read)
            if ($start -gt 0) { $cut = $text.IndexOf("`n"); $text = if ($cut -ge 0) { $text.Substring($cut + 1) } else { '' } }
        }
        finally { $fs.Dispose() }
    }
    catch { return @() }
    $lines = @($text -split "`n" | Where-Object { $_.Trim() -and $_.Length -le $MaxLineChars })
    if ($lines.Count -gt $Tail) { $lines = @($lines | Select-Object -Last $Tail) }
    return $lines
}

# ---- Host steps ------------------------------------------------------------------------
# What the host is doing between the slot's phases (syncing, gating, waiting for a gate slot or the
# publication lease, reading a worker's events...), so a quiet stretch in slots/<n>.json is explained
# instead of guessed at. A slot child sets the reporter (Invoke-QueueSlot.ps1); elsewhere a step is a
# timestamped console line only. Best effort: a step that cannot be written never stops the host.
$script:QueueStepReporter = $null

function Write-QueueStep {
    param([Parameter(Mandatory)][string]$Step, [string]$Detail = '')
    Write-Host ('{0:HH:mm:ss} step: {1}{2}' -f (Get-Date), $Step, $(if ($Detail) { " ($Detail)" } else { '' }))
    if ($null -eq $script:QueueStepReporter) { return }
    try { & $script:QueueStepReporter $Step $Detail } catch { }
}

function Invoke-Native {
    <# Runs a native command; returns ExitCode and merged Output. Never throws on a non-zero exit. #>
    param([Parameter(Mandatory)][string]$File, [string[]]$Arguments = @(), [string]$WorkingDirectory = '')
    # Both tools emit UTF-8 even when a slot inherits an OEM console. Use explicit stream
    # decoding and a Unicode argument string without changing the watcher's console code page.
    if ([IO.Path]::GetFileName($File) -in @('git', 'git.exe', 'gh', 'gh.exe')) {
        return (Invoke-QueueQuotedNative -File $File -Arguments $Arguments -WorkingDirectory $WorkingDirectory)
    }
    # Windows PowerShell 5.1 (and Legacy argument passing) does not escape a double quote inside an argument:
    # gh received an issue title with quotes as loose words. Such a call is started with C runtime quoting instead.
    $mode = Get-Variable -Name PSNativeCommandArgumentPassing -ValueOnly -ErrorAction SilentlyContinue
    if (($null -eq $mode -or [string]$mode -eq 'Legacy') -and @($Arguments | Where-Object { ([string]$_).Contains('"') }).Count -gt 0) {
        return (Invoke-QueueQuotedNative -File $File -Arguments $Arguments -WorkingDirectory $WorkingDirectory)
    }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    if ($WorkingDirectory) { Push-Location $WorkingDirectory }
    try {
        $lines = @(& $File @Arguments 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    }
    finally {
        if ($WorkingDirectory) { Pop-Location }
        $ErrorActionPreference = $previous
    }
    [pscustomobject]@{ ExitCode = [int]$code; Output = (Protect-QueueGitHubText (($lines -join "`n").Trim())) }
}

function Invoke-Checked {
    param([Parameter(Mandatory)][string]$File, [string[]]$Arguments = @(), [switch]$Capture, [int]$TimeoutSeconds = 0)
    $result = if ($TimeoutSeconds -gt 0) { Invoke-QueueBoundedNative -File $File -Arguments $Arguments -TimeoutSeconds $TimeoutSeconds }
    else { Invoke-Native -File $File -Arguments $Arguments }
    if ($result.ExitCode -ne 0) {
        throw ("{0} {1} failed with exit code {2}: {3}" -f $File, ($Arguments -join ' '), $result.ExitCode, $result.Output)
    }
    if ($Capture) { return $result.Output }
}

function Invoke-QueueBoundedNative {
    # Used by finding publication so a GitHub call cannot hold the repository lock indefinitely.
    param([string]$File, [string[]]$Arguments, [int]$TimeoutSeconds)
    $command = Get-Command $File -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $info = [Diagnostics.ProcessStartInfo]::new($command.Source, (($Arguments | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '))
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::UTF8
    $info.StandardErrorEncoding = [Text.Encoding]::UTF8
    $info.EnvironmentVariables['GH_PROMPT_DISABLED'] = '1'
    $process = Start-QueueNativeWithoutInput -StartInfo $info
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) { throw "$File timed out after ${TimeoutSeconds}s." }
        if (-not [Threading.Tasks.Task]::WaitAll(@($stdout, $stderr), 1000)) { throw "$File did not close its output streams." }
        $output = if ($process.ExitCode -eq 0) { $stdout.Result } else { $stdout.Result + "`n" + $stderr.Result }
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = (Protect-QueueGitHubText $output.Trim()) }
    }
    finally {
        if (-not $process.HasExited) { try { $process.Kill() } catch { } }
        $process.Dispose()
    }
}

function Invoke-QueueQuotedNative {
    <# Invoke-Native for arguments PowerShell 5.1 would pass wrongly: each one quoted by ConvertTo-NativeArgument.
       Same result shape: ExitCode, and stdout then stderr merged and trimmed. #>
    param([Parameter(Mandatory)][string]$File, [string[]]$Arguments = @(), [string]$WorkingDirectory = '')
    $command = Get-Command $File -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $info = [Diagnostics.ProcessStartInfo]::new($command.Source, ((@($Arguments) | ForEach-Object { ConvertTo-NativeArgument ([string]$_) }) -join ' '))
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::UTF8
    $info.StandardErrorEncoding = [Text.Encoding]::UTF8
    $info.WorkingDirectory = if ($WorkingDirectory) { $WorkingDirectory } else { (Get-Location -PSProvider FileSystem).ProviderPath }
    $process = Start-QueueNativeWithoutInput -StartInfo $info
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        # Lines end in LF, as in Invoke-Native.
        $output = ((($stdout.Result.TrimEnd(), $stderr.Result.TrimEnd()) | Where-Object { $_ }) -join "`n").Replace("`r`n", "`n")
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = (Protect-QueueGitHubText $output.Trim()) }
    }
    finally { $process.Dispose() }
}

# Where the settings come from (afkmode config).
. (Join-Path $PSScriptRoot 'AgentQueue.Config.ps1')
# Which GitHub account the queue acts as.
. (Join-Path $PSScriptRoot 'AgentQueue.GitHubAuth.ps1')
# Optional repository binding, worker denied paths, refused gate commands.
. (Join-Path $PSScriptRoot 'AgentQueue.Binding.ps1')
# Who may steer the queue, and the owner-only security policy a task may not change on its own.
. (Join-Path $PSScriptRoot 'AgentQueue.Security.ps1')
# Durable review evidence outside the disposable worktrees.
. (Join-Path $PSScriptRoot 'AgentQueue.Evidence.ps1')

# ---- Engine, project and machine ----------------------------------------------------------------
# The engine (this folder) is shared. The project is the checkout it works for: the launcher sets
# AGENT_QUEUE_PROJECT_ROOT. Without it the engine folder stands in as the project (offline checks).

function Get-QueueEngineRoot { (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path }

function Get-QueueRepoRoot {
    $root = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_PROJECT_ROOT')
    if ([string]::IsNullOrWhiteSpace($root)) { return (Get-QueueEngineRoot) }
    return (Resolve-Path -LiteralPath $root).Path
}

function Get-QueueSharedStateRoot {
    <# Machine-wide account state (cooldowns, usage cache, task cost, in-flight registry) shared by every
       project's watcher. The launcher sets it; without it (offline checks) state stays per project. #>
    $path = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_SHARED_STATE')
    if ([string]::IsNullOrWhiteSpace($path)) { return '' }
    $null = New-Item -ItemType Directory -Force -Path $path
    return $path
}

function Get-QueueAccountStateRoot {
    param([Parameter(Mandatory)][string]$RunRoot)
    $shared = Get-QueueSharedStateRoot
    if ($shared) { return $shared }
    return $RunRoot
}

function Get-QueueConfig {
    <# The engine's own defaults (queue.defaults.psd1), then the project's settings from afkmode (profile,
       project, machine and local layers, merged by `afkmode config --json --section queue`). One merge rule
       everywhere: mappings merge key by key, lists and scalars replace, and a null never overrides a default
       (Merge-QueueSettings). See AgentQueue.Config.ps1. #>
    param([string]$RepoRoot = (Get-QueueRepoRoot))
    # AGENT_QUEUE_CONFIG replaces everything (the self-test's disposable configs).
    $override = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_CONFIG')
    if (-not [string]::IsNullOrWhiteSpace($override)) { return (Import-PowerShellDataFile -LiteralPath $override) }
    $config = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'queue.defaults.psd1')
    return (Merge-QueueSettings -Base $config -Over (Get-QueueResolvedSection -ProjectRoot $RepoRoot))
}

function Get-QueueDefaultWorktreesRoot {
    param([Parameter(Mandatory)][string]$RepoRoot)
    return (Join-Path $RepoRoot '.agent-scratch\worktrees')
}

$script:QueueWorktreesRoots = @{}
function Get-QueueWorktreesRoot {
    <# Where this checkout's new task worktrees go: <WorktreesRoot>\<checkout folder name>, or
       .agent-scratch\worktrees in the checkout when the setting is empty. The folder name keeps projects that
       share one WorktreesRoot apart (a worktree is named by its issue number alone). A path through a link is
       refused: git records the real path, so the queue would not recognise its own worktrees. #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    $checkout = [IO.Path]::GetFullPath($RepoRoot).TrimEnd('\')
    $setting = [string](Get-QueueConfig -RepoRoot $RepoRoot)['WorktreesRoot']
    if ([string]::IsNullOrWhiteSpace($setting)) { return (Get-QueueDefaultWorktreesRoot -RepoRoot $RepoRoot) }
    $key = "$checkout|$setting"
    if ($script:QueueWorktreesRoots.ContainsKey($key)) { return $script:QueueWorktreesRoots[$key] }
    $path = Join-Path ([IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($setting))) (Split-Path -Leaf $checkout)
    for ($dir = New-Object IO.DirectoryInfo($path); $null -ne $dir; $dir = $dir.Parent) {
        if ($null -ne $dir.Parent -and $dir.Exists -and ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "queue.WorktreesRoot goes through a link ($($dir.FullName)). Set it to the real folder." }
    }
    $script:QueueWorktreesRoots[$key] = $path
    return $path
}

function Get-QueueWorktreeList {
    <# The checkout's linked worktrees that still have a folder, as git lists them: Path (backslashes) and
       Branch (full ref, '' when detached). The main checkout, which git lists first, is left out. #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    $list = Invoke-QueueGit -RepoRoot $RepoRoot -Arguments @('worktree', 'list', '--porcelain')
    if ($list.ExitCode -ne 0) { return @() }
    $trees = @()
    foreach ($line in (([string]$list.Output) -split '[\r\n]+')) {
        if ($line -like 'worktree *') { $trees += [pscustomobject]@{ Path = $line.Substring(9).TrimEnd('/').Replace('/', '\'); Branch = '' } }
        elseif ($line -like 'branch *' -and $trees.Count) { $trees[-1].Branch = $line.Substring(7) }
    }
    return @($trees | Select-Object -Skip 1 | Where-Object { Test-Path -LiteralPath $_.Path })
}

function Get-QueueRegisteredTaskWorktrees {
    <# Issue and Path of every task worktree git knows, wherever it is: a folder named <n> on queue/issue-<n>. #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    return @(Get-QueueWorktreeList -RepoRoot $RepoRoot | Where-Object { $_.Branch -match '^refs/heads/queue/issue-(\d+)$' -and (Split-Path -Leaf $_.Path) -eq $Matches[1] } |
            ForEach-Object { [pscustomobject]@{ Issue = [int](Split-Path -Leaf $_.Path); Path = $_.Path } })
}

function Get-QueueWorktreesRoots {
    <# Every folder that may hold this checkout's task worktrees: the configured one, the default one, where
       tasks started before WorktreesRoot was set still are, and any earlier one git still has a task worktree in
       (WorktreesRoot was changed or emptied since). #>
    param([Parameter(Mandatory)][string]$RepoRoot)
    $earlier = @(Get-QueueRegisteredTaskWorktrees -RepoRoot $RepoRoot | ForEach-Object { Split-Path -Parent $_.Path })
    return @(@((Get-QueueWorktreesRoot -RepoRoot $RepoRoot), (Get-QueueDefaultWorktreesRoot -RepoRoot $RepoRoot)) + $earlier | Sort-Object -Unique)
}

$script:QueuePatternCache = $null
function Get-QueuePatternSetting {
    <# One value of the `Patterns` setting, or $Default when it is not set (never throws: a missing config
       is no extra pattern). The resolved settings are kept for the process unless a disposable test config
       (AGENT_QUEUE_CONFIG) is in use, which may change between calls. #>
    param([Parameter(Mandatory)][string]$Name, $Default = '')
    $patterns = $null
    $useCache = [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable('AGENT_QUEUE_CONFIG'))
    if ($useCache -and $null -ne $script:QueuePatternCache) { $patterns = $script:QueuePatternCache }
    else {
        try { $config = Get-QueueConfig; if ($config.ContainsKey('Patterns') -and $config['Patterns'] -is [hashtable]) { $patterns = $config['Patterns'] } } catch { }
        if ($null -eq $patterns) { $patterns = @{} }
        if ($useCache) { $script:QueuePatternCache = $patterns }
    }
    if ($patterns.ContainsKey($Name) -and $null -ne $patterns[$Name]) { return $patterns[$Name] }
    return $Default
}

function Join-QueueRegexAlternatives {
    <# A regex of the built-in alternatives plus a configured one (when it is not empty). #>
    param([Parameter(Mandatory)][string]$Builtin, [string]$Extra = '')
    if ([string]::IsNullOrWhiteSpace($Extra)) { return $Builtin }
    return "(?:$Builtin)|(?:$Extra)"
}

$script:QueueProject = @{ Name = 'the project'; EngineApi = 1; AgentEnvironment = @{}; GateEnvironment = @{}; HumanLaunchers = @(); LinkedFolders = @(); LaunchGuidance = ''
    RefusedCommands = ''; RefusedGateCommands = ''; AllowedPaths = @(); PromptFile = ''; PreflightHint = "the project's preflight gate"
    RepairScope = 'Change only `tools/`, `docs/` or tests. No application code or content. If the cause is in the shared queue engine, say so and name the file.' }

function Initialize-QueueProject {
    <# Reads the project's identity once per process. A project that names an unknown key, another engine
       API or an unsafe marker prefix stops here, before anything is claimed. #>
    param([AllowNull()][hashtable]$Project)
    $api = 1
    if ($null -eq $Project) { throw 'queue.Project is not set: the project identity (Name, EngineApi, MarkerPrefix) belongs in the project''s .afkmode/config.yml (queue: / Project:).' }
    $known = @($script:QueueProject.Keys) + @('MarkerPrefix')
    foreach ($key in @($Project.Keys)) {
        if ($known -notcontains $key) { throw "Unknown Project setting: $key" }
        if ($key -ne 'MarkerPrefix') { $script:QueueProject[$key] = $Project[$key] }
    }
    if ([int]$script:QueueProject.EngineApi -ne $api) { throw "The project needs engine API $($script:QueueProject.EngineApi); this engine is API $api." }
    if ($Project.ContainsKey('MarkerPrefix')) {
        if ([string]$Project.MarkerPrefix -cnotmatch '^[a-z0-9][a-z0-9-]*$') { throw "Invalid MarkerPrefix: $($Project.MarkerPrefix)" }
        $script:QueueMarkerPrefix = [string]$Project.MarkerPrefix
    }
    # The worker's launch hook is a node process: it reads the project's refusals from here.
    $env:AGENT_QUEUE_REFUSED_COMMANDS = [string]$script:QueueProject.RefusedCommands
    $env:AGENT_QUEUE_LAUNCH_GUIDANCE = [string]$script:QueueProject.LaunchGuidance
}

if (-not [string]::IsNullOrWhiteSpace($env:AGENT_QUEUE_PROJECT_ROOT) -and [string]::IsNullOrWhiteSpace($env:AGENT_QUEUE_CONFIG)) {
    Initialize-QueueProject -Project (Get-QueueConfig)['Project']
    $env:AGENT_QUEUE_TEST_PROCESSES = [string](Get-QueuePatternSetting 'TestProcesses')
}
elseif (-not [string]::IsNullOrWhiteSpace($env:AGENT_QUEUE_CONFIG)) {
    # A settings file given directly (the tests): it may carry a Project too.
    $settingsProject = (Get-QueueConfig)['Project']
    if ($settingsProject -is [hashtable] -and $settingsProject.Count -gt 0) { Initialize-QueueProject -Project $settingsProject }
}

function Get-QueueProjectPrompt {
    <# Project additions to a worker prompt, read from the host's checkout (never the worker's). #>
    $file = [string]$script:QueueProject.PromptFile
    if (-not $file) { return '' }
    return "`n`n" + (Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path (Get-QueueRepoRoot) $file))
}

function Set-QueueEnvironmentValue {
    <# Sets a process variable, or removes it when the value is null: .NET 9 and later keep a variable set to empty. #>
    param([Parameter(Mandatory)][string]$Name, [AllowNull()]$Value)
    # Untyped on purpose: a [string] parameter turns $null into ''.
    if ($null -eq $Value) { Remove-Item -LiteralPath "Env:\$Name" -ErrorAction SilentlyContinue }
    else { [Environment]::SetEnvironmentVariable($Name, [string]$Value, 'Process') }
}

function Set-QueueEnvironment {
    <# Sets name/value pairs and returns the previous values, for Restore. #>
    param([Parameter(Mandatory)][hashtable]$Values)
    $previous = @{}
    foreach ($name in @($Values.Keys)) {
        $previous[$name] = [Environment]::GetEnvironmentVariable($name)
        Set-QueueEnvironmentValue -Name $name -Value $(if ($null -eq $Values[$name]) { $null } else { [string]$Values[$name] })
    }
    return $previous
}

function Get-QueueRunRoot {
    param([string]$RepoRoot = (Get-QueueRepoRoot))
    $path = Join-Path $RepoRoot '.agent-run'
    New-Item -ItemType Directory -Force -Path $path | Out-Null
    return $path
}

Add-Type -AssemblyName Microsoft.VisualBasic   # FileSystem.MoveFile, below

function Write-QueueJson {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Value)
    # The new content takes the file's name in one rename that replaces it (MoveFileEx with
    # MOVEFILE_REPLACE_EXISTING, which VB's MoveFile with overwrite uses), so a reader always finds
    # the old or the new file. Move-Item -Force deletes first: a reader or a virus scanner holding the
    # old file open with delete sharing leaves that delete pending, and the move then failed with
    # "Cannot create a file when that file already exists" (a slot crashed on its slot record); between the delete and the move, readers also found no file at all (File.Replace
    # has the same gap). A rename refused while a reader has the file open is retried briefly.
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    $temp = "$full.$([guid]::NewGuid().ToString('N')).tmp"
    [IO.File]::WriteAllText($temp, ($Value | ConvertTo-Json -Depth 20), [Text.UTF8Encoding]::new($false))
    try {
        for ($try = 1; ; $try++) {
            try { [Microsoft.VisualBasic.FileIO.FileSystem]::MoveFile($temp, $full, $true); return }
            catch [IO.IOException] { if ($try -ge 10) { throw } }
            catch [UnauthorizedAccessException] { if ($try -ge 10) { throw } }
            Start-Sleep -Milliseconds (20 * $try)
        }
    }
    finally { if ([IO.File]::Exists($temp)) { try { [IO.File]::Delete($temp) } catch { } } }
}

function Read-QueueJson {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    # A writer replacing the file (Write-QueueJson's move) can deny a read for a few milliseconds on
    # Windows; that is retried briefly instead of reading as "no file". Unparsable content is $null.
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    for ($try = 1; $try -le 4; $try++) {
        try { $text = [IO.File]::ReadAllText($full, [Text.Encoding]::UTF8) }
        catch [IO.FileNotFoundException] { return $null }
        catch [IO.DirectoryNotFoundException] { return $null }
        catch { if ($try -lt 4) { Start-Sleep -Milliseconds (25 * $try); continue }; return $null }
        try { return ($text | ConvertFrom-Json) } catch { return $null }
    }
    return $null
}

# ---- Issue metadata ---------------------------------------------------------------------------

function Get-QueueMetadataBlock {
    <# The first fenced yaml block of an issue body, or the whole body when there is none. #>
    param([AllowEmptyString()][string]$Body)
    $match = [regex]::Match([string]$Body, '(?s)```ya?ml\s*\r?\n(.*?)\r?\n```')
    if ($match.Success) { return $match.Groups[1].Value }
    return [string]$Body
}

function Get-MetadataValue {
    param([AllowEmptyString()][string]$Body, [Parameter(Mandatory)][string]$Name)
    $block = Get-QueueMetadataBlock -Body $Body
    $match = [regex]::Match($block, '(?m)^' + [regex]::Escape($Name) + ':[ \t]*(.*?)[ \t]*$')
    if (-not $match.Success) { return '' }
    $value = $match.Groups[1].Value.Trim()
    # A YAML comment after an unquoted value (`agent: codex  # why`) is not part of it.
    if ($value -notmatch '^["'']') { $value = ($value -replace '(^|\s)#.*$', '').Trim() }
    return $value.Trim('"').Trim("'")
}

function Get-QueueDependencies {
    param([AllowEmptyString()][string]$Body)
    $value = Get-MetadataValue -Body $Body -Name 'depends_on'
    return @([regex]::Matches($value, '\d+') | ForEach-Object { [int]$_.Value })
}

function Get-QueuePriority {
    param([AllowEmptyString()][string]$Body)
    $value = Get-MetadataValue -Body $Body -Name 'priority'
    $parsed = 0
    if ([int]::TryParse($value, [ref]$parsed)) { return $parsed }
    return 50
}

function Get-QueueDifficulty {
    <# The model tier. Omitted means `low`; an unrecognized value (`medium`) means `high`, so a typo never
       sends hard work to the low-tier model unnoticed. Get-QueueAuthoringWarnings reports it. #>
    param([AllowEmptyString()][string]$Body)
    $value = (Get-MetadataValue -Body $Body -Name 'difficulty').ToLowerInvariant()
    # `workload: modeling` (explicit 3D authoring) has a model tier of its own.
    if ((Get-MetadataValue -Body $Body -Name 'workload').ToLowerInvariant() -in @('modeling', '3d-modeling')) { return 'modeling' }
    if ($value -in @('low', 'high', 'complex')) { return $value }
    if ($value) { return 'high' }
    return 'low'
}

function Get-QueueValidationTier {
    <# `validation: light | full` (CLAUDE.md, "Validation scales with risk"); omitted/unknown defaults to light. #>
    param([AllowEmptyString()][string]$Body)
    if ((Get-MetadataValue -Body $Body -Name 'validation').ToLowerInvariant() -eq 'full') { return 'full' }
    return 'light'
}

function Get-QueueCheckinMinutes {
    <# Minutes between judgment check-ins on a running task: `checkin_minutes` from the metadata, else
       30 for difficulty low and 60 for high. Authors raise it for tasks known to be long. #>
    param([AllowEmptyString()][string]$Body)
    $parsed = 0
    if ([int]::TryParse((Get-MetadataValue -Body $Body -Name 'checkin_minutes'), [ref]$parsed) -and $parsed -gt 0) { return $parsed }
    if ((Get-QueueDifficulty -Body $Body) -in @('high', 'complex', 'modeling')) { return 60 }
    return 30
}

# ---- Run time budget --------------------------------------------------------------------
# How long a parallel slot's implementer may work on one run, in ACTIVE minutes (time in the slot's
# 'agent' phase: host gates, reviews, quota waits and earlier attempts do not count). At
# Warn the worker gets a deterministic nudge, at Decide a mandatory budget judgment (or a coded
# fallback), at Max (+ at most one justified extension) a controlled stop and hand-over that keeps
# the work. The runtime half is AgentQueue.Budget.ps1; README.md, "Time budget".

$script:QueueBudgetDefaults = @{
    Enabled = $true
    low = @{ WarnMinutes = 45; DecideMinutes = 90; MaxMinutes = 120 }
    high = @{ WarnMinutes = 120; DecideMinutes = 240; MaxMinutes = 300 }
    ExtensionMinutes = 45; MaxExtensions = 1; FinishGraceMinutes = 15; MaxJudgmentsPerRun = 2; OverrideCeilingMinutes = 600
}

function Get-QueueBudgetOverride {
    <# The issue's own budget: `budget_minutes: N` with `budget_reason: "..."`. A number without a
       reason is ignored (Problem says so): exemptions must say why. #>
    param([AllowEmptyString()][string]$Body)
    $raw = Get-MetadataValue -Body $Body -Name 'budget_minutes'
    $reason = Get-MetadataValue -Body $Body -Name 'budget_reason'
    $minutes = 0.0
    if (-not $raw) { return [pscustomobject]@{ Minutes = 0.0; Reason = ''; Problem = '' } }
    if (-not [double]::TryParse($raw, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$minutes) -or $minutes -le 0) {
        return [pscustomobject]@{ Minutes = 0.0; Reason = ''; Problem = "budget_minutes '$raw' is not a positive number; the difficulty default applies" }
    }
    if (-not $reason.Trim()) { return [pscustomobject]@{ Minutes = 0.0; Reason = ''; Problem = 'budget_minutes is ignored without a budget_reason; the difficulty default applies' } }
    return [pscustomobject]@{ Minutes = $minutes; Reason = $reason.Trim(); Problem = '' }
}

function Get-QueueRunBudgetPolicy {
    <# The thresholds for one run: the config's RunBudget for the difficulty, or the issue override
       (Max = budget_minutes, capped at OverrideCeilingMinutes; Warn and Decide at 3/8 and 3/4 of it,
       the same shape as the low default 45/90/120). #>
    param($Config = $null, [string]$Difficulty = 'low', [double]$OverrideMinutes = 0, [string]$OverrideReason = '')
    $set = @{}
    foreach ($k in $script:QueueBudgetDefaults.Keys) { $set[$k] = $script:QueueBudgetDefaults[$k] }
    if ($Config -is [hashtable] -and $Config.ContainsKey('RunBudget') -and $Config['RunBudget'] -is [hashtable]) {
        foreach ($k in @($Config['RunBudget'].Keys)) { $set[$k] = $Config['RunBudget'][$k] }
    }
    $level = if ($Difficulty -in @('high', 'complex', 'modeling')) { 'high' } else { 'low' }
    $tier = @{}
    foreach ($k in $script:QueueBudgetDefaults[$level].Keys) { $tier[$k] = $script:QueueBudgetDefaults[$level][$k] }
    if ($set[$level] -is [hashtable]) { foreach ($k in @($set[$level].Keys)) { $tier[$k] = $set[$level][$k] } }
    $source = "$level default"
    $max = [double]$tier.MaxMinutes; $warn = [double]$tier.WarnMinutes; $decide = [double]$tier.DecideMinutes
    if ($OverrideMinutes -gt 0 -and $OverrideReason.Trim()) {
        $max = [Math]::Min($OverrideMinutes, [double]$set.OverrideCeilingMinutes)
        $warn = [Math]::Round($max * 3 / 8, 2); $decide = [Math]::Round($max * 3 / 4, 2)
        $source = "issue override ($max min): $($OverrideReason.Trim())"
    }
    return [pscustomobject]@{
        Enabled = [bool]$set.Enabled; Difficulty = $level; WarnMinutes = $warn; DecideMinutes = $decide; MaxMinutes = $max
        ExtensionMinutes = [double]$set.ExtensionMinutes; MaxExtensions = [int]$set.MaxExtensions; FinishGraceMinutes = [double]$set.FinishGraceMinutes
        MaxJudgmentsPerRun = [int]$set.MaxJudgmentsPerRun; Source = $source
    }
}

function Format-QueueBudgetLine {
    <# The packet's line about the worker's own time budget. #>
    param([Parameter(Mandatory)]$Policy)
    if (-not $Policy.Enabled) { return '' }
    return ("- Time budget: {0:0.#} active minutes ({1}). The queue nudges you at {2:0.#} min, asks for a decision at {3:0.#} min (finish, one justified extension, or a hand-over), and stops the run at the limit, keeping your work. Exports, screenshots and scratch files do not count as progress. Record outstanding rendered checks in ``limitations``." -f
        $Policy.MaxMinutes, $Policy.Source, $Policy.WarnMinutes, $Policy.DecideMinutes)
}

function Get-QueueAuthoringWarnings {
    <# What a queued issue's metadata gets wrong about difficulty, validation and budgets (README.md).
       Warnings only: the queue still runs the task, with `light` when `validation` is missing. #>
    param([AllowEmptyString()][string]$Body)
    $warnings = @()
    $declared = (Get-MetadataValue -Body $Body -Name 'difficulty').ToLowerInvariant()
    $tier = Get-QueueDifficulty -Body $Body
    if ($tier -ne 'modeling') {
        if (-not $declared) { $warnings += 'difficulty is not declared, so it is low: declare low, high or complex' }
        elseif ($declared -notin @('low', 'high', 'complex')) { $warnings += "difficulty '$declared' is not low, high or complex; it is treated as $tier" }
    }
    $validation = (Get-MetadataValue -Body $Body -Name 'validation').ToLowerInvariant()
    # What the task changes, not how it is checked: the template's acceptance text itself mentions an
    # validation method as well as the proposed change.
    $sections = @([regex]::Matches($Body, '(?ms)^##\s+(Summary|Goal|Required changes)\b.*?(?=^##\s|\z)') | ForEach-Object { $_.Value })
    $text = $(if ($sections.Count) { $sections -join "`n" } else { [regex]::Replace($Body, '(?ms)^##\s+Acceptance\b.*?(?=^##\s|\z)', '') }).ToLowerInvariant()
    $risky = @([regex]::Matches($text, '\b(save data|save files?|saves|savegame|save format|migrat\w+|controls?|key ?bind\w*|input handling|gestures?|progression|unlock\w*|economy|currency|rewards?)\b') | ForEach-Object { $_.Value } | Select-Object -Unique)
    if (-not $validation) {
        # Missing means light (Get-QueueValidationTier); only a risky change needs the explicit opt-in.
        if ($risky.Count -gt 0) { $warnings += "validation is not declared, so it is light; the body mentions $($risky -join ', '): declare ``validation: full`` for input, save, progression and economy changes" }
    }
    elseif ($validation -notin @('light', 'full')) { $warnings += "validation '$validation' is neither light nor full; it is treated as light" }
    elseif ($validation -eq 'light' -and $risky.Count -gt 0) {
        $warnings += "validation: light, but the body mentions $($risky -join ', '): input, save, progression and economy changes need ``validation: full``"
    }
    $override = Get-QueueBudgetOverride -Body $Body
    if ($override.Problem) { $warnings += $override.Problem }
    return @($warnings)
}

$script:QueueTaskProviders = @('claude', 'codex', 'qwen', 'antigravity')

function Get-QueueTaskAgent {
    <# The issue's provider affinity. `agent: any` (or none) with an `account: <provider>:<name>` pin
       takes the pin's provider, so every path that filters by agent also honours the pin. A pin that
       contradicts an explicit agent keeps the agent; Get-QueueTaskAccountProblem refuses the issue. #>
    param([AllowEmptyString()][string]$Body)
    $value = (Get-MetadataValue -Body $Body -Name 'agent').ToLowerInvariant()
    if ($value -in $script:QueueTaskProviders) { return $value }
    $pin = Get-QueueTaskAccount -Body $Body
    $provider = ($pin -split ':', 2)[0]
    if ($pin -ne 'auto' -and $pin.Contains(':') -and $provider -in $script:QueueTaskProviders) { return $provider }
    return 'any'
}

# ---- Per-issue account pin (README.md, "Pinning a task to an account") ----------------------------
# `account: <provider>:<name>` names one configured account key (Accounts in the queue profile). It is a
# strict pin for the implementation and its fix, resume and rerun rounds: the task waits for that
# account and never falls back to another subscription or to API credits. Omitted or `auto`: normal
# quota-aware selection. A watcher's own -Agent/-Account pins intersect with it.

function Get-QueueTaskAccount {
    <# The issue's account pin as provider:name (provider lower-cased), or 'auto' when it has none. A
       malformed value comes back as written; Get-QueueTaskAccountProblem says what is wrong with it. #>
    param([AllowEmptyString()][string]$Body)
    $value = Get-MetadataValue -Body $Body -Name 'account'
    if (-not $value -or $value -ieq 'auto' -or $value -ieq 'any') { return 'auto' }
    $m = [regex]::Match($value, '^([A-Za-z]+):(\S+)$')
    if ($m.Success) { return ('{0}:{1}' -f $m.Groups[1].Value.ToLowerInvariant(), $m.Groups[2].Value) }
    return $value
}

function Test-QueueAccountPinMatch {
    <# Whether a watcher-wide account pin (-Account: a name or provider:name, as Select-QueueAgentAccount
       reads it) allows the account key provider:name. #>
    param([string]$RunnerAccount = 'auto', [Parameter(Mandatory)][string]$Key)
    if (-not $RunnerAccount -or $RunnerAccount -eq 'auto') { return $true }
    return ($RunnerAccount -eq $Key -or $RunnerAccount -eq ($Key -split ':', 2)[1])
}

function Get-QueueTaskAccountProblem {
    <# '' when the issue's account pin can be honoured by this queue's configuration, else why not and
       how to release it. Static problems only (malformed, unknown, disabled, contradicting the agent or
       the difficulty); a pinned account that is busy, cooling down or short of quota is a wait, decided
       by Select-QueueAgentAccount. Names only the issue's own alias, never other accounts or paths. #>
    param([AllowEmptyString()][string]$Body, $Config = $null)
    $pin = Get-QueueTaskAccount -Body $Body
    if ($pin -eq 'auto') { return '' }
    $release = 'edit the issue''s account: line to a configured provider:name, or to auto to release the pin'
    $m = [regex]::Match($pin, '^([a-z]+):(\S+)$')
    if (-not $m.Success -or $m.Groups[1].Value -notin $script:QueueTaskProviders) {
        return "account '$pin' is not an account key of the form provider:name (provider claude, codex, qwen or antigravity); $release"
    }
    $provider = $m.Groups[1].Value
    $agent = (Get-MetadataValue -Body $Body -Name 'agent').ToLowerInvariant()
    if ($agent -in $script:QueueTaskProviders -and $agent -ne $provider) {
        return "agent: $agent contradicts account: $pin (a $provider account); set agent to $provider or any, or $release"
    }
    $difficulty = Get-QueueDifficulty -Body $Body
    if ($difficulty -eq 'complex' -and $provider -notin @('claude', 'codex')) {
        return "difficulty complex runs only on Claude or Codex, but account: $pin is a $provider account; $release"
    }
    # An explicit Antigravity pin may run modeling work (Select-QueueAgentAccount never routes it there unasked).
    if ($difficulty -eq 'modeling' -and $provider -notin @('claude', 'codex', 'antigravity')) {
        return "difficulty modeling runs only on Claude, Codex or a pinned Antigravity account, but account: $pin is a $provider account; $release"
    }
    if ($null -eq $Config -or -not ($Config -is [hashtable]) -or -not $Config.ContainsKey('Accounts')) { return '' }
    $entry = @(@($Config.Accounts) | Where-Object {
            $null -ne $_ -and ('{0}:{1}' -f ([string]$_.Provider).ToLowerInvariant(), [string]$_.Name) -eq $pin }) | Select-Object -First 1
    if ($null -eq $entry) { return "account '$pin' is not configured on this queue (Accounts in the queue profile); $release" }
    if ($entry -is [hashtable] -and $entry.ContainsKey('Disabled') -and [bool]$entry.Disabled) {
        return "account '$pin' is disabled in the queue profile; enable it there, or $release"
    }
    $kind = if ($entry -is [hashtable] -and $entry.ContainsKey('Kind')) { [string]$entry.Kind } else { '' }
    if ($kind -eq 'api' -and $provider -eq 'claude' -and $difficulty -notin @('high', 'complex', 'modeling')) {
        return "account '$pin' spends API credits, which the queue keeps for high-difficulty tasks; $release"
    }
    return ''
}

function Get-QueueTaskRunnerConflict {
    <# '' when a watcher started with -Agent/-Account may run this issue: the watcher's pins and the
       issue's agent/account pins must intersect. Otherwise why not; the issue is skipped by this watcher
       (not claimed, no slot) and stays ready for a compatible one. #>
    param([AllowEmptyString()][string]$Body, [string]$RunnerAgent = 'auto', [string]$RunnerAccount = 'auto')
    $agent = Get-QueueTaskAgent -Body $Body
    $pin = Get-QueueTaskAccount -Body $Body
    if ($RunnerAgent -and $RunnerAgent -ne 'auto' -and $agent -ne 'any' -and $agent -ne $RunnerAgent) {
        if ($pin -ne 'auto') { return "pinned to account '$pin'; this watcher runs only '$RunnerAgent'" }
        return "pinned to agent '$agent'; this watcher runs '$RunnerAgent'"
    }
    if ($pin -ne 'auto' -and -not (Test-QueueAccountPinMatch -RunnerAccount $RunnerAccount -Key $pin)) {
        return "pinned to account '$pin'; this watcher is pinned to account '$RunnerAccount'"
    }
    return ''
}

function Test-QueueFlag {
    param([AllowEmptyString()][string]$Body, [string]$Name, [bool]$Default = $true)
    $value = (Get-MetadataValue -Body $Body -Name $Name).ToLowerInvariant()
    if ($value -eq 'false') { return $false }
    if ($value -eq 'true') { return $true }
    return $Default
}

function Get-LabelNames {
    param([Parameter(Mandatory)]$Issue)
    return @($Issue.labels | ForEach-Object { [string]$_.name })
}

# ---- Human-validation experiments --------------------------------------------------------
# `requires_human_test_after: true` (the key older issues used) marks a visual
# experiment: the host publishes it to its own explicit, non-default target branch, posts the
# worker's before/after screenshots inline in the completion comment, and leaves the issue open with
# agent:needs-human-validation instead of agent:done. The owner merges or closes it. Only an explicit
# `true` counts; the result's advisory `human_test_recommended` never changes completion.
# Such packets declare `queue_schema: 2`, which hosts older than this change refuse to claim.

function Test-QueueRequiresHumanValidation {
    param([AllowEmptyString()][string]$Body)
    return ((Get-MetadataValue -Body $Body -Name 'requires_human_test_after').ToLowerInvariant() -eq 'true')
}

function Get-QueueExperimentTargetProblem {
    <# '' when an experiment's target_branch is explicit and isolated, else why not. The watcher's
       start branch and DefaultBranch are fallbacks an experiment must never publish to. #>
    param([AllowEmptyString()][string]$Body, $Config = $null, [string]$StartBranch = '')
    $target = Get-MetadataValue -Body $Body -Name 'target_branch'
    if (-not $target) { return 'an experiment (requires_human_test_after: true) needs an explicit target_branch of its own; the default branch fallback is refused' }
    if ($target -notmatch '^[A-Za-z0-9][A-Za-z0-9._/-]*$' -or $target -match '\.\.|//|/$|\.lock$') { return "target_branch '$target' is not a plain branch name" }
    $reserved = @($script:QueueExperimentReservedBranches)
    if ($null -ne $Config -and $Config -is [hashtable] -and $Config.ContainsKey('DefaultBranch') -and [string]$Config.DefaultBranch) { $reserved += [string]$Config.DefaultBranch }
    if ($StartBranch) { $reserved += $StartBranch }
    foreach ($name in $reserved) {
        if ([string]::Equals($target, $name, [StringComparison]::OrdinalIgnoreCase)) { return "target_branch '$target' is a default branch; an experiment publishes only to its own branch" }
    }
    foreach ($prefix in $script:QueueExperimentReservedPrefixes) {
        if ($target.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)) { return "target_branch '$target' is in the queue's own '$prefix' namespace" }
    }
    return ''
}

function Get-QueueAdmissionProblem {
    <# '' when the queue may claim this issue, else why not (metadata, a human-validation hold, or, for a
       bound queue given -Config, a target_branch it does not publish to: Get-QueueTargetBranchProblem).
       Shared by the watcher, the parallel host, the Antigravity batch and the orchestrator, so every claim
       path and every diagnosis gives the same reason. IssueNumber (the issue's own number, when known)
       enables the AllowAnyTargetBranch ownership checks: a task never targets its own recovery refs, and an
       issue whose recovery ref a running task publishes to waits for it (Get-QueueRecoveryTargetHolder).
       Fresh reads the remote and the issues afresh (a claim), instead of the one-minute snapshot. #>
    param([AllowEmptyString()][string]$Body, [string[]]$Labels = @(), $Config = $null, [int]$IssueNumber = 0, [string]$RepoRoot = '', [switch]$Fresh)
    if ($Labels -contains $script:QueueValidationLabel) { return "it is finished and waits for the owner ($script:QueueValidationLabel); the owner merges or closes it, the queue never claims it again" }
    $schema = Get-MetadataValue -Body $Body -Name 'queue_schema'
    if ($schema -notin @('1', '2')) { return 'it must declare queue_schema: 1 (or 2 for an experiment)' }
    if (Test-QueueRequiresHumanValidation -Body $Body) {
        if ($schema -ne '2') { return 'requires_human_test_after: true needs queue_schema: 2, so that a watcher older than the human-validation host cannot claim and close it' }
        $target = Get-QueueExperimentTargetProblem -Body $Body -Config $Config
        if ($target) { return $target }
    }
    if ($null -ne $Config) {
        # A night shift task is claimed only when this host's own settings and record say so (AgentQueue.NightShift.ps1).
        if (Get-Command Get-QueueNightShiftAdmissionProblem -ErrorAction SilentlyContinue) {
            $nightShift = Get-QueueNightShiftAdmissionProblem -Config $Config -Body $Body -IssueNumber $IssueNumber -RepoRoot $RepoRoot
            if ($nightShift) { return $nightShift }
        }
        elseif ((Get-MetadataValue -Body $Body -Name 'kind') -eq 'night-shift') { return 'it is a night shift task, which only the queue watcher runs' }
        # An account pin this queue cannot honour (unknown, disabled, contradicting agent or difficulty):
        # listed with the fix, never claimed, never a slot. A busy or spent pinned account is a wait instead.
        $accountProblem = Get-QueueTaskAccountProblem -Body $Body -Config $Config
        if ($accountProblem) { return $accountProblem }
        # An automatic repair is claimed only within its bounds (AgentQueue.Binding.ps1, "Automatic repairs").
        if ((Test-QueueAutomaticRepair -Body $Body) -and @((Get-QueueRepairBounds -Config $Config).Allowed).Count -eq 0) {
            return 'it is an automatic repair (origin: infra) and Repair.AllowedPaths leaves it no path to change: set Repair.AllowedPaths, or authorize it yourself by changing its origin to owner'
        }
        $branch = Get-QueueTargetBranchProblem -Config $Config -Target (Get-MetadataValue -Body $Body -Name 'target_branch') -Body $Body -IssueNumber $IssueNumber -RepoRoot $RepoRoot -Fresh:$Fresh
        if ($branch) { return $branch }
        if ($IssueNumber -gt 0 -and (Test-QueueAnyTargetBranchEnabled -Config $Config)) {
            $holder = $null
            try { $holder = Get-QueueRecoveryTargetHolder -Config $Config -IssueNumber $IssueNumber -Fresh:$Fresh }
            catch { return "deferred: could not check whether a running task publishes to this issue's recovery refs ($($_.Exception.Message)); retried later" }
            if ($null -ne $holder) { return "deferred: running task #$($holder.Number) publishes to this issue's recovery ref '$($holder.Target)'; claimed once #$($holder.Number) stops running" }
        }
    }
    return ''
}

# ---- Shared state lock ------------------------------------------------------------------------

function Invoke-QueueStateLocked {
    <# Runs Action while holding a host-wide named mutex for Name (usually a state file path), so the
       parallel slots of one watcher never lose each other's read-modify-write updates. A mutex left
       by a crashed process is abandoned, and Windows hands it to the next waiter. #>
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Action, [int]$TimeoutSeconds = 120)
    $__qLockBytes = [Text.Encoding]::UTF8.GetBytes($Name.ToLowerInvariant())
    $__qLockSha = [Security.Cryptography.SHA1]::Create()
    try { $__qLockHash = -join ($__qLockSha.ComputeHash($__qLockBytes) | Select-Object -First 10 | ForEach-Object { $_.ToString('x2') }) } finally { $__qLockSha.Dispose() }
    $__qLockMutex = New-Object Threading.Mutex($false, "Local\AgentQueueHostState-$__qLockHash")
    $__qLockHeld = $false
    try {
        try { $__qLockHeld = $__qLockMutex.WaitOne($TimeoutSeconds * 1000) }
        catch [Threading.AbandonedMutexException] { $__qLockHeld = $true }
        if (-not $__qLockHeld) { throw "Timed out after ${TimeoutSeconds}s waiting for the queue state lock on $Name." }
        & $Action
    }
    finally {
        if ($__qLockHeld) { try { $__qLockMutex.ReleaseMutex() } catch { } }
        $__qLockMutex.Dispose()
    }
}

# ---- Offline GitHub (tests) -------------------------------------------------------------------
# AGENT_QUEUE_FAKE_GITHUB=<dir> routes every GitHub call below to JSON files in <dir>
# (issues/<n>.json), so the self-test can run whole parallel hosts without the network. Child
# processes inherit the variable. Never set it for a real watcher.

function Get-QueueFakeGitHubRoot {
    $root = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_FAKE_GITHUB')
    if ([string]::IsNullOrWhiteSpace($root)) { return '' }
    return $root
}

function Get-QueueFakeIssuePath { param([int]$Number) Join-Path (Join-Path (Get-QueueFakeGitHubRoot) 'issues') "$Number.json" }

function Get-QueueFakeIssues {
    $dir = Join-Path (Get-QueueFakeGitHubRoot) 'issues'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    return @(Get-ChildItem -LiteralPath $dir -Filter '*.json' | ForEach-Object { Read-QueueJson -Path $_.FullName } | Where-Object { $null -ne $_ })
}

function Update-QueueFakeIssue {
    <# Read-modify-write of one fake issue under the state lock. Action gets the issue object. #>
    param([Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][scriptblock]$Action)
    $path = Get-QueueFakeIssuePath -Number $Number
    # Captured under another name: inside the lock, $Action is the lock helper's own parameter.
    $__fakeIssueChange = $Action
    Invoke-QueueStateLocked -Name $path -Action {
        $issue = Read-QueueJson -Path $path
        if ($null -eq $issue) { throw "Fake issue #$Number does not exist." }
        & $__fakeIssueChange $issue
        Write-QueueJson -Path $path -Value $issue
    }
}

function New-QueueFakeIssue {
    <# Test helper: writes an open fake issue. Labels are names. #>
    param([Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][string]$Title, [string]$Body = '',
        [string[]]$Labels = @('agent:ready'), [string]$Author = 'owner', [string]$State = 'OPEN')
    $path = Get-QueueFakeIssuePath -Number $Number
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    Write-QueueJson -Path $path -Value ([ordered]@{
            number = $Number; title = $Title; body = $Body; state = $State; url = "https://github.invalid/owner/repo/issues/$Number"
            author = @{ login = $Author }; createdAt = (Get-Date).ToUniversalTime().ToString('o')
            labels = @($Labels | ForEach-Object { @{ name = $_ } }); comments = @()
        })
}

# ---- GitHub -----------------------------------------------------------------------------------

function Resolve-QueueRepository {
    param([string]$Explicit = '')
    if ($Explicit) { return $Explicit }
    if (Get-QueueFakeGitHubRoot) { return 'owner/repo' }
    return (Invoke-Checked gh @('repo', 'view', '--json', 'nameWithOwner', '--jq', '.nameWithOwner') -Capture)
}

function Get-QueueOpenIssueNumbers {
    param([Parameter(Mandatory)][string]$Repository)
    if (Get-QueueFakeGitHubRoot) { return @(Get-QueueFakeIssues | Where-Object { [string]$_.state -eq 'OPEN' } | ForEach-Object { [int]$_.number }) }
    $json = Invoke-Checked gh @('issue', 'list', '--repo', $Repository, '--state', 'open', '--limit', '500', '--json', 'number') -Capture
    if ([string]::IsNullOrWhiteSpace($json)) { return @() }
    $parsed = ConvertFrom-Json -InputObject $json
    return @(@($parsed) | ForEach-Object { [int]$_.number })
}

function Get-QueueClosedIssueNumbers {
    <# Closed issues that are not still agent:running (their recovery branches are obsolete). #>
    param([Parameter(Mandatory)][string]$Repository)
    if (Get-QueueFakeGitHubRoot) {
        return @(Get-QueueFakeIssues | Where-Object { [string]$_.state -ne 'OPEN' -and (Get-LabelNames -Issue $_) -notcontains 'agent:running' } | ForEach-Object { [string]$_.number })
    }
    $numbers = Invoke-Checked gh @('api', "repos/$Repository/issues?state=closed&per_page=100", '--paginate',
        '--jq', '.[] | select(.pull_request == null) | [.number, .labels[].name] | @tsv') -Capture
    $closed = @()
    foreach ($line in ($numbers -split '[\r\n]+')) {
        $fields = $line -split "`t"
        if ($fields[0] -match '^\d+$' -and $fields -notcontains 'agent:running') { $closed += $fields[0] }
    }
    return $closed
}

function Close-QueueIssue {
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][int]$Number, [string]$Reason = 'completed')
    if (Get-QueueFakeGitHubRoot) { Update-QueueFakeIssue -Number $Number -Action { param($i) $i.state = 'CLOSED' }; return }
    Invoke-Checked gh @('issue', 'close', "$Number", '--repo', $Repository, '--reason', $Reason)
}

function Get-QueueIssueSummaries {
    param([Parameter(Mandatory)][string]$Repository, [string]$Label = 'agent:ready')
    if (Get-QueueFakeGitHubRoot) {
        return @(Get-QueueFakeIssues | Where-Object { [string]$_.state -eq 'OPEN' -and (Get-LabelNames -Issue $_) -contains $Label })
    }
    $json = Invoke-Checked gh @('issue', 'list', '--repo', $Repository, '--state', 'open', '--label', $Label,
        '--limit', '200', '--json', 'number,title,body,labels,author,createdAt') -Capture
    if ([string]::IsNullOrWhiteSpace($json)) { return @() }
    # Windows PowerShell 5.1 emits a parsed JSON array as one wrapped object when piped, so assign
    # it first; @() on the variable then yields the real elements.
    $parsed = ConvertFrom-Json -InputObject $json
    return @($parsed)
}

function Get-QueueIssue {
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][int]$Number, [int]$TimeoutSeconds = 0)
    if (Get-QueueFakeGitHubRoot) {
        $issue = Read-QueueJson -Path (Get-QueueFakeIssuePath -Number $Number)
        if ($null -eq $issue) { throw "gh issue view $Number failed: fake issue not found" }
    }
    else {
        $json = Invoke-Checked gh @('issue', 'view', "$Number", '--repo', $Repository,
            '--json', 'number,title,body,labels,author,state,comments,url') -Capture -TimeoutSeconds $TimeoutSeconds
        $issue = $json | ConvertFrom-Json
    }
    # All consumers of this snapshot (including recovery and completion) use the same provenance
    # boundary. Public discussion is available separately via Get-QueueAllIssueComments.
    $trusted = @(Get-QueueTrustedLogins -Repository $Repository -Config (Get-QueueConfig))
    $hostLogin = if (Get-QueueFakeGitHubRoot) { 'owner' } else { [Environment]::GetEnvironmentVariable('AGENT_QUEUE_GITHUB_USER') }
    $issue.comments = @(Select-QueueControlComments -Comments @($issue.comments) -TrustedLogins $trusted -HostLogin $hostLogin)
    return $issue
}

function Get-QueuePreservedBranch {
    <# The newest preserved-work marker in an issue's comments, or ''. A later discarded marker (the
       owner's stop-issue discard) cancels every earlier one: that work is never restored. #>
    param($Issue)
    $branch = ''
    foreach ($comment in @($Issue.comments)) {
        $body = [string]$comment.body
        if ($body -match ('<!-- ' + $script:QueueMarkerPrefix + '-discarded run=\S+ -->')) { $branch = ''; continue }
        $match = [regex]::Match($body, ('<!-- ' + $script:QueueMarkerPrefix + '-preserved branch=(\S+) -->'))
        if ($match.Success) { $branch = $match.Groups[1].Value }
    }
    return $branch
}

function Set-QueueIssueLabels {
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][int]$Number,
        [string[]]$Add = @(), [string[]]$Remove = @())
    if (Get-QueueFakeGitHubRoot) {
        Update-QueueFakeIssue -Number $Number -Action {
            param($i)
            $names = @(@(Get-LabelNames -Issue $i) | Where-Object { $Remove -notcontains $_ })
            foreach ($a in $Add) { if ($names -notcontains $a) { $names += $a } }
            $i.labels = @($names | ForEach-Object { @{ name = $_ } })
        }
        return
    }
    $arguments = @('issue', 'edit', "$Number", '--repo', $Repository)
    if ($Add.Count -gt 0) { $arguments += @('--add-label', ($Add -join ',')) }
    if ($Remove.Count -gt 0) { $arguments += @('--remove-label', ($Remove -join ',')) }
    if ($arguments.Count -le 5) { return }
    try { Invoke-Checked gh $arguments }
    catch {
        # A repository set up without /init (or before a label was added to the engine) lacks one of the
        # queue's own labels: create the ones gh names and edit again, rather than crash every task.
        $missing = @([regex]::Matches($_.Exception.Message, "'([^']+)' not found") | ForEach-Object { $_.Groups[1].Value } |
            Where-Object { $n = $_; @($script:QueueLabels | Where-Object { $_.Name -eq $n }).Count -gt 0 } | Select-Object -Unique)
        if ($missing.Count -eq 0) { throw }
        foreach ($name in $missing) { Initialize-QueueLabel -Repository $Repository -Name $name }
        Invoke-Checked gh $arguments
    }
}

function Initialize-QueueLabel {
    <# Creates one registered queue label on GitHub if a watcher's repository lacks it (/init not rerun
       since the label was added). Idempotent; offline it does nothing. #>
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][string]$Name)
    if (Get-QueueFakeGitHubRoot) { return }
    $label = @($script:QueueLabels | Where-Object { $_.Name -eq $Name }) | Select-Object -First 1
    if ($null -eq $label) { throw "Unknown queue label $Name." }
    Invoke-Checked gh @('label', 'create', $label.Name, '--repo', $Repository, '--color', $label.Color, '--description', $label.Description, '--force')
}

function Get-QueueCommentKey {
    <# A comment's identity: its GitHub node id, or author+time when a snapshot carries no id. #>
    param([Parameter(Mandatory)]$Comment)
    $id = ''
    if ($Comment.PSObject.Properties.Name -contains 'id') { $id = [string]$Comment.id }
    if ($id) { return $id }
    return ('{0}@{1}' -f [string]$Comment.author.login, [string]$Comment.createdAt)
}

# This public repository must not disclose the owner's local subscription aliases.
# Keep the actual account identity in local logs, scheduling state and other repositories.
function Protect-QueuePublicIssueText {
    param([Parameter(Mandatory)][string]$Repository, [AllowEmptyString()][string]$Text)
    if ($Repository -ine 'Swah/afkmode') { return $Text }
    # Claim format: provider / account / model. Drop only the account field.
    $Text = [regex]::Replace($Text, '(?i)(Claimed by the local agent queue: \x60[^\x60\r\n]+\x60) / \x60[^\x60\r\n]+\x60 / (\x60[^\x60\r\n]+\x60)', '$1 / $2')
    # Fully qualified account keys appear in release reasons, recovery, diagnostics and reports.
    $Text = [regex]::Replace($Text, '(?i)\b(claude|codex|qwen|antigravity|agy):[a-z0-9_.-]+', '$1:[redacted]')
    # Explicit account fields in copied runtime diagnostics and report headers.
    $Text = [regex]::Replace($Text, '(?im)(\b(?:requested[_ -]account|actual[_ -]account|account(?:[_ -](?:name|alias|key))?)\s*[:=]\s*)(?:\x60[^\x60\r\n]+\x60|"[^"\r\n]+"|''[^''\r\n]+''|[a-z0-9_.-]+(?::[a-z0-9_.-]+)?)(?=\s*(?:[|,;]|\r?$))', '$1[redacted]')
    $Text = [regex]::Replace($Text, '(?i)(/ account )[^/\r\n]+(?= / model )', '$1[redacted]')
    return $Text
}

function Add-QueueIssueComment {
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][int]$Number, [Parameter(Mandatory)][string]$Body, [int]$TimeoutSeconds = 0)
    $Body = Protect-QueuePublicIssueText -Repository $Repository -Text $Body
    # Every host comment carries a queue marker, so it is never read back as an owner instruction
    # (the host usually posts with the owner's own gh login).
    if ($Body -notmatch ('<!-- ' + [regex]::Escape($script:QueueMarkerPrefix))) { $Body = "<!-- $script:QueueMarkerPrefix -->`n" + $Body }
    if (Get-QueueFakeGitHubRoot) {
        Update-QueueFakeIssue -Number $Number -Action {
            param($i)
            $n = @($i.comments).Count + 1
            $i.comments = @(@($i.comments) + [pscustomobject]@{ id = "fake-$Number-$n-$([guid]::NewGuid().ToString('N').Substring(0, 6))"
                    author = [pscustomobject]@{ login = 'owner' }; body = $Body; createdAt = (Get-Date).ToUniversalTime().ToString('o')
                    url = "https://github.invalid/owner/repo/issues/$Number#issuecomment-$((Get-Date).Ticks)" })
        }
        return
    }
    $file = Join-Path ([IO.Path]::GetTempPath()) ("queue-comment-{0}.md" -f [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($file, $Body, [Text.UTF8Encoding]::new($false))
        Invoke-Checked gh @('issue', 'comment', "$Number", '--repo', $Repository, '--body-file', $file) -TimeoutSeconds $TimeoutSeconds
    }
    finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
}

function New-QueueFindingIssue {
    <# Plain, unlabelled issue for a worker finding. Never carries an agent:* label, so the queue
       cannot admit it: the owner triages it. #>
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string]$Body,
        [string[]]$Labels = @(), [int]$TimeoutSeconds = 0)
    $Title = Protect-QueuePublicIssueText -Repository $Repository -Text $Title
    $Body = Protect-QueuePublicIssueText -Repository $Repository -Text $Body
    # A caller's `if (...) { @(...) } else { @() }` hands over $null, and under Windows PowerShell 5.1 StrictMode
    # @($Labels).Count of a null [string[]] throws: normalise once.
    $labelList = @($Labels | Where-Object { $_ })
    if (Get-QueueFakeGitHubRoot) {
        $number = Invoke-QueueStateLocked -Name (Join-Path (Get-QueueFakeGitHubRoot) 'next-number') -Action {
            $max = 0; foreach ($i in @(Get-QueueFakeIssues)) { if ([int]$i.number -gt $max) { $max = [int]$i.number } }
            $n = [Math]::Max(1000, $max + 1)
            New-QueueFakeIssue -Number $n -Title $Title -Body $Body -Labels $labelList
            $n
        }
        return "https://github.invalid/owner/repo/issues/$number"
    }
    $file = Join-Path ([IO.Path]::GetTempPath()) ("queue-finding-{0}.md" -f [guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllText($file, $Body, [Text.UTF8Encoding]::new($false))
        $arguments = @('issue', 'create', '--repo', $Repository, '--title', $Title, '--body-file', $file)
        if ($labelList.Count -gt 0) { $arguments += @('--label', ($labelList -join ',')) }
        return (Invoke-Checked gh $arguments -Capture -TimeoutSeconds $TimeoutSeconds)
    }
    finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
}

function Test-QueueIssueClosed {
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][int]$Number)
    if (Get-QueueFakeGitHubRoot) {
        $issue = Read-QueueJson -Path (Get-QueueFakeIssuePath -Number $Number)
        return ($null -eq $issue -or [string]$issue.state -ne 'OPEN')
    }
    $state = Invoke-Checked gh @('issue', 'view', "$Number", '--repo', $Repository, '--json', 'state', '--jq', '.state') -Capture
    return ($state -eq 'CLOSED')
}

function Test-QueueIssueNotPlanned {
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][int]$Number)
    if (Get-QueueFakeGitHubRoot) {
        $issue = Read-QueueJson -Path (Get-QueueFakeIssuePath -Number $Number)
        return ($null -ne $issue.PSObject.Properties['stateReason'] -and [string]$issue.stateReason -eq 'NOT_PLANNED')
    }
    $json = Invoke-Checked gh @('issue', 'view', "$Number", '--repo', $Repository, '--json', 'stateReason') -Capture
    return ([string](ConvertFrom-Json -InputObject $json).stateReason -eq 'NOT_PLANNED')
}

function Get-QueueIssueClosedAt {
    <# When the issue was closed (local time), or $null while it is open. #>
    param([Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][int]$Number)
    if (Get-QueueFakeGitHubRoot) {
        $issue = Read-QueueJson -Path (Get-QueueFakeIssuePath -Number $Number)
        if ($null -eq $issue) { return [datetime]::MinValue }
        if ([string]$issue.state -eq 'OPEN') { return $null }
        if ($issue.PSObject.Properties.Name -contains 'closedAt' -and $issue.closedAt) { return [datetime]$issue.closedAt }
        return [datetime]::MinValue
    }
    # Windows PowerShell 5.1 can split a native --jq argument containing embedded quotes.
    # Request plain JSON and evaluate state locally, so repair-hold checks cannot fail on that quoting.
    $json = Invoke-Checked gh @('issue', 'view', "$Number", '--repo', $Repository, '--json', 'state,closedAt') -Capture
    $issue = ConvertFrom-Json -InputObject $json
    if ([string]$issue.state -ne 'CLOSED') { return $null }
    $at = $issue.closedAt
    if ($null -eq $at -or -not ([string]$at).Trim()) { return [datetime]::MinValue }
    if ($at -is [datetime]) { return $at.ToLocalTime() }
    return ([datetime]::Parse(([string]$at).Trim(), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal)).ToLocalTime()
}

# ---- Selection --------------------------------------------------------------------------------

function Select-QueueIssueByPriority {
    <# Lowest priority number first, then the oldest (lowest) issue number. #>
    param([object[]]$Eligible)
    if (-not $Eligible -or @($Eligible).Count -eq 0) { return $null }
    return (@($Eligible) | Sort-Object -Property @{ Expression = { $_.Priority } }, @{ Expression = { $_.Number } } | Select-Object -First 1)
}

function Get-NextQueueIssue {
    <# The next claimable issue, or $null. An untrusted author and an admission problem (metadata, a
       target branch this queue does not publish to) are reported; labels, title, pins and open
       dependencies are silent. An issue whose account pin does not intersect the watcher's own
       -Agent/-Account pins is skipped with the reason. Deferred: issue (string) -> @{ until; account }; an
       issue waiting for that pinned account is left alone until then, so other ready work goes first. #>
    param(
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)]$Config,
        [string]$RunnerAgent = 'auto',
        [string]$RunnerAccount = 'auto',
        [hashtable]$Deferred = @{},
        [scriptblock]$IsClosed = $null
    )
    $trusted = @(Get-QueueTrustedLogins -Repository $Repository -Config $Config)
    if (-not $IsClosed) { $IsClosed = { param($n) Test-QueueIssueClosed -Repository $Repository -Number $n } }
    $eligible = @()
    foreach ($issue in @(Get-QueueIssueSummaries -Repository $Repository)) {
        $labels = Get-LabelNames -Issue $issue
        if (@($labels | Where-Object { $script:QueueBlockedLabels -contains $_ -or $_ -eq 'agent:running' }).Count -gt 0) { continue }
        if (-not ([string]$issue.title).StartsWith([string]$Config.TitlePrefix)) { continue }
        if ($trusted -notcontains [string]$issue.author.login) {
            Write-Warning ("Skipping ready issue #{0}: authored by {1}, not a trusted author." -f $issue.number, $issue.author.login)
            continue
        }
        $problem = Get-QueueAdmissionProblem -Body ([string]$issue.body) -Labels $labels -Config $Config -IssueNumber ([int]$issue.number)
        if ($problem) {
            Write-Warning ("Skipping ready issue #{0}: {1}." -f $issue.number, $problem)
            continue
        }
        $affinity = Get-QueueTaskAgent -Body $issue.body
        if ((Get-QueueTaskAccount -Body $issue.body) -ne 'auto') {
            $conflict = Get-QueueTaskRunnerConflict -Body $issue.body -RunnerAgent $RunnerAgent -RunnerAccount $RunnerAccount
            if ($conflict) { Write-Warning ("Skipping ready issue #{0}: {1}." -f $issue.number, $conflict); continue }
            # A wait is for the pin it was recorded under: an edited pin is tried again at once.
            $wait = $Deferred[[string]$issue.number]
            if ($null -ne $wait -and [string]$wait.account -eq (Get-QueueTaskAccount -Body $issue.body) -and [datetime]$wait.until -gt (Get-Date)) { continue }
        }
        if ($RunnerAgent -ne 'auto' -and $affinity -ne 'any' -and $affinity -ne $RunnerAgent) { continue }
        $waiting = $false
        foreach ($dependency in @(Get-QueueDependencies -Body $issue.body)) {
            if (-not (& $IsClosed $dependency)) { $waiting = $true; break }
        }
        if ($waiting) { continue }
        $eligible += [pscustomobject]@{ Priority = (Get-QueuePriority -Body $issue.body); Number = [int]$issue.number; Issue = $issue }
    }
    return (Select-QueueIssueByPriority -Eligible $eligible)
}
