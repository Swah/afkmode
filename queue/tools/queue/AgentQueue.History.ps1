# Host-owned receipts, isolated from the adaptive samples and the scheduler's quota cache.
# A new GUID per invocation, replaced atomically at completion. A killed process leaves its start.
$script:QueueCostTask = $null

function ConvertTo-QueueCostTag($Value) {
    if ([string]$Value -cmatch '^[a-zA-Z0-9_.:-]{1,100}$' -and $Value -notmatch '^(gh[pousr]_|github_pat_|sk-|eyJ)') { return [string]$Value }
}

function Write-QueueCostReceipt($Record) {
    $directory = Join-Path (Get-QueueAccountStateRoot $Record.root) 'cost-v1'
    $null = [IO.Directory]::CreateDirectory($directory)
    Write-QueueJson -Path (Join-Path $directory "$($Record.data.id).json") -Value $Record.data
}

function Get-QueueCostReading($Record, $Account) {
    Set-StrictMode -Off
    if ($Record.data.billing -ne 'subscription' -or $env:AGENT_QUEUE_QUOTA_BLIND -eq '1' -or
        $env:AGENT_QUEUE_RUNNER -or (Get-QueueFakeGitHubRoot)) { return }
    try {
        $root = Get-QueueAccountStateRoot $Record.root
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $identity = Get-QueueAccountHomeIdentity $Account
        $cached = Get-CodexRateLimitProperty (Read-QueueJson (Join-Path $root 'usage-cache.json')) $Account.Key
        $windows = $null
        if ($cached -and $cached.home -eq $identity -and $now - $cached.at -lt 30) {
            $windows = $cached.windows
            $now = $cached.at
        } else {
            # One additional read-only probe per profile per minute at most, even across watchers.
            # Never write these readings into the ranking cache, never fall back to an agent turn.
            $hash = [Security.Cryptography.SHA256]::Create()
            try { $key = [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($identity))).Replace('-', '') }
            finally { $hash.Dispose() }
            $probe = Join-Path $root "cost-v1/probe-$key.json"
            $allowed = Invoke-QueueStateLocked -Name $probe -TimeoutSeconds 1 -Action {
                $last = Read-QueueJson $probe
                if ($last -and $now - $last.at -lt 60) { return $false }
                Write-QueueJson $probe @{ at = $now }
                return $true
            }
            if (-not $allowed) { return }
            $windows = Invoke-QueueWithoutGitHubCredential {
                if ($Account.Provider -eq 'codex') {
                    Get-CodexRateLimitWindows (Get-CodexRateLimitExecutable) $Account.Home (Get-QueueRepoRoot) -TimeoutSeconds 5
                } else { Get-ClaudeOAuthUsageWindows -ClaudeConfigDir $Account.Home -TimeoutSeconds 5 }
            }
        }
        if (-not $windows) { return }
        $reading = @{
            at = $now; source = ConvertTo-QueueCostTag $(if ($windows.Source) { $windows.Source } else { $Account.Provider })
            plan = ConvertTo-QueueCostTag $windows.Plan
            busy = (Get-QueueInFlightAccounts -StateRoot $Record.root -ExcludeRun $Record.data.run).ContainsKey($Account.Key)
        }
        foreach ($name in 'FiveHour','Weekly') {
            $w = $windows.$name
            if ($null -ne $w.UsedPercent) {
                $reading[$name] = @{ used = [double]$w.UsedPercent; reset = $w.ResetsAt; minutes = $w.WindowDurationMins }
            }
        }
        return $reading
    } catch { Write-Verbose 'Quota reading unavailable.' }
}

function Start-QueueCostAttempt {
    param($Account, $Model, $RunId, $Role, $IssueNumber, $ResumeSession, $Difficulty, $Repository, $StateRoot)
    Set-StrictMode -Off
    try {
        if (-not $StateRoot) { $StateRoot = Get-QueueRunRoot }
        if (-not $Repository) { $Repository = (Get-QueueConfig)['Repository'] }
        if ($Repository -notmatch '^[\w.-]+/[\w.-]+$') { $Repository = $null }
        $billing = switch ($Account.Provider) {
            qwen { 'local' }
            gemini { 'unknown' }
            default { if (Test-QueueApiAccount $Account) { 'api' } else { 'subscription' } }
        }
        $data = @{
            version = 1; kind = 'attempt'; id = [guid]::NewGuid().ToString('N'); repo = $Repository
            run = ConvertTo-QueueCostTag $RunId; issue = [int]$IssueNumber; role = ConvertTo-QueueCostTag $Role
            provider = ConvertTo-QueueCostTag $Account.Provider; account = ConvertTo-QueueCostTag $Account.Key
            model = ConvertTo-QueueCostTag $Model.Model; effort = ConvertTo-QueueCostTag $Model.Effort
            difficulty = ConvertTo-QueueCostTag $Difficulty; billing = $billing; resumed = [bool]$ResumeSession
            session = ConvertTo-QueueCostTag $ResumeSession; started = (Get-Date).ToString('o')
        }
        $record = @{ root = $StateRoot; data = $data }
        Write-QueueCostReceipt $record
        $data.before = Get-QueueCostReading $record $Account
        $data.started = (Get-Date).ToString('o')
        Write-QueueCostReceipt $record
        return $record
    } catch { Write-Verbose 'Attempt history unavailable.' }
}

function Complete-QueueCostAttempt($Record, $Account, $Worker, $ActiveSeconds) {
    if (-not $Record) { return }
    Set-StrictMode -Off
    try {
        $row = $Record.data
        $row.ended = (Get-Date).ToString('o')
        $row.active = $ActiveSeconds
        $row.outcome = if (-not $Worker) { 'interrupted' } elseif (-not $Worker.Result) { 'no-result' }
            elseif ($Worker.Result.status) { ConvertTo-QueueCostTag $Worker.Result.status }
            elseif ($Worker.Result.verdict) { ConvertTo-QueueCostTag $Worker.Result.verdict }
            else { 'result' }
        if ($Worker.Session) { $row.session = ConvertTo-QueueCostTag $Worker.Session }
        if ($Worker.Usage.input -or $Worker.Usage.output -or $Worker.Usage.cached) {
            $row.tokens = @{}
            foreach ($key in 'input','cached','cache_write','output','reasoning') {
                if ($null -ne $Worker.Usage.$key) { $row.tokens[$key] = [long]$Worker.Usage.$key }
            }
        }
        Write-QueueCostReceipt $Record
        $row.after = Get-QueueCostReading $Record $Account
        Write-QueueCostReceipt $Record
    } catch { Write-Verbose 'Attempt result history unavailable.' }
}

function Complete-QueueCostTask($Outcome) {
    Set-StrictMode -Off
    $task = $script:QueueCostTask
    $script:QueueCostTask = $null
    if (-not $task) { return }
    try {
        $row = $task.data
        $row.ended = (Get-Date).ToString('o')
        $row.outcome = ConvertTo-QueueCostTag $Outcome.Outcome
        $row.validation = [bool]$Outcome.Validation
        $row.published = [bool]$row.published
        Write-QueueCostReceipt $task
    } catch { Write-Verbose 'Task receipt unavailable.' }
}

function Write-QueueCostInterruption($StateRoot, $Run, $Issue, $Disposition) {
    try {
        if (-not $Run) { return }
        $record = @{ root = $StateRoot; data = @{
            version = 1; kind = 'stop'; id = [guid]::NewGuid().ToString('N')
            issue = [int]$Issue; run = ConvertTo-QueueCostTag $Run
            started = (Get-Date).ToString('o'); outcome = $Disposition
        } }
        Write-QueueCostReceipt $record
    } catch { Write-Verbose 'Interruption history unavailable.' }
}
