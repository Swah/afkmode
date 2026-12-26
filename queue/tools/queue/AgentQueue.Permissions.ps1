Set-StrictMode -Version Latest

function Get-QueueCodexSandboxArguments {
    param([switch]$ReadOnly, [string]$ResumeSession = '', [string]$Work,
        [string]$WindowsSandbox = 'unelevated', [string[]]$WritableRoots = @())
    $mode = if ($ReadOnly) { 'read-only' } else { 'workspace-write' }
    $launchArgs = if ($ResumeSession) { @('exec', 'resume', $ResumeSession, '--config', "sandbox_mode='$mode'") } else { @('exec', '--cd', $Work, '--sandbox', $mode) }
    # Extra folders a writing run may write besides the workspace (the task's review evidence folder).
    $roots = @(@($WritableRoots) | Where-Object { $_ -and ([string]$_).IndexOf("'") -lt 0 })
    if (-not $ReadOnly -and $roots.Count) {
        $launchArgs += @('--config', ('sandbox_workspace_write.writable_roots=[{0}]' -f ((@($roots) | ForEach-Object { "'$_'" }) -join ',')))
    }
    # CLI 0.169.1 silently derives read-only from legacy workspace-write on Windows
    # when no legacy backend is selected. Keep the sandbox; select its supported backend.
    if ($env:OS -eq 'Windows_NT') {
        if ($WindowsSandbox -cnotin @('elevated', 'unelevated')) { throw "Invalid WindowsSandbox: $WindowsSandbox" }
        $launchArgs += @('--config', ('windows.sandbox="{0}"' -f $WindowsSandbox))
    }
    return $launchArgs
}

function Get-QueueWriteAccessPrompt {
    param([string]$ProbePath, [string]$WindowsSandbox = '')
    $backend = if ($WindowsSandbox) { "Keep this account's configured Windows sandbox ($WindowsSandbox). Do not run sandbox setup or switch backends." } else { '' }
    $quoted = $ProbePath.Replace("'", "''")
    return @"
Before substantive implementation, verify write access INSIDE THIS AGENT SESSION. $backend
Use your normal sandboxed shell tool (no escalation) to run this PowerShell operation:
`$ErrorActionPreference = 'Stop'; try { New-Item -ItemType File -Path '$quoted' -ErrorAction Stop | Out-Null; Remove-Item -LiteralPath '$quoted' -ErrorAction Stop; if (Test-Path -LiteralPath '$quoted') { throw 'Probe cleanup failed' }; Write-Output 'QUEUE_WRITE_ACCESS_OK' } finally { if (Test-Path -LiteralPath '$quoted') { Remove-Item -LiteralPath '$quoted' -ErrorAction Stop } }
Only continue after both create and delete succeed. Never commit the probe.
On failure, report infrastructure_blocked with the exact operation, path and tool error.
An authoritative effective read-only profile is also evidence: quote it and stop without bypassing it.
Do not infer a filesystem blocker from missing screenshots or from the host's permissions.

"@
}

function Get-QueuePermissionDiagnosis {
    param([string]$EventsPath, [string]$Stderr = '', [string]$AccountHome = '', [string]$ProbePath = '', [string]$NativePath = '')
    $d = [ordered]@{ requested_sandbox = 'workspace-write'; effective_sandbox = ''; cli_version = ''; writable_roots = @()
        verified = $false; failed_operation = ''; error = ''; scope = 'account'; evidence = ''; native_session = ''; recovery_decision = 'none' }
    # Only actual tool results count. An assistant's assertion is never failure evidence.
    $lines = if ($EventsPath -and (Test-Path -LiteralPath $EventsPath)) { [IO.File]::ReadLines($EventsPath) } else { @() }
    $runtimeError = '(?i)CreateProcessSecurityEnvironment|registered Core launch requires an installed app|failed to (?:create|initialize).*sandbox|sandbox provisioning failed|orchestrator_helper_(?:launch_canceled|incomplete)'
    foreach ($line in $lines) {
        if ($line.Length -gt 200000) { continue }
        if ($line -notmatch '"type"\s*:\s*"item.completed"') { continue }
        try { $e = $line | ConvertFrom-Json; $i = $e.item } catch { continue }
        if ($null -eq $i -or $i.type -ne 'command_execution') { continue }
        $output = [string]$i.aggregated_output
        $command = [string]$i.command
        $isProbe = $ProbePath -and $command.Contains([IO.Path]::GetFileName($ProbePath))
        if ($isProbe -and $i.exit_code -eq 0 -and $output -match '(?m)^QUEUE_WRITE_ACCESS_OK\s*$') { $d.verified = $true }
        if ($i.exit_code -ne 0 -and ($output -match $runtimeError -or ($isProbe -and $output -match '(?i)AccessDenied|UnauthorizedAccessException|PermissionDenied|access (?:is )?denied|permission denied|read-only file system'))) {
            $d.failed_operation = $command; $d.error = $output; $d.evidence = 'tool-error'
        }
    }
    if ($Stderr -match $runtimeError) {
        $d.error = $Stderr; $d.evidence = 'runtime-error'
    }
    if ($d.error -match '(?i)registered Core launch requires an installed app') { $d.scope = 'runtime' }
    if (-not $NativePath -and $AccountHome) {
        $session = Get-QueueRunSessionId -EventsPath $EventsPath
        if ($session -match '^[0-9a-f-]{36}$') {
            $sessions = Join-Path $AccountHome 'sessions'
            if (Test-Path -LiteralPath $sessions) {
                $hit = Get-ChildItem -LiteralPath $sessions -Recurse -File -Filter "*-$session.jsonl" | Select-Object -First 1
                if ($hit) { $NativePath = $hit.FullName }
            }
        }
    }
    if ($NativePath -and (Test-Path -LiteralPath $NativePath)) {
        $d.native_session = $NativePath
        foreach ($line in [IO.File]::ReadLines($NativePath)) {
            if ($line -notmatch '"type"\s*:\s*"(session_meta|turn_context)"') { continue }
            try {
                $e = $line | ConvertFrom-Json; $p = $e.payload
                if ($e.type -eq 'session_meta') { $d.cli_version = [string]$p.cli_version }
                else {
                    $d.effective_sandbox = [string]$p.sandbox_policy.type
                    $d.writable_roots = @($p.permission_profile.file_system.entries | Where-Object { $_.access -eq 'write' } | ForEach-Object { $_.path })
                }
            } catch { } # Older CLIs may omit the profile; unknown stays unknown.
        }
        if ($d.effective_sandbox -eq 'read-only') { $d.evidence = 'effective-read-only'; $d.error = 'Native turn_context records an effective read-only sandbox.' }
    }
    return [pscustomobject]$d
}

function Test-QueueHostChecksDecide {
    <# A sandboxed worker can finish the work and still report infrastructure_blocked, because a check fails only
       inside its sandbox. When it proved write access and says its changes are in place, the host's own checks
       (which run outside that sandbox) and the review decide instead of the report. #>
    param($Result, $Permission)
    return ($null -ne $Result -and $null -ne $Permission -and [bool]$Permission.verified -and -not [string]$Permission.evidence -and
        [string]$Result.status -eq 'blocked' -and [string]$Result.blocker_class -eq 'infrastructure_blocked' -and
        [bool]$Result.task_owned_changes -and ([string]$Result.summary).Trim() -and ([string]$Result.commit_title).Trim())
}

function Get-QueuePermissionRetryCount {
    param($Issue)
    return @(@($Issue.comments) | Where-Object { [string]$_.body -match ('<!-- ' + $script:QueueMarkerPrefix + '-permission-retry run=\S+ provider=\S+ -->') }).Count
}

function Test-QueuePermissionClaim {
    param($Result)
    return ($null -ne $Result -and [string]$Result.status -eq 'blocked' -and
        ([string]$Result.blocking_reason -match '(?i)read.only|filesystem|file.system|write access|permission profile|sandbox|cannot (?:write|edit)|access denied'))
}
