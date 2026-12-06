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
            string n = Path.GetFileName(f); if (n == "expired") return ""; return n == "renamed" ? "someone-else" : n; }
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
        if (line.Contains("repos/")) {
            if (login == "eve") return Fail("gh: Not Found (HTTP 404)");
            Console.WriteLine("{\"permissions\":{\"push\":" + (login == "reader" ? "false" : "true") + "}}"); return 0;
        }
        if (line.StartsWith("repo view")) { if (login == "eve") return Fail("GraphQL: Could not resolve to a Repository"); Console.WriteLine("owner/repo"); return 0; }
        if (line.StartsWith("issue list") && line.EndsWith("--json number")) { Console.WriteLine("[{\"number\":7}]"); return 0; }
        if (line.StartsWith("issue list")) { Console.WriteLine("[]"); return 0; }
        return 0;
    }
}
'@
$tokens = @{}
foreach ($name in 'alice', 'bob', 'carol', 'reader', 'eve', 'expired', 'renamed') {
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
$finish = {
    param($Run)
    if (-not $Run.Process.WaitForExit(40000)) { $Run.Process.Kill(); throw 'a fixture process did not end' }
    $text = $Run.Out.Result + $Run.Err.Result
    $null = $printed.AppendLine($text)
    return [pscustomobject]@{ ExitCode = $Run.Process.ExitCode; Text = $text; Json = $(try { ($Run.Out.Result -split '\r?\n' | Where-Object { $_.StartsWith('{') } | Select-Object -Last 1) | ConvertFrom-Json } catch { $null }) }
}
$calls = { @(Get-ChildItem -LiteralPath (Join-Path $state 'calls') -File | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) }

# ---- one process: selection, children, restore ----
$probe = Join-Path $root 'probe.ps1'
[IO.File]::WriteAllText($probe, @'
param([string]$QueueDir, [string]$User, [string]$Dir, [int]$Repeat = 1)
Set-StrictMode -Version Latest; $ErrorActionPreference = 'Stop'
foreach ($m in 'Common', 'Accounts', 'Git', 'LiveRefinement', 'Task', 'Process') { . (Join-Path $QueueDir "AgentQueue.$m.ps1") }
function Get-Login { ((Invoke-Checked gh @('api', 'user') -Capture) | ConvertFrom-Json).login }
$before = @($env:GH_TOKEN, $env:GITHUB_TOKEN, $env:GIT_CONFIG_COUNT, $env:GIT_TERMINAL_PROMPT) -join '|'
$repo = Connect-QueueGitHub -Config @{ GitHubUser = $User } -RepoRoot (Get-QueueRepoRoot) -Write -Git
$r = [ordered]@{ repo = $repo; logins = @() }
for ($i = 0; $i -lt $Repeat; $i++) { $r.logins += Get-Login; Start-Sleep -Milliseconds 120 }
$r.bounded = if (Get-Command Invoke-QueueBoundedNative -ErrorAction SilentlyContinue) { ((Invoke-Checked gh @('api', 'user') -Capture -TimeoutSeconds 20) | ConvertFrom-Json).login } else { $User }
# A slot: cmd.exe, then powershell, adopting what it inherits, from another folder (its worktree).
$child = Join-Path $Dir "child-$User.ps1"
[IO.File]::WriteAllText($child, ". '$(Join-Path $QueueDir 'AgentQueue.Common.ps1')'; `$u = Initialize-QueueGitHubAuth -Config @{ GitHubUser = 'nobody' } -AdoptInherited; `$u + '/' + ((Invoke-Checked gh @('api', 'user') -Capture) | ConvertFrom-Json).login")
Push-Location $env:SystemRoot
try { $r.slot = [string](& cmd.exe /d /c powershell.exe -NoProfile -ExecutionPolicy Bypass -File $child) } finally { Pop-Location }
$fill = Invoke-QueueAuthProcess -File git -Arguments @('credential', 'fill') -InputText "protocol=https`nhost=github.com`n`n"
$r.git_uses_token = $fill.Output -match ('(?m)^password=' + $env:GH_TOKEN + '\r?$')
$r.kept_caller_git_config = [bool](Invoke-Checked git @('config', '--get-regexp', '^url\..*\.insteadof$') -Capture)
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
$r.still = Get-Login
Restore-QueueGitHubAuth
$r.restored = $before -eq (@($env:GH_TOKEN, $env:GITHUB_TOKEN, $env:GIT_CONFIG_COUNT, $env:GIT_TERMINAL_PROMPT) -join '|') -and -not $env:AGENT_QUEUE_GITHUB_USER
$r | ConvertTo-Json -Compress
'@, $utf8)
$ambient = @{ GH_TOKEN = $tokens.bob; GITHUB_TOKEN = 'ambient-github-token' }
# Two queues at once, while bob is the globally active account; alice's even inherits bob's variables.
$a = & $start @($probe, '-QueueDir', $QueueDir, '-User', 'alice', '-Dir', $work, '-Repeat', '12') $ambient
$b = & $start @($probe, '-QueueDir', $QueueDir, '-User', 'bob', '-Dir', $work, '-Repeat', '12')
$a = & $finish $a; $b = & $finish $b
if ($null -eq $a.Json -or $null -eq $b.Json) { Write-Host $a.Text; Write-Host $b.Text; throw 'the authentication probe failed' }
Assert-That ($a.Json.repo -eq 'owner/repo' -and @($a.Json.logins | Select-Object -Unique) -join ',' -eq 'alice' -and $a.Json.bounded -eq 'alice' -and $a.Json.still -eq 'alice') 'gh acts as the configured account although another one is globally active and GH_TOKEN/GITHUB_TOKEN were set'
Assert-That (@($a.Json.logins).Count -eq 12 -and @($b.Json.logins).Count -eq 12 -and @($b.Json.logins | Select-Object -Unique) -join ',' -eq 'bob') 'two queues with different accounts run at once, each as its own'
Assert-That ($a.Json.slot -eq 'alice/alice' -and $b.Json.slot -eq 'bob/bob') 'a slot process (cmd, powershell, another folder) adopts the watcher''s account'
Assert-That ($a.Json.git_uses_token -and $b.Json.git_uses_token) 'git gets this process''s token over a competing stored credential'
Assert-That ($a.Json.kept_caller_git_config) 'GIT_CONFIG_* settings of the caller stay in effect'
Assert-That ($a.Json.agent -match 'NO-TOKEN' -and "$($a.Json.agent),$($a.Json.gate),$($a.Json.job_free)" -notmatch 'HAS-TOKEN' -and $a.Json.gate -match 'NO-TOKEN' -and $a.Json.job_free -match 'NO-TOKEN') 'agents, gates and background jobs start without the credential'
Assert-That ($a.Json.redacted) 'native output that echoes the token is redacted'
Assert-That ($a.Json.restored -and $b.Json.restored) 'the caller''s environment is put back'

# ---- which account ----
$cfgRoot = Join-Path $root 'cfg'
$null = New-Item -ItemType Directory -Force -Path $cfgRoot
$cfgJson = Join-Path $root 'queue-settings.json'
[IO.File]::WriteAllText($cfgJson, '{ "GitHubUser": "alice" }', $utf8)
$pick = Join-Path $root 'pick.ps1'
[IO.File]::WriteAllText($pick, @'
param([string]$QueueDir, [string]$CfgRoot)
. (Join-Path $QueueDir 'AgentQueue.Common.ps1')
$local = Get-QueueConfig -RepoRoot $CfgRoot
$r = [ordered]@{ config = (Get-QueueGitHubUser -Config $local) }
$r.cli = Get-QueueGitHubUser -Config $local -Explicit 'carol'
$r.none = try { Get-QueueGitHubUser -Config @{} } catch { $_.Exception.Message }
$r.bad = try { Get-QueueGitHubUser -Config @{} -Explicit 'x --hostname evil' } catch { $_.Exception.Message }
$r.shipped = try { Get-QueueGitHubUser -Config (Import-PowerShellDataFile -LiteralPath (Join-Path $QueueDir 'queue.defaults.psd1')) } catch { $_.Exception.Message }
$r.kinds = @('https://github.com/o/r.git', 'git@github.com:o/r.git', 'ssh://git@ssh.github.com:443/o/r', 'work-alias:o/r', 'C:\x\r.git', 'C:/x/r.git', '/tmp/r.git', '../r') | ForEach-Object { Get-QueueRemoteKind $_ }   # privacy-scan: allow
$r | ConvertTo-Json -Compress
'@, $utf8)
$p = (& $finish (& $start @($pick, '-QueueDir', $QueueDir, '-CfgRoot', $cfgRoot) @{ AGENT_QUEUE_CONFIG_JSON = $cfgJson; AGENT_QUEUE_CONFIG_JSON_ROOT = $cfgRoot })).Json
Assert-That ($p.config -eq 'alice' -and $p.cli -eq 'carol' -and $p.shipped -match 'GitHubUser') 'account: the command line over the configured GitHubUser; the shipped defaults name none'
Assert-That ($p.none -match 'GitHubUser' -and $p.bad -match 'Invalid GitHub user') 'a missing or malformed account name is refused'
Assert-That ((@($p.kinds) -join ',') -eq 'https,ssh,ssh,ssh,local,local,local,local') 'HTTPS, SSH (with aliases) and local remotes are told apart'

# ---- failures end early, with what to do, and leave nothing behind ----
$fail = Join-Path $root 'fail.ps1'
[IO.File]::WriteAllText($fail, @'
param([string]$QueueDir)
. (Join-Path $QueueDir 'AgentQueue.Common.ps1')
$r = [ordered]@{ clean = $true }
foreach ($u in 'missing', 'expired', 'renamed', 'reader', 'eve') {
    $r[$u] = try { Connect-QueueGitHub -Config @{ GitHubUser = $u } -Repository 'owner/repo' -RepoRoot (Get-QueueRepoRoot) -Write } catch { $_.Exception.Message }
    if ($env:GH_TOKEN -or $env:AGENT_QUEUE_GITHUB_USER -or $env:GIT_CONFIG_COUNT -ne '1') { $r.clean = $false }
}
$r.eve_resolve = try { Connect-QueueGitHub -Config @{ GitHubUser = 'eve' } -RepoRoot (Get-QueueRepoRoot) } catch { $_.Exception.Message }
$embedded = Join-Path $PSScriptRoot 'embedded'
$null = & git init -q $embedded; $null = & git -C $embedded remote add origin 'https://x:sekret-in-url@github.com/o/r.git'   # privacy-scan: allow
$null = Initialize-QueueGitHubAuth -Config @{ GitHubUser = 'alice' }
$r.embedded = try { Assert-QueueGitAuth -RepoRoot $embedded -Push; 'accepted' } catch { $_.Exception.Message }
$null = & git -C $embedded remote set-url origin (Join-Path $PSScriptRoot 'no-such-remote.git')
$r.fetch = try { Assert-QueueGitAuth -RepoRoot $embedded; 'accepted' } catch { $_.Exception.Message }
Restore-QueueGitHubAuth
$r | ConvertTo-Json -Compress
'@, $utf8)
$f = (& $finish (& $start @($fail, '-QueueDir', $QueueDir))).Json
Assert-That ($f.missing -match 'no stored login' -and $f.missing -match 'gh auth login') 'an account without a stored login is refused, with the command that fixes it'
Assert-That ($f.expired -match 'did not accept' -and $f.expired -match 'gh auth login') 'an invalid stored token is refused'
Assert-That ($f.renamed -match "belongs to 'someone-else'") 'a token of another login is refused'
Assert-That ($f.reader -match 'no write access' -and $f.eve -match 'cannot read owner/repo' -and $f.eve_resolve -match 'eve') 'an account without repository access is refused'
Assert-That ($f.embedded -match 'inside its URL' -and $f.embedded -notmatch 'sekret' -and $f.fetch -match 'cannot fetch') 'a credential in the remote URL and a failing fetch are refused'
Assert-That ($f.clean) 'a refused account leaves the environment as it was'

# ---- real entry points: no watcher, no claim ----
$launcher = Join-Path $QueueDir 'START_AGENT_QUEUE.cmd'
$runs = @(
    (& $start @('/d', '/c', $launcher, '/init', '/github-user:alice') @{} 'cmd.exe'),
    (& $start @('/d', '/c', $launcher, '/dry-run', '/parallel:2', '/github-user:alice') $ambient 'cmd.exe'),
    (& $start @((Join-Path $QueueDir 'Start-AgentQueue.ps1'), '-DryRun', '-Parallel', '2', '-GitHubUser', 'alice')),
    (& $start @((Join-Path $QueueDir 'Supervise-AgentQueue.ps1'), 'ready', '-GitHubUser', 'alice')),
    (& $start @((Join-Path $QueueDir 'orchestrator\orch.ps1'), 'ready', '-GitHubUser', 'alice')),
    (& $start @((Join-Path $QueueDir 'Start-AgentQueue.ps1'), '-DryRun', '-GitHubUser', 'missing')))
$done = @($runs | ForEach-Object { & $finish $_ })
for ($i = 0; $i -lt 5; $i++) { if ($done[$i].ExitCode -ne 0) { Write-Host $done[$i].Text } }
$log = & $calls
$asAlice = { param([string]$Pattern) @($log | Where-Object { $_ -match $Pattern }).Count -gt 0 -and @($log | Where-Object { $_ -match $Pattern -and $_ -notmatch '^alice\|' }).Count -eq 0 }
Assert-That ($done[0].ExitCode -eq 0 -and (& $asAlice '\|label create')) 'the launcher''s /init creates labels as /github-user'
Assert-That ($done[1].ExitCode -eq 0 -and $done[2].ExitCode -eq 0 -and $done[1].Text -match 'as alice' -and $done[2].Text -match 'as alice') 'the launcher and Start-AgentQueue.ps1 dry runs work as -GitHubUser'
Assert-That ($done[3].ExitCode -eq 0 -and $done[4].ExitCode -eq 0 -and (& $asAlice '\|issue list')) 'the supervision and orchestrator commands read issues as -GitHubUser'
Assert-That ($done[5].ExitCode -ne 0 -and $done[5].Text -match 'no stored login') 'a watcher without its login does not start'
Assert-That (@($log | Where-Object { $_ -match '\|issue (edit|comment|close|create)' }).Count -eq 0) 'no dry run wrote to an issue'

# ---- nothing global changed, nothing leaked ----
Assert-That ([IO.File]::ReadAllText((Join-Path $state 'active')) -eq 'bob' -and @($log | Where-Object { $_ -match '\|auth (switch|login|logout|setup-git|refresh)' }).Count -eq 0 -and (Get-FileHash -LiteralPath $global).Hash -eq $globalHash) 'the globally active account and the global git configuration are untouched'
$sources = @(Get-ChildItem -LiteralPath $QueueDir -Recurse -File -Include '*.ps1', '*.cmd' | Where-Object { $_.Name -notlike 'Test-*' })
$switches = @($sources | Where-Object { [IO.File]::ReadAllText($_.FullName) -match "(?m)^\s*(&\s*)?gh(\.exe)? auth switch|'auth', 'switch'|config', '--global'" })
Assert-That ($switches.Count -eq 0) 'no queue script switches the gh account or writes the global git configuration'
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
