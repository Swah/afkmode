Set-StrictMode -Version Latest

function Assert-QueueDiskSpace {
    param([string]$RepoRoot, [System.Collections.IDictionary]$Config, [switch]$Worktree)
    $floor = if ($Config.Contains('MinFreeDiskGB')) { [double]$Config['MinFreeDiskGB'] } else { 20 }
    if ($floor -eq 0) { return }
    if ($floor -lt 0 -or [double]::IsNaN($floor) -or [double]::IsInfinity($floor)) { throw 'MinFreeDiskGB must be a non-negative number.' }

    $paths = @($RepoRoot)
    if ($Worktree) { $paths += Get-QueueWorktreesRoot -RepoRoot $RepoRoot }
    foreach ($root in @($paths | ForEach-Object { [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($_)) } | Select-Object -Unique)) {
        try {
            # Available to this user, including any quota. The worktree folder need not exist yet.
            if ($root.StartsWith('\\')) {
                # DriveInfo requires a drive letter on Windows. WorktreesRoot also accepts UNC shares.
                if (-not ('Queue.Disk' -as [type])) {
                    Add-Type -Namespace Queue -Name Disk -MemberDefinition @'
                        [System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet=System.Runtime.InteropServices.CharSet.Unicode, SetLastError=true)]
                        public static extern bool GetDiskFreeSpaceEx(string path, out ulong available, System.IntPtr total, System.IntPtr free);
'@
                }
                [uint64]$free = 0
                if (-not [Queue.Disk]::GetDiskFreeSpaceEx($root.TrimEnd('\') + '\', [ref]$free, [IntPtr]::Zero, [IntPtr]::Zero)) {
                    throw [ComponentModel.Win32Exception]::new()
                }
            }
            # Call the getter: PowerShell turns an error of a property read into an empty value.
            else { $free = [IO.DriveInfo]::new($root).get_AvailableFreeSpace() }
        }
        catch { throw "Cannot check free disk space on $root (MinFreeDiskGB=$floor). $($_.Exception.Message)" }
        if ($free -lt $floor * 1GB) {
            throw ('Low disk space on {0} ({1:N2} GB free, MinFreeDiskGB={2}).' -f $root, ($free / 1GB), $floor)
        }
    }
}

function Test-QueueOldLogTree {
    # A directory timestamp alone misses writes to existing files. Never descend through a link
    # or treat an actual Git checkout as a log folder.
    param([IO.DirectoryInfo]$Directory, [datetime]$Cutoff, [switch]$LogsOnly)
    if ($Directory.LastWriteTimeUtc -ge $Cutoff -or ($Directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
    foreach ($entry in $Directory.EnumerateFileSystemInfos()) {
        if ($entry.Name -eq '.git' -or $entry.LastWriteTimeUtc -ge $Cutoff -or
            ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return $false }
        if ($entry -is [IO.DirectoryInfo]) {
            if (-not (Test-QueueOldLogTree $entry $Cutoff -LogsOnly:$LogsOnly)) { return $false }
        }
        elseif ($LogsOnly -and $entry.Extension -ne '.log') { return $false }
    }
    return $true
}

function Remove-QueueStaleRunLogs {
    # Called under the watcher lock, between launches. Only queue-owned names are disposable.
    # A pending recovery can need the task packet and review results even after a slot ends.
    # Browser runs (screenshots, mostly) are the bulk of it, about 1 GB a day on a busy queue: 3 days, and
    # only when the issue is closed, because a retry gets the earlier runs' pictures (AgentQueue.EarlierRuns.ps1).
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$RepoRoot, [int[]]$Busy = @(), [string]$Repository = '')
    $cutoff = [datetime]::UtcNow.AddDays(-7)
    $browserCutoff = [datetime]::UtcNow.AddDays(-3)
    $state = Join-Path $RepoRoot '.agent-run'
    $scratch = Join-Path $RepoRoot '.agent-scratch'
    try {
        $protected = @{}
        foreach ($n in $Busy) { $protected[[string]$n] = $true }
        $candidates = @{}
        $logsOnly = @{}
        $browserRuns = @{}
        $browser = Join-Path $state 'browser'
        if ($Repository -and [IO.Directory]::Exists($browser) -and -not ([IO.File]::GetAttributes($browser) -band [IO.FileAttributes]::ReparsePoint)) {
            foreach ($dir in ([IO.DirectoryInfo]::new($browser)).EnumerateDirectories()) {
                if ($dir.LastWriteTimeUtc -lt $browserCutoff -and $dir.Name -match '^(\d+)-\d{8}-\d{6}-[a-f0-9]{6}$') {
                    $candidates[$dir.FullName] = $Matches[1]
                    $browserRuns[$dir.FullName] = $true
                }
            }
        }
        foreach ($root in @($state, $scratch)) {
            if (-not [IO.Directory]::Exists($root) -or ([IO.File]::GetAttributes($root) -band [IO.FileAttributes]::ReparsePoint)) { continue }
            foreach ($dir in ([IO.DirectoryInfo]::new($root)).EnumerateDirectories()) {
                if ($dir.LastWriteTimeUtc -ge $cutoff -or ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
                if ($dir.Name -match '^task-(\d+)-\d{8}-\d{6}-[a-f0-9]{6}$') {
                    $candidates[$dir.FullName] = $Matches[1]
                }
                elseif ($root -eq $scratch -and $dir.Name -match '^(?:task-|issue-)?(\d+)$') {
                    # Workers can also use these folders for evidence and unfinished work.
                    $candidates[$dir.FullName] = $Matches[1]
                    $logsOnly[$dir.FullName] = $true
                }
                elseif ($root -eq $scratch -and $dir.Name -match '^(account-ping|publication-resume)-[a-f0-9]{32}$') {
                    $candidates[$dir.FullName] = ''
                }
                elseif ($root -eq $scratch -and $dir.Name -match '^agy-batch-([A-Za-z0-9._-]{1,64})-(\d+)$') {
                    # A batch can be idle indefinitely between steps. Only retry its final cleanup.
                    $batchId = $Matches[1]
                    $number = $Matches[2]
                    $manifest = Read-QueueJson -Path (Join-Path $state "agy-batch/$batchId.json")
                    if ($manifest -and $manifest.batch_id -eq $batchId) {
                        foreach ($item in $manifest.items) {
                            if ($item.issue -eq $number -and $item.status -in 'published', 'parked' -and $item.scratch -eq $dir.FullName) {
                                $candidates[$dir.FullName] = $number
                            }
                        }
                    }
                }
            }
        }
        if (-not $candidates.Count) { return }
        if (Test-Path -LiteralPath (Join-Path $state 'active-task.json') -ErrorAction Stop) { return }
        # The file name protects even an unreadable slot record. Do not create a slots folder.
        $slots = Join-Path $state 'slots'
        if (Test-Path -LiteralPath $slots -ErrorAction Stop) {
            foreach ($file in ([IO.DirectoryInfo]::new($slots)).EnumerateFiles('*.json')) {
                $protected[[IO.Path]::GetFileNameWithoutExtension($file.Name)] = $true
            }
        }
        foreach ($root in @(Get-QueueWorktreesRoots -RepoRoot $RepoRoot)) {
            if (-not (Test-Path -LiteralPath $root -ErrorAction Stop)) { continue }
            foreach ($tree in ([IO.DirectoryInfo]::new($root)).EnumerateDirectories()) {
                if ($tree.Name -match '^(?:issue-)?(\d+)$' -or $tree.Name -match '^agy-(\d+)-[a-f0-9]{6}$') {
                    $protected[$Matches[1]] = $true
                }
            }
        }
        if (@($candidates.Values | Where-Object { $_ -and -not $protected.ContainsKey($_) }).Count) {
            # Tracking refs may be missing. On a failed lookup defer pruning until the next sweep.
            $local = Invoke-QueueGitChecked $RepoRoot @('for-each-ref', '--format=%(refname)', 'refs/heads/agent-recovery/', 'refs/remotes/origin/agent-recovery/')
            $remote = Invoke-QueueGitChecked $RepoRoot @('ls-remote', '--heads', 'origin', 'refs/heads/agent-recovery/*')
            $journalPath = Get-QueuePublicationJournalPath $RepoRoot
            $journal = Read-QueueJson -Path $journalPath
            if (-not $journal -and (Test-Path -LiteralPath $journalPath -ErrorAction Stop)) { throw 'Unreadable publication journal.' }
            $pending = if ($journal) { $journal.recovery } else { '' }
            foreach ($ref in (@($local, $remote, $pending) -split '[\r\n]+')) {
                if ($ref -match '(^|/)agent-recovery/(\d+)/') { $protected[$Matches[2]] = $true }
            }
        }
        $open = @{}
        if ($browserRuns.Count) { foreach ($n in @(Get-QueueOpenIssueNumbers -Repository $Repository)) { $open[[string]$n] = $true } }
        foreach ($path in $candidates.Keys) {
            $issue = $candidates[$path]
            if ($issue -and $protected.ContainsKey($issue)) { continue }
            $isBrowser = $browserRuns.ContainsKey($path)
            if ($isBrowser -and $open.ContainsKey($issue)) { continue }
            try {
                if (-not (Test-QueueOldLogTree ([IO.DirectoryInfo]::new($path)) $(if ($isBrowser) { $browserCutoff } else { $cutoff }) -LogsOnly:$logsOnly.ContainsKey($path))) { continue }
                if (-not $PSCmdlet.ShouldProcess($path, 'Remove stale queue logs')) { continue }
                [IO.Directory]::Delete($path, $true)
                Write-Host "Removed stale queue logs at $path"
            }
            catch { Write-Warning "Could not prune $path. $($_.Exception.Message)" }
        }
    }
    catch { Write-Warning "Run log cleanup deferred. $($_.Exception.Message)" }
}
