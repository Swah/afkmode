Set-StrictMode -Version Latest

# Whether an account is still signed in, and one Windows notification per sign-out. A signed-out CLI can
# answer a usage read with no error and no numbers, so the account would be quietly passed over.
# Uses the CLI resolvers and helpers of AgentQueue.Quota.ps1; runs under Windows PowerShell 5.1 too.

$script:QueueSignInChecks = @{}

function Invoke-QueueSignInCommand {
    <# Runs a CLI status command for one profile, without ambient API keys or GitHub tokens. #>
    param([Parameter(Mandatory)][string]$Exe, [Parameter(Mandatory)][string]$Arguments,
        [string]$HomeVariable = '', [string]$ProfileHome = '', [int]$TimeoutSeconds = 30)
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $extension = [IO.Path]::GetExtension($Exe)
    if ($extension -ieq '.exe' -or $extension -ieq '.com') { $psi.FileName = $Exe; $psi.Arguments = $Arguments }
    else {
        $psi.FileName = Join-Path ([string]$env:SystemRoot) 'System32\cmd.exe'
        $psi.Arguments = ('/c ""{0}" {1}"' -f $Exe, $Arguments)
    }
    $psi.WorkingDirectory = [IO.Path]::GetTempPath()
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    foreach ($name in @('GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN', 'AGENT_QUEUE_GITHUB_USER',
            'OPENAI_API_KEY', 'CODEX_API_KEY', 'CODEX_ACCESS_TOKEN') + $script:ClaudeAmbientIdentityVariables) {
        $psi.EnvironmentVariables.Remove($name)
    }
    if ($HomeVariable -and $ProfileHome) { $psi.EnvironmentVariables[$HomeVariable] = $ProfileHome }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    try {
        if (-not $process.Start()) { throw "Could not start $Exe." }
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill() } catch { }
            throw "The sign-in check timed out after $TimeoutSeconds seconds."
        }
        $process.WaitForExit()
        return [pscustomobject]@{ ExitCode = $process.ExitCode; Out = [string]$stdout.GetAwaiter().GetResult(); Err = [string]$stderr.GetAwaiter().GetResult() }
    }
    finally { $process.Dispose() }
}

function Get-QueueSignInKey {
    <# One login, however many projects or account names point at its profile folder. #>
    param([Parameter(Mandatory)]$Account)
    return ('{0}|{1}' -f $Account.Provider, (Get-QueueAccountHomeIdentity -Account $Account))
}

function Get-QueueAccountSignInStatus {
    <# 'signed-in', 'signed-out' or 'unknown', from the provider CLI's own status command (no model turn).
       Only a clear answer counts: a missing CLI, a timeout or unexpected output is 'unknown'. #>
    param([Parameter(Mandatory)]$Account, [int]$CacheSeconds = 60)
    if ($Account.Provider -notin @('claude', 'codex', 'antigravity') -or (Test-QueueApiAccount $Account)) { return 'unknown' }
    $key = Get-QueueSignInKey -Account $Account
    $cached = $script:QueueSignInChecks[$key]
    if ($null -ne $cached -and ((Get-Date) - $cached.At).TotalSeconds -lt $CacheSeconds) { return $cached.Status }
    $status = 'unknown'
    try {
        switch ($Account.Provider) {
            'claude' {
                $reply = Invoke-QueueSignInCommand -Exe (Get-ClaudeRateLimitExecutable) -Arguments 'auth status' -HomeVariable 'CLAUDE_CONFIG_DIR' -ProfileHome $Account.Home
                $json = $reply.Out | ConvertFrom-Json -ErrorAction Stop
                if ($json.loggedIn -eq $true) { $status = 'signed-in' } elseif ($json.loggedIn -eq $false) { $status = 'signed-out' }
            }
            'codex' {
                $reply = Invoke-QueueSignInCommand -Exe (Get-CodexRateLimitExecutable) -Arguments 'login status' -HomeVariable 'CODEX_HOME' -ProfileHome $Account.Home
                if ($reply.ExitCode -eq 0) { $status = 'signed-in' }
                elseif ("$($reply.Out) $($reply.Err)" -match '(?i)not logged in') { $status = 'signed-out' }
            }
            'antigravity' { $status = Get-AgyPingLoginStatus -Exe (Resolve-AgyWorkerCli) -Cwd ([IO.Path]::GetTempPath()) }
        }
    }
    catch { $status = 'unknown' }
    $script:QueueSignInChecks[$key] = @{ At = Get-Date; Status = $status }
    return $status
}

function Send-QueueSignInNotification {
    <# A Windows toast, sent through Windows PowerShell 5.1 (PowerShell 7 cannot reach the WinRT API).
       The text travels in environment variables, never in the command. #>
    param([Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string]$Body)
    if ($env:OS -ne 'Windows_NT' -or (Get-QueueFakeGitHubRoot)) { return }
    $script = @'
$ErrorActionPreference = 'Stop'
$null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
$xml = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent([Windows.UI.Notifications.ToastTemplateType]::ToastText02)
$xml.DocumentElement.SetAttribute('duration', 'long')
$text = $xml.GetElementsByTagName('text')
$null = $text.Item(0).AppendChild($xml.CreateTextNode($env:AFKMODE_TOAST_TITLE))
$null = $text.Item(1).AppendChild($xml.CreateTextNode($env:AFKMODE_TOAST_BODY))
$app = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($app).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
'@
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = Join-Path ([string]$env:SystemRoot) 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $psi.Arguments = '-NoProfile -NonInteractive -EncodedCommand ' + [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    # PowerShell 7's module path would break Windows PowerShell's own modules.
    $psi.EnvironmentVariables.Remove('PSModulePath')
    $psi.EnvironmentVariables['AFKMODE_TOAST_TITLE'] = $Title
    $psi.EnvironmentVariables['AFKMODE_TOAST_BODY'] = $Body
    $process = [Diagnostics.Process]::Start($psi)
    try {
        $stderr = $process.StandardError.ReadToEndAsync()
        $null = $process.StandardOutput.ReadToEndAsync()
        if (-not $process.WaitForExit(20000)) { try { $process.Kill() } catch { }; throw 'The Windows notification timed out.' }
        if ($process.ExitCode -ne 0) { throw "The Windows notification failed: $($stderr.GetAwaiter().GetResult())" }
    }
    finally { $process.Dispose() }
}

function Show-QueueSignInNeeded {
    <# Notifies once per sign-out for the whole machine: the record (signin-needed.json) stays until the
       account reads as signed in again. Never stops account selection. #>
    param([Parameter(Mandatory)][string]$RunRoot, [Parameter(Mandatory)]$Account)
    try {
        $path = Join-Path (Get-QueueAccountStateRoot -RunRoot $RunRoot) 'signin-needed.json'
        $key = Get-QueueSignInKey -Account $Account
        $first = Invoke-QueueStateLocked -Name $path -Action {
            $doc = Read-QueueJson -Path $path
            $store = @{}
            if ($null -ne $doc) { foreach ($p in $doc.PSObject.Properties) { $store[$p.Name] = $p.Value } }
            if ($store.ContainsKey($key)) { return $false }
            $store[$key] = @{ account = $Account.Key; since = (Get-Date).ToString('o') }
            $null = Write-QueueJson -Path $path -Value $store
            return $true
        }
        if ($first) {
            Send-QueueSignInNotification -Title "Sign in again: $($Account.Key)" -Body 'The queue is skipping this account. Run PING_ALL_ACCOUNTS.cmd to open the sign-in.'
        }
    }
    catch { Write-Warning "Could not send the sign-in notification for $($Account.Key): $($_.Exception.Message)" }
}

function Clear-QueueSignInNeeded {
    <# The account works again, so its next sign-out notifies again. #>
    param([Parameter(Mandatory)][string]$RunRoot, [Parameter(Mandatory)]$Account)
    try {
        $path = Join-Path (Get-QueueAccountStateRoot -RunRoot $RunRoot) 'signin-needed.json'
        $key = Get-QueueSignInKey -Account $Account
        $doc = Read-QueueJson -Path $path
        if ($null -eq $doc -or $null -eq $doc.PSObject.Properties[$key]) { return }
        Invoke-QueueStateLocked -Name $path -Action {
            $current = Read-QueueJson -Path $path
            $store = @{}
            if ($null -ne $current) { foreach ($p in $current.PSObject.Properties) { if ($p.Name -ne $key) { $store[$p.Name] = $p.Value } } }
            $null = Write-QueueJson -Path $path -Value $store
        }
    }
    catch { Write-Warning "Could not clear the sign-in record for $($Account.Key): $($_.Exception.Message)" }
}

function Test-QueueCredentialsRenewed {
    <# Whether the profile's saved login was written after Since: a new sign-in ends a login cooldown. #>
    param([Parameter(Mandatory)]$Account, [AllowEmptyString()][string]$Since)
    $file = switch ($Account.Provider) { 'claude' { '.credentials.json' } 'codex' { 'auth.json' } default { '' } }
    if (-not $file -or -not $Account.Home -or -not $Since) { return $false }
    $path = Join-Path $Account.Home $file
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }
    $setAt = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse($Since, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$setAt)) { return $false }
    return ((Get-Item -LiteralPath $path -Force).LastWriteTimeUtc -gt $setAt.UtcDateTime)
}
