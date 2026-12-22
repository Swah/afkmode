Set-StrictMode -Version Latest

# Process-scoped GitHub authentication, shared verbatim by every repository's queue (keep the copies
# byte-identical). The queue acts as one configured account whatever `gh auth switch` last selected:
#   GitHubUser in the queue settings < -GitHubUser / START_AGENT_QUEUE.cmd /github-user:
# The account's stored token is read from GitHub CLI into GH_TOKEN of this process. gh uses it directly;
# git and git-lfs reach it through github-credential.gitconfig, included with GIT_CONFIG_* variables.
# Nothing global changes (no `gh auth switch`, no `git config --global`), so queues with different
# accounts run side by side. The token is never printed, written to a file or put on a command line.
# Queue children that talk to GitHub (slots, the refinement watcher) inherit it; agent CLIs, gates,
# quota probes and the trace monitor are started without it (Remove-QueueGitHubCredential,
# Invoke-QueueWithoutGitHubCredential).
# Called through Common (Get-QueueFakeGitHubRoot, Resolve-QueueRepository): with the fake GitHub of the
# offline tests nothing here runs.

$script:QueueGitHubTokenNames = @('GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN')
$script:QueueGitHubUserName = 'AGENT_QUEUE_GITHUB_USER'
$script:QueueGitHubIncludeFile = Join-Path $PSScriptRoot 'github-credential.gitconfig'
# What Initialize changed, for Restore. Common can be dot-sourced again in one scope; keep the record.
if (-not (Test-Path -LiteralPath 'variable:script:QueueGitHubPrevious')) { $script:QueueGitHubPrevious = $null }

function Set-QueueProcessVariable {
    # Empty means absent: .NET 9 and later would keep an empty variable.
    param([Parameter(Mandatory)][string]$Name, [AllowNull()][AllowEmptyString()][string]$Value)
    if ($Value) { [Environment]::SetEnvironmentVariable($Name, $Value, 'Process') }
    else { Remove-Item -LiteralPath "Env:\$Name" -ErrorAction SilentlyContinue }
}

function Protect-QueueGitHubText {
    <# Removes this process's token, should a native command ever echo it, before text can reach a log. #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if (-not $Text) { return $Text }
    foreach ($name in $script:QueueGitHubTokenNames) {
        $secret = [Environment]::GetEnvironmentVariable($name)
        if ($secret -and $secret.Length -ge 8) { $Text = $Text.Replace($secret, '***') }
    }
    return $Text
}

function Remove-QueueGitHubCredential {
    <# Takes the GitHub credentials out of the environment a child process is about to start with. #>
    param([Parameter(Mandatory)][Diagnostics.ProcessStartInfo]$StartInfo)
    foreach ($name in $script:QueueGitHubTokenNames + $script:QueueGitHubUserName) { $StartInfo.EnvironmentVariables.Remove($name) }
}

function Invoke-QueueWithoutGitHubCredential {
    <# Runs Action (which starts a child that must not inherit the credentials) without them. #>
    param([Parameter(Mandatory)][scriptblock]$Action)
    # Own names: Action runs in a child scope and sees these.
    $__qghSaved = @{}
    foreach ($__qghName in $script:QueueGitHubTokenNames + $script:QueueGitHubUserName) {
        $__qghSaved[$__qghName] = [Environment]::GetEnvironmentVariable($__qghName)
        Set-QueueProcessVariable $__qghName ''
    }
    try { & $Action }
    finally { foreach ($__qghName in $__qghSaved.Keys) { Set-QueueProcessVariable $__qghName $__qghSaved[$__qghName] } }
}

function Invoke-QueueAuthProcess {
    <# One bounded, non-interactive gh or git call; stdout and stderr stay apart because stdout can be a
       credential. Callers never put Output in a message; Error is redacted. Arguments are fixed words,
       refs and slugs: anything needing quotes is refused. #>
    param([Parameter(Mandatory)][string]$File, [Parameter(Mandatory)][string[]]$Arguments, [string]$WorkingDirectory = '',
        [string]$InputText = '', [int]$TimeoutSeconds = 45, [switch]$WithoutToken)
    foreach ($argument in $Arguments) { if ($argument -match '[\s"]' -or -not $argument) { throw "Unsupported argument for $File." } }
    $command = Get-Command $File -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $command) { throw "Required command is not on PATH: $File" }
    $psi = New-Object Diagnostics.ProcessStartInfo $command.Source, ($Arguments -join ' ')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.EnvironmentVariables['GH_PROMPT_DISABLED'] = '1'
    if ($WithoutToken) { Remove-QueueGitHubCredential -StartInfo $psi }
    # Windows PowerShell writes the console input encoding's BOM to a child's stdin; start without one.
    $previousInput = $null
    try { $previousInput = [Console]::InputEncoding; [Console]::InputEncoding = New-Object Text.UTF8Encoding($false) } catch { $previousInput = $null }
    try { $process = [Diagnostics.Process]::Start($psi) }
    finally { if ($null -ne $previousInput) { try { [Console]::InputEncoding = $previousInput } catch { } } }
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        try {
            if ($InputText) { $bytes = [Text.Encoding]::ASCII.GetBytes($InputText); $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length) }
            $process.StandardInput.Close()
        }
        catch [IO.IOException] { }   # the process ended before it read its input
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            # git's transport runs as children that a plain Kill would leave behind.
            try { $null = & (Join-Path $env:SystemRoot 'System32\taskkill.exe') /PID $process.Id /T /F 2>&1 } catch { }
            return [pscustomobject]@{ ExitCode = -1; Output = ''; Error = "timed out after $TimeoutSeconds s" }
        }
        if (-not [Threading.Tasks.Task]::WaitAll(@($stdout, $stderr), 5000)) {
            return [pscustomobject]@{ ExitCode = -1; Output = ''; Error = 'did not close its output' }
        }
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $stdout.Result.Trim(); Error = (Protect-QueueGitHubText $stderr.Result.Trim()) }
    }
    finally { $process.Dispose() }
}

function Get-QueueGitHubUser {
    <# The account this queue acts as: -GitHubUser, else GitHubUser of the merged queue configuration. #>
    param([Parameter(Mandatory)]$Config, [string]$Explicit = '')
    $user = $Explicit.Trim()
    if (-not $user -and $Config -is [Collections.IDictionary] -and $Config.Contains('GitHubUser')) { $user = ([string]$Config['GitHubUser']).Trim() }
    if (-not $user) {
        throw 'No GitHub account is configured for the queue. Set queue.GitHubUser in the profile or machine.yml of the afkmode configuration (the login this machine acts as), or pass -GitHubUser (/github-user:<name>).'
    }
    if ($user -notmatch '^[A-Za-z0-9](?:[A-Za-z0-9_-]{0,99})$') { throw "Invalid GitHub user name '$user'." }
    return $user
}

function Get-QueueGitHubStoredToken {
    param([Parameter(Mandatory)][string]$User)
    # With GH_TOKEN or GITHUB_TOKEN set, `gh auth token --user` answers with that variable instead of
    # the stored token, so it runs without them.
    $result = Invoke-QueueAuthProcess -File gh -Arguments @('auth', 'token', '--hostname', 'github.com', '--user', $User) -WithoutToken
    if ($result.ExitCode -ne 0 -or $result.Output -notmatch '^\S+$') {
        throw ("GitHub CLI has no stored login for '{0}' on github.com{1}. Log in with: gh auth login --hostname github.com (as {0}; check with gh auth status), update gh to 2.40 or newer if --user is unknown, or choose another account with GitHubUser in the queue settings or /github-user:<name>." -f
            $User, $(if ($result.Error) { " ($($result.Error))" } else { '' }))
    }
    return $result.Output
}

function Set-QueueGitHubVariable {
    param([Parameter(Mandatory)][string]$Name, [AllowNull()][AllowEmptyString()][string]$Value)
    if (-not $script:QueueGitHubPrevious.ContainsKey($Name)) { $script:QueueGitHubPrevious[$Name] = [Environment]::GetEnvironmentVariable($Name) }
    Set-QueueProcessVariable $Name $Value
}

function Restore-QueueGitHubAuth {
    <# Puts this process's environment back (an entry point run inside someone's own PowerShell session
       must not leave the queue's account in it). #>
    if ($null -eq $script:QueueGitHubPrevious) { return }
    foreach ($name in @($script:QueueGitHubPrevious.Keys)) { Set-QueueProcessVariable $name $script:QueueGitHubPrevious[$name] }
    $script:QueueGitHubPrevious = $null
}

function Initialize-QueueGitHubAuth {
    <# Selects the account for this process and everything it starts. Call it before any GitHub or remote
       git operation; call Restore-QueueGitHubAuth when the entry point ends. AdoptInherited is for
       children of a queue process: the parent's verified account and token are used as they are.
       Returns the user, or '' with the fake GitHub. #>
    param([Parameter(Mandatory)]$Config, [string]$GitHubUser = '', [switch]$AdoptInherited)
    if (Get-QueueFakeGitHubRoot) { return '' }
    if ($AdoptInherited -and [Environment]::GetEnvironmentVariable('GH_TOKEN')) {
        $inherited = [Environment]::GetEnvironmentVariable($script:QueueGitHubUserName)
        if ($inherited) { return $inherited }
    }
    $user = Get-QueueGitHubUser -Config $Config -Explicit $GitHubUser
    if (-not (Test-Path -LiteralPath $script:QueueGitHubIncludeFile -PathType Leaf)) { throw "Missing $($script:QueueGitHubIncludeFile)." }
    $token = Get-QueueGitHubStoredToken -User $user
    Restore-QueueGitHubAuth
    $script:QueueGitHubPrevious = @{}
    try {
        foreach ($name in $script:QueueGitHubTokenNames) { Set-QueueGitHubVariable $name '' }
        Set-QueueGitHubVariable 'GH_TOKEN' $token
        Set-QueueGitHubVariable $script:QueueGitHubUserName $user
        if ([Environment]::GetEnvironmentVariable('GH_HOST')) { Set-QueueGitHubVariable 'GH_HOST' 'github.com' }
        # Nothing may stop to ask for a password, and git traces must not show credentials.
        Set-QueueGitHubVariable 'GIT_TERMINAL_PROMPT' '0'
        Set-QueueGitHubVariable 'GCM_INTERACTIVE' 'never'
        Set-QueueGitHubVariable 'GIT_ASKPASS' ''
        Set-QueueGitHubVariable 'GIT_TRACE_REDACT' '1'
        # Like `git -c include.path=...` for every git and git-lfs this process starts, after any
        # GIT_CONFIG_* the caller already set. (An environment variable cannot be empty on Windows, so
        # the helper reset itself lives in the included file.)
        $count = 0
        $null = [int]::TryParse([string][Environment]::GetEnvironmentVariable('GIT_CONFIG_COUNT'), [ref]$count)
        Set-QueueGitHubVariable "GIT_CONFIG_KEY_$count" 'include.path'
        Set-QueueGitHubVariable "GIT_CONFIG_VALUE_$count" ($script:QueueGitHubIncludeFile.Replace('\', '/'))
        Set-QueueGitHubVariable 'GIT_CONFIG_COUNT' ([string]($count + 1))

        $result = Invoke-QueueAuthProcess -File gh -Arguments @('api', '--hostname', 'github.com', 'user')
        if ($result.ExitCode -ne 0) {
            throw ("GitHub did not accept the stored login of '{0}' ({1}). If it is invalid or expired: gh auth login --hostname github.com (as {0}). Otherwise check the network and retry." -f $user, $result.Error)
        }
        $login = ''
        try { $login = [string](ConvertFrom-Json -InputObject $result.Output).login } catch { }
        if ($login -ine $user) {
            throw "The login stored for '$user' belongs to '$login'. Log in again with: gh auth login --hostname github.com (as $user)."
        }
    }
    catch { Restore-QueueGitHubAuth; throw }
    return $user
}

function Assert-QueueRepositoryAccess {
    param([Parameter(Mandatory)][string]$Repository, [switch]$Write)
    if (Get-QueueFakeGitHubRoot) { return }
    $user = [Environment]::GetEnvironmentVariable($script:QueueGitHubUserName)
    if ($Repository -notmatch '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$') { throw "Invalid repository '$Repository'; use owner/name." }
    $result = Invoke-QueueAuthProcess -File gh -Arguments @('api', '--hostname', 'github.com', "repos/$Repository")
    if ($result.ExitCode -ne 0) {
        throw "GitHub account '$user' cannot read $Repository ($($result.Error)). Grant it access, or choose the right account with GitHubUser in the queue settings or /github-user:<name>."
    }
    if (-not $Write) { return }
    $push = $false
    try { $push = [bool](ConvertFrom-Json -InputObject $result.Output).permissions.push } catch { }
    if (-not $push) { throw "GitHub account '$user' has no write access to $Repository; the queue needs it for labels, comments and publication." }
}

function Set-QueueCommitEmail {
    <# On a public repository, commits of this process and its children use the queue account's GitHub
       noreply address when git is configured with any other email: a push would publish that one for good.
       Private repositories, and a noreply address already configured, are left alone. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Repository)
    $private = @('AUTHOR', 'COMMITTER' | Where-Object {
            (Invoke-QueueAuthProcess -File git -Arguments @('var', "GIT_${_}_IDENT") -WorkingDirectory $RepoRoot).Output -notmatch '<[^>]*(@users\.noreply\.github\.com|\.invalid)>' })
    if (-not $private.Count) { return }
    $repo = Invoke-QueueAuthProcess -File gh -Arguments @('api', '--hostname', 'github.com', "repos/$Repository", '--jq', '.private')
    if ($repo.ExitCode -eq 0 -and $repo.Output -eq 'true') { return }
    $account = Invoke-QueueAuthProcess -File gh -Arguments @('api', '--hostname', 'github.com', 'user', '--jq', '.id,.login')
    $id, $login = $account.Output -split '\r?\n'
    if ($account.ExitCode -ne 0 -or $id -notmatch '^\d+$' -or -not $login) {
        Write-Warning "git's email is not a GitHub noreply address and the queue could not look one up; commits may publish it."; return
    }
    $address = "$id+$login@users.noreply.github.com"
    foreach ($role in $private) { Set-QueueGitHubVariable "GIT_${role}_EMAIL" $address }
    Write-Host "Commits use ${address}: $Repository is public and git is configured with another email."
}

function Get-QueueRemoteKind {
    param([AllowEmptyString()][string]$Url)
    if ($Url -match '^https?://') { return 'https' }
    if ($Url -match '^ssh://' -or $Url -match '^(?:[^/\\@:]+@)?[^/\\@:]{2,}:(?!//)') { return 'ssh' }
    return 'local'
}

function Assert-QueueSshIdentity {
    <# An SSH remote authenticates with a key, not with the token: GitHub names the key's account. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$Url, [Parameter(Mandatory)][string]$User)
    $custom = [Environment]::GetEnvironmentVariable('GIT_SSH_COMMAND')
    if (-not $custom) { $custom = [Environment]::GetEnvironmentVariable('GIT_SSH') }
    if (-not $custom) { $custom = (Invoke-QueueAuthProcess -File git -Arguments @('config', '--get', 'core.sshCommand') -WorkingDirectory $RepoRoot).Output }
    if ($custom) {
        Write-Warning 'origin uses SSH with a custom ssh command: the key''s GitHub account is not checked, only that fetch and push work.'
        return
    }
    # Also for later git calls: never wait for a passphrase or a host key answer.
    Set-QueueGitHubVariable 'GIT_SSH_COMMAND' 'ssh -o BatchMode=yes'
    if ($Url -match '^ssh://(?<t>[^/:]+)(?::(?<p>\d+))?/' -or $Url -match '^(?<t>[^/\\:]+):') {
        $arguments = @('-T', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15')
        if ($Matches.ContainsKey('p')) { $arguments += @('-p', $Matches['p']) }
        $greeting = Invoke-QueueAuthProcess -File ssh -Arguments ($arguments + $Matches['t'])
        if ("$($greeting.Output)`n$($greeting.Error)" -match 'Hi (?<who>[^!\s]+)!') {
            $who = $Matches['who']
            if ($who.Contains('/')) { Write-Warning "origin uses the SSH deploy key of $who, not $User's own key." }
            elseif ($who -ine $User) {
                throw "origin uses SSH, and its key belongs to GitHub account '$who', not '$User'. Point origin at $User's SSH host alias or key, or at the HTTPS URL."
            }
        }
        else { Write-Warning 'Could not tell which GitHub account origin''s SSH key belongs to; only fetch and push are checked.' }
    }
}

function Assert-QueueGitAuth {
    <# Checks git itself, apart from the API: fetch, push (a dry run: nothing is sent, no hook runs) and
       LFS of origin. Changes no configuration file. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [switch]$Push)
    if (Get-QueueFakeGitHubRoot) { return }
    $user = [Environment]::GetEnvironmentVariable($script:QueueGitHubUserName)
    $git = { param([string[]]$Arguments, [string]$InputText = '') Invoke-QueueAuthProcess -File git -Arguments $Arguments -WorkingDirectory $RepoRoot -InputText $InputText }
    $fetchUrls = & $git @('remote', 'get-url', 'origin')
    if ($fetchUrls.ExitCode -ne 0 -or -not $fetchUrls.Output) { throw "This checkout has no 'origin' remote: $RepoRoot" }
    $urls = @($fetchUrls.Output)
    if ($Push) { $urls += @((& $git @('remote', 'get-url', '--push', '--all', 'origin')).Output -split '\r?\n') }
    $urls = @($urls | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
    foreach ($url in $urls) {
        switch (Get-QueueRemoteKind -Url $url) {
            'https' {
                if ($url -match '^https?://[^/@]*:[^/@]*@') {
                    throw 'origin has a password or token inside its URL. Remove it (git remote set-url origin https://github.com/<owner>/<name>.git) and revoke it.'
                }
                if ($url -match '^http://') { throw 'origin uses plain http; use https or ssh.' }
                if ($url -notmatch '^https://(?:[^/@]+@)?github\.com(?::443)?/') {
                    Write-Warning 'origin is not on github.com: git uses its own credentials for it.'; continue
                }
                $header = & $git @('config', '--get-urlmatch', 'http.extraheader', 'https://github.com/')
                if ($header.Output -match '(?i)authorization') {
                    throw "git sends its own Authorization header to github.com (http.extraheader), which overrides the account '$user'. Remove that setting."
                }
                # In memory only: git must pick this process's token over any stored credential.
                $fill = & $git @('credential', 'fill') "protocol=https`nhost=github.com`n`n"
                if ($fill.ExitCode -ne 0 -or $fill.Output -cnotmatch ('(?m)^password=' + [regex]::Escape([Environment]::GetEnvironmentVariable('GH_TOKEN')) + '\r?$')) {
                    throw "git does not use the GitHub account '$user' for github.com. Check that gh works inside git (git version 2.31 or newer) and $($script:QueueGitHubIncludeFile)."
                }
            }
            'ssh' { Assert-QueueSshIdentity -RepoRoot $RepoRoot -Url $url -User $user }
        }
    }
    $fetch = & $git @('ls-remote', 'origin', 'HEAD')
    if ($fetch.ExitCode -ne 0) { throw "git cannot fetch from origin as '$user' ($($fetch.Error))." }
    if ($Push) {
        $probe = & $git @('push', '--dry-run', '--no-verify', '--no-follow-tags', '--recurse-submodules=no', 'origin', ('HEAD:refs/heads/agent-auth-probe/' + [guid]::NewGuid().ToString('N')))
        if ($probe.ExitCode -ne 0) { throw "git cannot push to origin as '$user' ($($probe.Error))." }
    }
    if ((& $git @('grep', '--quiet', '--cached', 'filter=lfs', '--', '.gitattributes', '**/.gitattributes')).ExitCode -eq 0) {
        # The lock API is the one authenticated LFS call that transfers nothing; --verify needs push access.
        $lfs = & $git (@('lfs', 'locks', '--remote=origin') + $(if ($Push) { @('--verify') } else { @('--limit=1') }))
        if ($lfs.ExitCode -ne 0) { throw "Git LFS cannot reach origin as '$user' ($($lfs.Error))." }
    }
}

function Connect-QueueGitHub {
    <# The one call an entry point makes before its first GitHub operation: account, login, repository,
       access, and (Git) fetch/push/LFS. Returns the repository. Pair with Restore-QueueGitHubAuth. #>
    param([Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$RepoRoot, [string]$GitHubUser = '', [string]$Repository = '',
        [switch]$Write, [switch]$Git, [switch]$NoPush)
    $user = Initialize-QueueGitHubAuth -Config $Config -GitHubUser $GitHubUser
    try {
        Push-Location -LiteralPath $RepoRoot
        try { $Repository = Resolve-QueueRepository -Explicit $Repository }
        catch {
            throw "GitHub account '$user' cannot read this checkout's repository ($($_.Exception.Message)). Grant it access, name the repository with /repo:<owner/name>, or choose the right account with GitHubUser in the queue settings or /github-user:<name>."
        }
        finally { Pop-Location }
        if ($user) {
            Assert-QueueRepositoryAccess -Repository $Repository -Write:$Write
            if ($Write) { Set-QueueCommitEmail -RepoRoot $RepoRoot -Repository $Repository }
            if ($Git) { Assert-QueueGitAuth -RepoRoot $RepoRoot -Push:($Write -and -not $NoPush) }
        }
    }
    catch { Restore-QueueGitHubAuth; throw }
    return $Repository
}
