# Reads Codex and Claude usage windows. Only account reads are sent to the app-server.
function Receive-CodexUsageResponse {
    param($Process, [int]$Id, [string]$Method, [int]$TimeoutSeconds)

    $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([datetime]::UtcNow -lt $deadline) {
        $read = $Process.StandardOutput.ReadLineAsync()
        $remaining = [Math]::Max(1, [int](($deadline - [datetime]::UtcNow).TotalMilliseconds))
        if (-not $read.Wait($remaining)) { break }
        $line = $read.GetAwaiter().GetResult()
        if ($null -eq $line) { throw "Codex app-server closed before replying to $Method. Check the CLI and account home." }
        try { $reply = ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch { continue }
        if ($reply.method -and $null -ne $reply.id) {
            throw 'Codex requires an authentication callback. Log in again before reading usage.'
        }
        if ($reply.id -ne $Id) { continue }
        if ($reply.error) {
            $detail = [string]$reply.error.message
            if ($detail -match '(?i)\b401\b|unauthorized|not (logged|authenticated)|token.*(?:expired|refresh)|login required') {
                throw 'Codex authentication expired or was rejected. Log in again before reading usage.'
            }
            throw "Codex rejected $Method. Check endpoint access and the account configuration."
        }
        return $reply.result
    }
    throw "Codex app-server timed out on $Method. Check endpoint access."
}

function Invoke-CodexUsageRead {
    param($Process, [int]$Id, [string]$Method, [hashtable]$Parameters, [int]$TimeoutSeconds)

    $request = @{ id = $Id; method = $Method }
    if ($null -ne $Parameters) { $request.params = $Parameters }
    $Process.StandardInput.WriteLine((ConvertTo-Json -InputObject $request -Compress -Depth 8))
    $Process.StandardInput.Flush()
    Receive-CodexUsageResponse $Process $Id $Method $TimeoutSeconds
}

function ConvertFrom-UsageEpoch {
    param($Epoch)
    if ($null -ne $Epoch) { return ([datetime]'1970-01-01T00:00:00Z').ToUniversalTime().AddSeconds([long]$Epoch) }
}

function Set-CodexUsageWindows {
    param($Row, $Reply)

    $snapshots = @($Reply.rateLimitsByLimitId.codex, $Reply.rateLimits)
    foreach ($snapshot in $snapshots) {
        foreach ($window in @($snapshot.primary, $snapshot.secondary)) {
            switch ($window.windowDurationMins) {
                300 {
                    if ($null -ne $Row.FiveHourUsedPercent -or $null -eq $window.usedPercent) { continue }
                    $Row.FiveHourUsedPercent = [double]$window.usedPercent
                    $Row.FiveHourReset = ConvertFrom-UsageEpoch $window.resetsAt
                }
                10080 {
                    if ($null -ne $Row.WeeklyUsedPercent -or $null -eq $window.usedPercent) { continue }
                    $Row.WeeklyUsedPercent = [double]$window.usedPercent
                    $Row.WeeklyReset = ConvertFrom-UsageEpoch $window.resetsAt
                }
            }
        }
    }
    $credits = $Reply.rateLimitResetCredits
    if ($null -ne $credits.availableCount) {
        $Row.BankedResetsAvailable = [int]$credits.availableCount
        if ($Row.BankedResetsAvailable -gt 0) {
            $first = $credits.credits | Where-Object {
                (!$_.status -or $_.status -eq 'available') -and $null -ne $_.expiresAt
            } | Sort-Object { [long]$_.expiresAt } | Select-Object -First 1
            $Row.NextBankedExpiry = ConvertFrom-UsageEpoch $first.expiresAt
        }
    }
}

function Read-CodexAccountUsage {
    param($Account, $Row, [int]$TimeoutSeconds)

    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = Resolve-WorkerCli 'codex'
    $mcp = Get-CodexMcpDisableArguments (@(Get-CodexMcpNames $Account.Home) + @(Get-UsageReadDisableMcpServers))
    $arguments = @('app-server', '--listen', 'stdio://')
    # The elevated Windows sandbox backend raises a UAC prompt, so it is used only for an account whose
    # WindowsSandbox is 'elevated' (queue.Accounts); every other account reads with the unelevated one.
    if ([string]$Account.WindowsSandbox -ne 'elevated') { $arguments += @('-c', "windows.sandbox='unelevated'") }
    $start.Arguments = ($arguments + $mcp) -join ' '
    $start.WorkingDirectory = $PSScriptRoot
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.EnvironmentVariables['CODEX_HOME'] = $Account.Home
    $start.EnvironmentVariables.Remove('CODEX_API_KEY')
    $start.EnvironmentVariables.Remove('OPENAI_API_KEY')

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    $started = $false
    $stderr = $null
    try {
        # .NET Framework uses the console encoding for redirected stdin and can emit its BOM.
        $originalEncoding = [Console]::InputEncoding
        try {
            [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
            $started = $process.Start()
            if (-not $started) { throw 'Could not start Codex app-server.' }
            $stdin = $process.StandardInput
        }
        finally { [Console]::InputEncoding = $originalEncoding }
        $stderr = $process.StandardError.ReadToEndAsync()

        $null = Invoke-CodexUsageRead $process 1 'initialize' @{
            clientInfo = @{ name = 'agent_queue_usage'; title = 'Agent Queue Usage'; version = '1.0.0' }
            capabilities = @{ experimentalApi = $true }
        } $TimeoutSeconds
        $stdin.WriteLine('{"method":"initialized"}')
        $stdin.Flush()
        $profile = Invoke-CodexUsageRead $process 2 'account/read' @{ refreshToken = $false } $TimeoutSeconds
        if ($null -eq $profile.account -and $profile.requiresOpenaiAuth) {
            throw 'Codex login required. No account was returned for this profile.'
        }
        $Row.Plan = $profile.account.planType
        $reply = Invoke-CodexUsageRead $process 3 'account/rateLimits/read' $null $TimeoutSeconds
        Set-CodexUsageWindows $Row $reply
    }
    catch {
        if ($_.Exception.Message -like 'Codex app-server closed*' -and $null -ne $stderr -and $stderr.Wait(200) -and
            $stderr.GetAwaiter().GetResult() -match '(?im)^\s*Error: (?:Access is denied|Permission denied)') {
            throw 'Codex app-server startup was denied by local permissions. Check access to the account home.'
        }
        throw
    }
    finally {
        if ($started) {
            try { $process.StandardInput.Close() } catch { }
            if (-not $process.WaitForExit(750)) {
                try { $process.Kill() } catch { }
                $null = $process.WaitForExit(750)
            }
        }
        $process.Dispose()
    }
}

function ConvertFrom-ClaudeUsageDate {
    param($Value)
    if ($Value) { return ([datetimeoffset]$Value).UtcDateTime }
}

function Set-ClaudeUsageWindows {
    param($Row, $Reply, [datetime]$NowUtc = [datetime]::UtcNow)

    if ($null -ne $Reply.five_hour.utilization) {
        $Row.FiveHourUsedPercent = [double]$Reply.five_hour.utilization
        $Row.FiveHourReset = ConvertFrom-ClaudeUsageDate $Reply.five_hour.resets_at
    }
    if ($null -ne $Reply.seven_day.utilization) {
        $Row.WeeklyUsedPercent = [double]$Reply.seven_day.utilization
        $Row.WeeklyReset = ConvertFrom-ClaudeUsageDate $Reply.seven_day.resets_at
    }
    if ($Reply.cedar_ember -and -not $Reply.cedar_ember.eligible) {
        $Row.BankedResetsAvailable = 0
    }
    elseif ($Reply.cedar_ember.PSObject.Properties['grants']) {
        $Row.BankedResetsAvailable = 0
        foreach ($grant in $Reply.cedar_ember.grants) {
            if ($grant.resets_left -le 0) { continue }
            $expiry = ConvertFrom-ClaudeUsageDate $grant.ends_at
            if ($expiry -and $expiry -le $NowUtc) { continue }
            $Row.BankedResetsAvailable += [int]$grant.resets_left
            if ($expiry -and (!$Row.NextBankedExpiry -or $expiry -lt $Row.NextBankedExpiry)) {
                $Row.NextBankedExpiry = $expiry
            }
        }
    }
}

function Read-ClaudeAccountUsage {
    param($Account, $Row, [int]$TimeoutSeconds)

    # Use the OAuth GET from ClaudeRateLimits.ps1 for both usage windows and reset grants.
    # This avoids starting a Claude session or relying on print mode to handle /usage locally.
    $path = Join-Path $Account.Home '.credentials.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw 'Claude login required or stored outside .credentials.json.'
    }
    try { $credential = (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json).claudeAiOauth }
    catch { throw 'Could not read the Claude OAuth credential file.' }
    if ($null -eq $credential.expiresAt -or !$credential.accessToken) { throw 'Claude login required for OAuth usage.' }
    $Row.Plan = $credential.subscriptionType
    if ([DateTimeOffset]::FromUnixTimeMilliseconds([long]$credential.expiresAt) -le [DateTimeOffset]::UtcNow) {
        throw 'Claude authentication expired.'
    }

    $request = @{
        Uri = 'https://api.anthropic.com/api/oauth/usage?cedar_ember=1&skip_spend=1'
        Method = 'Get'
        Headers = @{
            Authorization = "Bearer $($credential.accessToken)"
            'anthropic-beta' = 'oauth-2025-04-20'
        }
        TimeoutSec = $TimeoutSeconds
        MaximumRedirection = 0
        UseBasicParsing = $true
        ErrorAction = 'Stop'
    }
    $command = Get-Command claude.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($command) {
        try {
            $version = (& $command.Source --version 2>$null) -join ' '
            if ($version -match '\b\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?\b') {
                $request.UserAgent = "claude-cli/$($Matches[0]) (external, cli)"
            }
        }
        catch { }
    }
    try { $reply = Invoke-RestMethod @request }
    catch {
        $code = [int]$_.Exception.Response.StatusCode
        if ($code -in 401, 403) { throw 'Claude authentication expired or was rejected.' }
        if ($code) { throw "Claude OAuth usage endpoint returned HTTP $code." }
        throw 'Claude OAuth usage endpoint could not be reached. Check network access.'
    }
    Set-ClaudeUsageWindows $Row $reply
}
