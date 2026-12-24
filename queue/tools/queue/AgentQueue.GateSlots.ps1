Set-StrictMode -Version Latest

# Loaded with Invoke-QueueGate, including in serial watchers and recovery publication.
$script:QueueGateConcurrency = 1

function Get-QueueGateConcurrency {
    param([Parameter(Mandatory)]$Config)
    foreach ($name in 'MaxConcurrentGates', 'GateConcurrency', 'GodotGateLimit') {
        if ($null -ne $Config[$name]) { return [Math]::Max(1, [int]$Config[$name]) }
    }
    return 1
}

function Enter-QueueGateSlot {
    param([int]$TimeoutMinutes = 240, [string]$Note = '', [switch]$Publication)
    $limit = $script:QueueGateConcurrency
    $namespace = 'Global\AgentQueueHostGate'
    $waiting = "$namespace-PublicationWaiting"
    $deadline = [DateTime]::UtcNow.AddMinutes($TimeoutMinutes)
    $announced = $false
    $priority = $null
    try {
        # Each waiting publisher keeps the same named object alive. Windows drops its
        # handle on process exit, so even a killed publisher cannot leave a stale flag.
        if ($Publication) {
            $priority = [Threading.EventWaitHandle]::new($false, 'ManualReset', $waiting)
        }
        while ($true) {
            $probe = $null
            if (-not $Publication -and [Threading.EventWaitHandle]::TryOpenExisting($waiting, [ref]$probe)) {
                $probe.Dispose()
            }
            else {
                for ($i = 0; $i -lt $limit; $i++) {
                    $mutex = [Threading.Mutex]::new($false, "$namespace-$i")
                    $held = $false
                    try {
                        try { $held = $mutex.WaitOne(0) }
                        catch [Threading.AbandonedMutexException] { $held = $true }
                        if ($held) { return $mutex }
                    }
                    finally { if (-not $held) { $mutex.Dispose() } }
                }
            }
            if (-not $announced) {
                Write-QueueStep -Step 'waiting for a gate slot' -Detail ("{0} at a time on this machine{1}" -f $limit, $(if ($Note) { "; $Note" } else { '' }))
                $announced = $true
            }
            if ([DateTime]::UtcNow -ge $deadline) { throw "No gate slot freed up within $TimeoutMinutes minutes." }
            Start-Sleep -Milliseconds 500
        }
    }
    finally { if ($null -ne $priority) { $priority.Dispose() } }
}

function Exit-QueueGateSlot {
    param($Mutex)
    if ($null -eq $Mutex) { return }
    try { $Mutex.ReleaseMutex() }
    finally { $Mutex.Dispose() }
}
