# Account-ping-only helpers: why a check failed, and the providers' official interactive sign-in.
# Uses the CLI resolvers from AgentQueue.Quota.ps1 and the billing variable list from AgentQueue.AgyPing.ps1.

function Get-PingSafeText {
    <# A CLI diagnostic fit for the console: no tokens, no URL queries (sign-in codes), one line, bounded. #>
    param([AllowNull()][AllowEmptyString()][string]$Text)
    $safe = [string]$Text
    $safe = $safe -replace '(?i)Bearer\s+\S+', 'Bearer [redacted]'
    $safe = $safe -replace '(?i)sk-[a-z0-9_-]{12,}', '[redacted]'
    $safe = $safe -replace '(?i)(access_token|refresh_token|id_token)["'':=\s]+[a-z0-9_.-]{16,}', '$1=[redacted]'
    $safe = $safe -replace '(?i)(https?://[^\s"''?#]+)[?#][^\s"'']*', '$1?[redacted]'
    $safe = ($safe -replace '\s+', ' ').Trim()
    if ($safe.Length -gt 600) { $safe = $safe.Substring(0, 600) + '...' }
    return $safe
}

function Get-PingFailureKind {
    <# 'login' only for a confirmed authentication failure; anything ambiguous stays something else,
       because a 'login' result opens the provider's sign-in. Order matters. #>
    param([AllowNull()][AllowEmptyString()][string]$Reason)
    $text = [string]$Reason
    if ($text -match '(?i)^Unexpected ping reply') { return 'other' }
    if ($text -match '(?i)is not installed|missing from PATH|No (Codex|Claude Code) CLI was found|_CLI_PATH does not point') { return 'cli' }
    if ($text -match '(?i)useG1Credits|modelProvider is set|gcp\.project|settings\.json (is|could)|not a ChatGPT subscription') { return 'settings' }
    # Explicit sign-in wording wins over a retry or disconnect note printed around it.
    if ($text -match '(?i)LOGIN REQUIRED|\bnot (logged|signed) in(to)?\b|please (run )?.{0,20}(/login\b|\blog ?in\b|\bsign ?in\b)|\b(log|sign) ?in again\b|invalid_grant|(oauth|refresh|access|auth(entication)?)[ _]?token.{0,60}\b(expired|revoked|invalidated|already used|reused)\b|token_(expired|revoked|invalidated)') { return 'login' }
    if ($text -match '(?i)timed out|timeout|could not be reached|ENOTFOUND|ECONNRE|ETIMEDOUT|EAI_AGAIN|connection (refused|reset|error|closed)|error sending request|\bnetwork\b|\bdns\b|dial tcp|fetch failed|certificate|service unavailable|overloaded|\b(500|502|503|504|529)\b') { return 'network' }
    if ($text -match '(?i)\b429\b|resource_exhausted|quota|rate.?limit|usage limit|limit reached|out of (credits|usage)|credit balance|too many requests|exhausted') { return 'quota' }
    if ($text -match '(?i)model_not_found|unknown model|unsupported model|invalid model|not recognized as a known model|model.{0,100}(not supported|not available|not found|unsupported|no access|does not exist)|No supported agy model|No compatible|does not include|not entitled|upgrade your plan|requires a.{0,30}(plan|subscription)|\b403\b|permission_denied|forbidden') { return 'model' }
    if ($text -match '(?i)authentication[ _](failed|error|required)|invalid authentication|unauthenticated|unauthori[sz]ed|\b401\b|invalid api key') { return 'login' }
    if ($text -match '(?i)stream disconnected') { return 'network' }
    return 'other'
}

function Get-PingFailureLabel {
    param([string]$Kind)
    switch ($Kind) {
        'login' { 'LOGIN REQUIRED' }
        'model' { 'MODEL/PLAN UNAVAILABLE' }
        'quota' { 'QUOTA EXHAUSTED' }
        'network' { 'NETWORK ERROR' }
        'settings' { 'CHECK SETTINGS' }
        'cli' { 'CLI MISSING' }
        default { 'FAILED' }
    }
}

function Test-PingInteractive {
    <# True only when a person can complete a sign-in here. A queued worker never opens one, and redirected
       output would put a sign-in URL into a log. #>
    if ($env:AGENT_QUEUE_RUN) { return $false }
    if (@([Environment]::GetCommandLineArgs() | Where-Object { $_ -like '-noni*' }).Count -gt 0) { return $false }
    return ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected)
}

function Get-PingLoginId {
    <# One sign-in per distinct login: both Antigravity pools share the agy account. #>
    param([Parameter(Mandatory)]$Account)
    if ($Account.Provider -eq 'antigravity') { return 'antigravity' }
    return ('{0}|{1}' -f $Account.Provider, ([string]$Account.Home).TrimEnd('\', '/').ToLowerInvariant())
}

function Get-PingLoginHint {
    param([Parameter(Mandatory)]$Account)
    if ($Account.Provider -eq 'antigravity') { return 'agy login' }
    $path = [string]$Account.Home
    if ($env:USERPROFILE -and $path.StartsWith($env:USERPROFILE + '\', [StringComparison]::OrdinalIgnoreCase)) {
        $path = '$env:USERPROFILE' + $path.Substring($env:USERPROFILE.Length)
    }
    if ($Account.Provider -eq 'codex') { return ('$env:CODEX_HOME = "{0}"; codex login' -f $path) }
    return ('$env:CLAUDE_CONFIG_DIR = "{0}"; claude auth login --claudeai' -f $path)
}

function Invoke-PingLoginProcess {
    <# Runs the provider's official sign-in on this console for exactly the failed profile, without ambient
       API or cloud billing credentials. Nothing is captured. Returns the exit code; Ctrl+C ends only the
       sign-in, so the remaining accounts are still handled. #>
    param([Parameter(Mandatory)]$Account)
    $homeKey = ''
    switch ($Account.Provider) {
        'codex' { $exe = Get-CodexRateLimitExecutable; $argsList = @('login'); $homeKey = 'CODEX_HOME' }
        'claude' { $exe = Get-ClaudeRateLimitExecutable; $argsList = @('auth', 'login', '--claudeai'); $homeKey = 'CLAUDE_CONFIG_DIR' }
        'antigravity' {
            $command = Get-Command agy.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($null -eq $command) { throw 'agy.exe is not installed or missing from PATH.' }
            $exe = $command.Source; $argsList = @('login')
        }
        default { throw "No sign-in flow for provider '$($Account.Provider)'." }
    }
    $extension = [IO.Path]::GetExtension($exe)
    if ($extension -ieq '.ps1') { $argsList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $exe) + $argsList; $exe = (Get-Process -Id $PID).Path }
    elseif ($extension -in @('.cmd', '.bat')) { $argsList = @('/c', $exe) + $argsList; $exe = Join-Path $env:SystemRoot 'System32\cmd.exe' }

    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $exe
    $psi.UseShellExecute = $false
    foreach ($arg in $argsList) { [void]$psi.ArgumentList.Add($arg) }
    foreach ($name in @('OPENAI_API_KEY', 'OPENAI_BASE_URL', 'CODEX_API_KEY', 'CODEX_ACCESS_TOKEN', 'ANTHROPIC_API_KEY',
            'ANTHROPIC_AUTH_TOKEN', 'ANTHROPIC_BASE_URL', 'CLAUDE_CODE_OAUTH_TOKEN', 'CLAUDE_CODE_USE_BEDROCK',
            'CLAUDE_CODE_USE_VERTEX', 'CLAUDE_CODE_USE_FOUNDRY', 'GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN',
            'GITHUB_ENTERPRISE_TOKEN') + $script:AgyBillingEnvironment) {
        [void]$psi.Environment.Remove($name)
    }
    if ($homeKey) {
        # The CLI refuses a profile folder that does not exist yet.
        if (-not (Test-Path -LiteralPath $Account.Home -PathType Container)) { $null = New-Item -ItemType Directory -Force -Path $Account.Home }
        $psi.Environment[$homeKey] = [string]$Account.Home
    }

    if (-not ('AccountPingCtrlC' -as [type])) {
        # A native handler registered last runs first; "handled" keeps PowerShell from stopping this script.
        # The sign-in process gets its own Ctrl+C and exits.
        Add-Type -TypeDefinition @'
using System.Runtime.InteropServices;
public static class AccountPingCtrlC {
    private delegate bool Handler(uint signal);
    [DllImport("kernel32.dll")] private static extern bool SetConsoleCtrlHandler(Handler handler, bool add);
    private static readonly Handler Ignore = signal => signal <= 1;
    public static void Hold() { SetConsoleCtrlHandler(Ignore, true); }
    public static void Release() { SetConsoleCtrlHandler(Ignore, false); }
}
'@
    }
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $psi
    try {
        [AccountPingCtrlC]::Hold()
        if (-not $process.Start()) { throw 'Could not start the sign-in command.' }
        $process.WaitForExit()
        return $process.ExitCode
    }
    finally {
        [AccountPingCtrlC]::Release()
        $process.Dispose()
    }
}

function Invoke-PingLoginRepair {
    <# For every row with a confirmed login failure: one sign-in attempt per distinct login, then a recheck
       of only that login's rows. Without an interactive console (or in passive mode) it prints the command
       instead. Rows are replaced in place. #>
    param([Parameter(Mandatory)][Collections.Generic.List[object]]$Rows, [bool]$Interactive,
          [Parameter(Mandatory)][scriptblock]$Recheck)
    $groups = @($Rows | Where-Object { $_.Kind -eq 'login' } | Group-Object { Get-PingLoginId $_.Profile })
    foreach ($group in $groups) {
        $affected = @($group.Group)
        $account = $affected[0].Profile
        $names = @($affected | ForEach-Object { $_.Account }) -join ', '
        Write-Host ''
        if (-not $Interactive) {
            Write-Host ("Sign-in needed for {0}. In a local PowerShell window without API-key variables, run: {1}" -f $names, (Get-PingLoginHint $account))
            continue
        }
        Write-Host ("Sign-in needed for {0}: {1}" -f $names, $affected[0].Reason)
        Write-Host 'Opening the official sign-in. Finish it, or cancel it (Ctrl+C here) to continue without it.'
        $problem = ''
        try {
            $exit = Invoke-PingLoginProcess -Account $account
            if ($exit -ne 0) { $problem = "Sign-in was cancelled or failed (exit $exit)." }
        }
        catch { $problem = 'Sign-in could not start: ' + (Get-PingSafeText $_.Exception.Message) }
        if ($problem) {
            Write-Host $problem
            foreach ($row in $affected) { $row.Detail = "$($row.Detail) | $problem" }
            continue
        }
        foreach ($row in @(& $Recheck $affected)) {
            for ($i = 0; $i -lt $Rows.Count; $i++) {
                if ($Rows[$i].Account -eq $row.Account) { $Rows[$i] = $row }
            }
        }
    }
}
