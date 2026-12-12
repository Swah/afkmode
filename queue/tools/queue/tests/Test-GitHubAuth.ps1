param([string]$QueueDir, [Parameter(Mandatory)][string]$Scratch)

# Offline checks of AgentQueue.GitHubAuth.ps1 (shared verbatim between repositories). A fake gh.exe with
# two stored logins and a globally active account stands in for GitHub CLI; git is real, against a bare
# remote. Part of Test-AgentQueue.ps1; by itself: powershell -File tests\Test-GitHubAuth.ps1 -Scratch <new folder>.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $QueueDir) { $QueueDir = Split-Path $PSScriptRoot -Parent }
if (-not (Get-Command Assert-That -CommandType Function -ErrorAction SilentlyContinue)) {
    function Assert-That($Condition, [string]$Message) { if (-not $Condition) { throw $Message }; Write-Host "  ok   $Message" }
}
$root = [IO.Path]::GetFullPath((Join-Path $Scratch 'github-auth'))
if (Test-Path -LiteralPath $root) { throw 'Use a fresh scratch directory for the GitHub authentication fixtures.' }
$bin = Join-Path $root 'bin'; $state = Join-Path $root 'state'; $work = Join-Path $root 'work'
$null = New-Item -ItemType Directory -Force -Path $bin, (Join-Path $state 'tokens'), (Join-Path $state 'calls'), $work
$utf8 = New-Object Text.UTF8Encoding($false)
Write-Host 'GitHub account of the queue (fake gh, no network)'

# gh, as far as the queue uses it. GH_TOKEN, then GITHUB_TOKEN, win over the active account, also for
# `auth token --user` (the trap the queue must avoid). Logs the acting login of each call, never a token.
Add-Type -OutputType ConsoleApplication -OutputAssembly (Join-Path $bin 'gh.exe') -TypeDefinition @'
using System; using System.IO;
public static class FakeGh {
    static string State = Environment.GetEnvironmentVariable("FAKE_GH_STATE");
    static string Stored(string user) { var f = Path.Combine(State, "tokens", user); return File.Exists(f) ? File.ReadAllText(f).Trim() : ""; }
    static string Login(string token) {
        foreach (var f in Directory.GetFiles(Path.Combine(State, "tokens"))) if (File.ReadAllText(f).Trim() == token) {
            string n = Path.GetFileName(f); return n == "renamed" ? "someone-else" : n; }
        return "";
    }
    static int Fail(string m) { Console.Error.WriteLine(m); return 1; }
    public static int Main(string[] a) {
        string env = Environment.GetEnvironmentVariable("GH_TOKEN");
        if (String.IsNullOrEmpty(env)) env = Environment.GetEnvironmentVariable("GITHUB_TOKEN");
        string active = File.ReadAllText(Path.Combine(State, "active")).Trim();
        string token = String.IsNullOrEmpty(env) ? Stored(active) : env;
        string login = Login(token), line = String.Join(" ", a);
        File.WriteAllText(Path.Combine(State, "calls", Guid.NewGuid().ToString("N")), login + "|" + line);
        if (line.StartsWith("auth token ")) {
            string t = String.IsNullOrEmpty(env) ? Stored(a[a.Length - 1]) : env;
            if (t == "") return Fail("no oauth token found for github.com account " + a[a.Length - 1]);
            Console.WriteLine(t); return 0;
        }
        if (line.StartsWith("auth switch")) { File.WriteAllText(Path.Combine(State, "active"), a[a.Length - 1]); return 0; }
        if (line == "auth git-credential get") { Console.In.ReadToEnd(); Console.Write("protocol=https\nhost=github.com\nusername=x-access-token\npassword=" + token + "\n"); return 0; }
        if (line.StartsWith("auth git-credential")) return 0;
        if (login == "") return Fail("gh: Bad credentials (HTTP 401)");
        if (line.EndsWith(" user")) { Console.WriteLine("{\"login\":\"" + login + "\"}"); return 0; }
        if (line.Contains("repos/")) { Console.WriteLine("{\"permissions\":{\"push\":true}}"); return 0; }
        if (line.StartsWith("repo view")) { Console.WriteLine("owner/repo"); return 0; }
        if (line.StartsWith("issue list") && line.EndsWith("--json number")) { Console.WriteLine("[{\"number\":7}]"); return 0; }
        if (line.StartsWith("issue list")) { Console.WriteLine("[]"); return 0; }
        return 0;
    }
}
'@
$tokens = @{}
foreach ($name in 'alice', 'bob', 'renamed') {
    $tokens[$name] = 'tok' + [guid]::NewGuid().ToString('N')
    [IO.File]::WriteAllText((Join-Path $state "tokens\$name"), $tokens[$name], $utf8)
}
[IO.File]::WriteAllText((Join-Path $state 'active'), 'bob', $utf8)

# A bare remote stands in for this checkout's origin, so entry points probe fetch and push offline.
$bare = Join-Path $root 'origin.git'
$null = & git init --bare -q $bare
$originUrl = [string](& git -C $QueueDir remote get-url origin)
# A competing credential of the other account, as a credential manager would hold it.
$global = Join-Path $root 'global.gitconfig'
[IO.File]::WriteAllText($global, "[credential]`n`thelper = `"!f() { echo username=bob; echo password=stale-bob; }; f`"`n[credential `"https://github.com`"]`n`tusername = bob`n[safe]`n`tdirectory = *`n", $utf8)
$globalHash = (Get-FileHash -LiteralPath $global).Hash

$start = {
    <# Starts powershell (or cmd) the way an owner's terminal would: fake gh first on PATH, no fake GitHub. #>
    param([string[]]$Arguments, [hashtable]$Environment = @{}, [string]$File = 'powershell.exe')
    $line = ($Arguments | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }) -join ' '
    if ($File -eq 'powershell.exe') { $line = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ' + $line }
    $psi = New-Object Diagnostics.ProcessStartInfo $File, $line
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.WorkingDirectory = $work
    foreach ($key in @($psi.EnvironmentVariables.Keys)) {
        if ($key -match '_QUEUE_FAKE_GITHUB$|_QUEUE_CONFIG(_JSON(_ROOT|_SHA256)?)?$|^(GH|GITHUB)_.*TOKEN$|^GH_TOKEN$|^AGENT_QUEUE_GITHUB_USER$|^PSModulePath$|^GIT_') { $psi.EnvironmentVariables.Remove($key) }
    }
    $psi.EnvironmentVariables['PATH'] = $bin + ';' + $psi.EnvironmentVariables['PATH']
    $psi.EnvironmentVariables['FAKE_GH_STATE'] = $state
    $psi.EnvironmentVariables['GIT_CONFIG_GLOBAL'] = $global
    $psi.EnvironmentVariables['GIT_CONFIG_NOSYSTEM'] = '1'
    $psi.EnvironmentVariables['GIT_CONFIG_COUNT'] = '1'
    $psi.EnvironmentVariables['GIT_CONFIG_KEY_0'] = 'url.' + $bare.Replace('\', '/') + '.insteadOf'
    $psi.EnvironmentVariables['GIT_CONFIG_VALUE_0'] = $originUrl
    foreach ($key in $Environment.Keys) { $psi.EnvironmentVariables[$key] = $Environment[$key] }
    $p = [Diagnostics.Process]::Start($psi)
    return [pscustomobject]@{ Process = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
}
$printed = New-Object Text.StringBuilder
$slowFactor = if (Test-Path variable:script:SlowFactor) { [double]$script:SlowFactor } elseif ($env:AGENT_QUEUE_TEST_CAP_SECONDS -match '^\d{2,5}$' -and [int]$env:AGENT_QUEUE_TEST_CAP_SECONDS -gt 150) { [int]$env:AGENT_QUEUE_TEST_CAP_SECONDS / 150.0 } else { 1.0 }
$fixtureTimeoutMs = [int][Math]::Ceiling(40000 * $slowFactor)
$finish = {
    param($Run)
    if (-not $Run.Process.WaitForExit($fixtureTimeoutMs)) { try { $Run.Process.Kill() } catch { }; throw "a fixture process did not end within $([int][Math]::Ceiling($fixtureTimeoutMs / 1000.0)) s" }
    $Run.Process.WaitForExit()
    $text = $Run.Out.Result + $Run.Err.Result
    $null = $printed.AppendLine($text)
    return [pscustomobject]@{ ExitCode = $Run.Process.ExitCode; Text = $text; Json = $(try { ($Run.Out.Result -split '\r?\n' | Where-Object { $_.StartsWith('{') } | Select-Object -Last 1) | ConvertFrom-Json } catch { $null }) }
}
$calls = { @(Get-ChildItem -LiteralPath (Join-Path $state 'calls') -File | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) }

# ---- one process: the configured account, refusals, and what children inherit ----
$probe = Join-Path $root 'probe.ps1'
[IO.File]::WriteAllText($probe, @'
param([string]$QueueDir, [string]$User, [string]$Dir)
Set-StrictMode -Version Latest; $ErrorActionPreference = 'Stop'
foreach ($m in 'Common', 'Accounts', 'Git', 'LiveRefinement', 'Task', 'Process') { . (Join-Path $QueueDir "AgentQueue.$m.ps1") }
$repo = Connect-QueueGitHub -Config @{ GitHubUser = $User } -RepoRoot (Get-QueueRepoRoot) -Write -Git
$r = [ordered]@{ repo = $repo; login = ((Invoke-Checked gh @('api', 'user') -Capture) | ConvertFrom-Json).login }
$fill = Invoke-QueueAuthProcess -File git -Arguments @('credential', 'fill') -InputText "protocol=https`nhost=github.com`n`n"
$r.git_uses_token = $fill.Output -match ('(?m)^password=' + $env:GH_TOKEN + '\r?$')
$r.redacted = -not (Invoke-Native cmd.exe @('/d', '/c', 'echo', 'x', '%GH_TOKEN%')).Output.Contains($env:GH_TOKEN)
# An agent and a gate get no credential.
$show = Join-Path $Dir "show-$User.cmd"
[IO.File]::WriteAllText($show, "@if defined GH_TOKEN (echo HAS-TOKEN) else (echo NO-TOKEN)`r`n@if defined GITHUB_TOKEN echo HAS-TOKEN`r`n@if defined AGENT_QUEUE_GITHUB_USER echo HAS-TOKEN`r`n")
$seen = New-Object Collections.ArrayList
$null = Invoke-QueueAgentProcess -FilePath $show -Arguments @() -WorkingDirectory $Dir -StderrPath (Join-Path $Dir "agent-$User.err") -StdinText '' -OnLine { param($line) $null = $seen.Add([string]$line) } -MaxMinutes 1 -RunId "auth-$User" -LeftoverGraceSeconds 1
$r.agent = ($seen -join ',')
$null = Invoke-QueueGate -RepoRoot $Dir -Gate @{ Name = 'env'; Command = 'cmd.exe'; Arguments = @('/d', '/c', $show); TimeoutMinutes = 1 } -LogPath (Join-Path $Dir "gate-$User") -RunId "auth-$User"
$r.gate = ([IO.File]::ReadAllText((Join-Path $Dir "gate-$User.out")).Trim() -replace '\s+', ',')
$r.job_free = [string](Invoke-QueueWithoutGitHubCredential { & cmd.exe /d /c $show })
Restore-QueueGitHubAuth
$r.bootstrap = & {
    $before = $env:GH_TOKEN
    function Invoke-QueueSettingsGit($ProjectRoot,$Arguments,$Seconds,$Environment) {
        if ($Arguments -contains 'remote') { return @{ Out = 'https://github.com/owner/repo.git' } }
        if ($Arguments -contains 'fetch') {
            return @{ Code = [int]($Environment.AGENT_QUEUE_GITHUB_USER -ne $User -or $Environment.GH_TOKEN -eq $before) }
        }
        return @{ Out = @() }
    }
    $ctx = @{ Config = @{ GitHubUser = 'bob' }; User = $User; Auth = $null; Failure = ''; Repository = 'owner/repo' }
    $fetch = Invoke-QueueStartupFetch $Dir main $ctx
    $ctx.Repository = 'other/repo'
    $refused = try { $null = Invoke-QueueStartupFetch $Dir main $ctx; $false } catch { $true }
    return ($fetch.Code -eq 0 -and $refused -and $env:GH_TOKEN -eq $before)
}
# A stored token of another login, and a credential inside the remote URL, are refused.
$r.renamed = try { Connect-QueueGitHub -Config @{ GitHubUser = 'renamed' } -Repository 'owner/repo' -RepoRoot (Get-QueueRepoRoot) -Write; 'accepted' } catch { $_.Exception.Message }
$embedded = Join-Path $Dir 'embedded'
$null = & git init -q $embedded; $null = & git -C $embedded remote add origin 'https://x:sekret-in-url@github.com/o/r.git'   # privacy-scan: allow
$null = Initialize-QueueGitHubAuth -Config @{ GitHubUser = $User }
$r.embedded = try { Assert-QueueGitAuth -RepoRoot $embedded -Push; 'accepted' } catch { $_.Exception.Message }
Restore-QueueGitHubAuth
$r | ConvertTo-Json -Compress
'@, $utf8)
$ambient = @{ GH_TOKEN = $tokens.bob; GITHUB_TOKEN = 'ambient-github-token' }
# bob is the globally active account and his token is in the environment; the queue is configured for alice.
$a = & $finish (& $start @($probe, '-QueueDir', $QueueDir, '-User', 'alice', '-Dir', $work) $ambient)
if ($null -eq $a.Json) { Write-Host $a.Text; throw 'the authentication probe failed' }
Assert-That $a.Json.bootstrap 'startup fetch isolates the overridden login and refuses another repository'
Assert-That ($a.Json.repo -eq 'owner/repo' -and $a.Json.login -eq 'alice' -and $a.Json.git_uses_token) 'gh and git act as the configured account although another one is globally active, stored for git, and in GH_TOKEN/GITHUB_TOKEN'
Assert-That ($a.Json.agent -match 'NO-TOKEN' -and "$($a.Json.agent),$($a.Json.gate),$($a.Json.job_free)" -notmatch 'HAS-TOKEN' -and $a.Json.gate -match 'NO-TOKEN' -and $a.Json.job_free -match 'NO-TOKEN') 'agents, gates and background jobs start without the credential'
Assert-That ($a.Json.redacted) 'native output that echoes the token is redacted'
Assert-That ($a.Json.renamed -match "belongs to 'someone-else'" -and $a.Json.embedded -match 'inside its URL' -and $a.Json.embedded -notmatch 'sekret') 'a token of another login and a credential in the remote URL are refused, without echoing the credential'

# ---- a real entry point: works as -GitHubUser, writes nothing ----
$dry = & $finish (& $start @('/d', '/c', (Join-Path $QueueDir 'START_AGENT_QUEUE.cmd'), '/dry-run', '/github-user:alice') $ambient 'cmd.exe')
if ($dry.ExitCode -ne 0) { Write-Host $dry.Text }
$log = & $calls
Assert-That ($dry.ExitCode -eq 0 -and $dry.Text -match 'as alice' -and @($log | Where-Object { $_ -match '\|issue list' }).Count -gt 0 -and @($log | Where-Object { $_ -match '\|issue ' -and $_ -notmatch '^alice\|' }).Count -eq 0 -and
    @($log | Where-Object { $_ -match '\|issue (edit|comment|close|create)' }).Count -eq 0) 'the launcher''s dry run works only as -GitHubUser and writes to no issue'

# ---- nothing global changed, nothing leaked ----
Assert-That ([IO.File]::ReadAllText((Join-Path $state 'active')) -eq 'bob' -and @($log | Where-Object { $_ -match '\|auth (switch|login|logout|setup-git|refresh)' }).Count -eq 0 -and (Get-FileHash -LiteralPath $global).Hash -eq $globalHash) 'the globally active account and the global git configuration are untouched'
$leaks = @()
foreach ($token in $tokens.Values) {
    if ($printed.ToString().Contains($token)) { $leaks += 'console output' }
    foreach ($entry in $log) { if ($entry.Contains($token)) { $leaks += 'a gh command line' } }
}
$scan = @(Get-ChildItem -LiteralPath $root -Recurse -File | Where-Object { $_.FullName -notlike (Join-Path $state 'tokens\*') -and $_.Length -lt 4MB })
$scan += @(Get-ChildItem -LiteralPath (Join-Path (Split-Path -Parent (Split-Path -Parent $QueueDir)) '.agent-run') -Recurse -File -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -gt (Get-Item -LiteralPath $bin).CreationTime -and $_.Length -lt 4MB })
foreach ($file in $scan) {
    $text = try { [IO.File]::ReadAllText($file.FullName) } catch { '' }
    foreach ($token in $tokens.Values) { if ($text.Contains($token)) { $leaks += $file.FullName } }
}
Assert-That ($leaks.Count -eq 0) ("no token in console output, command lines, logs or state files{0}" -f $(if ($leaks.Count) { ': ' + (@($leaks | Select-Object -Unique) -join ', ') } else { '' }))
