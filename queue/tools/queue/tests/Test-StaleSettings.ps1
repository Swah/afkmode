param([Parameter(Mandatory)][string]$QueueDir, [Parameter(Mandatory)][string]$Scratch)

# Offline checks of the start-time comparison of a project's .afkmode with the remote default branch
# (Assert-QueueProjectSettingsCurrent): behind is refused, equal passes, -Allow warns and proceeds, an uncommitted
# edit or a new file is refused, an unreachable remote only warns. Dot-sourced by the fast suite's 'engine' group.

Write-Host 'Stale project settings (refused at start, bypassable)'
$root = Join-Path $Scratch 'stale'
$null = New-Item -ItemType Directory -Force -Path $root
$utf8 = [Text.UTF8Encoding]::new($false)
$git = { param([string]$Dir, [string[]]$A) Invoke-QueueGitChecked -RepoRoot $Dir -Arguments $A }
$outcome = {
    # The message of a refusal, or 'ok' (the warnings of the call are left in $script:staleWarnings).
    param([string]$Dir, [switch]$Allow)
    $script:staleWarnings = @()
    try { Assert-QueueProjectSettingsCurrent -ProjectRoot $Dir -Branch 'main' -Allow:$Allow -WarningVariable w 3>$null; $script:staleWarnings = @($w); 'ok' }
    catch { $script:staleWarnings = @($w); $_.Exception.Message }
}
$remote = Join-Path $root 'remote.git'
$null = & $git $root @('init', '-q', '--bare', '-b', 'main', $remote)
$clone = {
    param([string]$Name)
    $dir = Join-Path $root $Name
    $null = & $git $root @('clone', '-q', '-c', 'core.autocrlf=false', $remote, $dir)
    foreach ($a in @(@('config', 'user.name', 'Queue Test'), @('config', 'user.email', 'queue@example.invalid'), @('config', 'commit.gpgsign', 'false'), @('config', 'core.autocrlf', 'false'), @('checkout', '-q', '-B', 'main'))) { $null = & $git $dir $a }
    $dir
}
$seed = & $clone 'seed'
$null = New-Item -ItemType Directory -Path (Join-Path $seed '.afkmode')
[IO.File]::WriteAllText((Join-Path $seed '.afkmode\config.yml'), "queue:`n  Project: example`n", $utf8)
[IO.File]::WriteAllText((Join-Path $seed '.gitignore'), ".afkmode/local.yml`n", $utf8)
foreach ($a in @(@('add', '-A'), @('commit', '-q', '-m', 'settings'), @('push', '-q', '-u', 'origin', 'main'))) { $null = & $git $seed $a }
$hostCheckout = & $clone 'host'

Assert-That ((& $outcome $hostCheckout) -eq 'ok') 'settings equal to the remote branch start'

# The remote gains a settings change the host has not pulled.
[IO.File]::WriteAllText((Join-Path $seed '.afkmode\config.yml'), "queue:`n  Project: example`n  Gates: []`n", $utf8)
foreach ($a in @(@('commit', '-q', '-am', 'new settings'), @('push', '-q', 'origin', 'main'))) { $null = & $git $seed $a }
$message = & $outcome $hostCheckout
Assert-That ($message -match 'differ from origin/main' -and $message -match '\.afkmode/config\.yml' -and $message -match 'git pull --ff-only' -and $message -match 'commit and push') 'a checkout behind the remote settings is refused, naming the file and the way out'
$message = & $outcome $hostCheckout -Allow
Assert-That ($message -eq 'ok' -and @($script:staleWarnings | Where-Object { $_ -match '\.afkmode/config\.yml' -and $_ -match 'AllowStaleSettings' }).Count -eq 1) '-Allow starts anyway and warns with the differing file'
$null = & $git $hostCheckout @('pull', '-q', '--ff-only')
Assert-That ((& $outcome $hostCheckout) -eq 'ok') 'after a fast-forward the same checkout starts'

# An uncommitted edit under .afkmode is a difference too; a change elsewhere is not; a new file counts; an ignored one does not.
[IO.File]::AppendAllText((Join-Path $hostCheckout 'unrelated.txt'), "x`n")
Assert-That ((& $outcome $hostCheckout) -eq 'ok') 'an untracked file outside .afkmode is not a settings difference'
[IO.File]::AppendAllText((Join-Path $hostCheckout '.afkmode\config.yml'), "  Extra: 1`n")
$message = & $outcome $hostCheckout
Assert-That ($message -match '\.afkmode/config\.yml') 'an uncommitted edit under .afkmode is refused'
$null = & $git $hostCheckout @('checkout', '-q', '--', '.afkmode')
[IO.File]::WriteAllText((Join-Path $hostCheckout '.afkmode\local.yml'), "queue: {}`n", $utf8)
Assert-That ((& $outcome $hostCheckout) -eq 'ok') 'an ignored local layer file is not a settings difference'
$extra = Join-Path $hostCheckout '.afkmode\extra.yml'
[IO.File]::WriteAllText($extra, "queue: {}`n", $utf8)
$message = & $outcome $hostCheckout
Assert-That ($message -match '\.afkmode/extra\.yml') 'a new unignored file under .afkmode is refused'
[IO.File]::Delete($extra)

# Offline: the fetch fails, the check warns and continues (still comparing with the last known remote state).
$null = & $git $hostCheckout @('remote', 'set-url', 'origin', (Join-Path $root 'missing.git'))
$message = & $outcome $hostCheckout
Assert-That ($message -eq 'ok' -and $script:staleWarnings.Count -ge 1) 'an unreachable remote warns and does not block the start'
[IO.File]::AppendAllText((Join-Path $hostCheckout '.afkmode\config.yml'), "  Extra: 1`n")
$message = & $outcome $hostCheckout
Assert-That ($message -match '\.afkmode/config\.yml') 'a failed fetch still refuses a difference from the last known remote state'
$null = & $git $hostCheckout @('checkout', '-q', '--', '.afkmode')
$message = & $outcome (Join-Path $root 'not-a-checkout')
Assert-That ($message -eq 'ok') 'a folder that is not a git checkout only warns'

# The launcher wiring: a start is checked, helper commands are not, and the bypass is accepted in both spellings.
$launcher = [IO.File]::ReadAllText((Join-Path (Split-Path -Parent (Split-Path -Parent $QueueDir)) 'Launch-AgentQueue.ps1'))
Assert-That ($launcher -match 'if \(-not \$action\) \{[\s\S]{0,300}?Assert-QueueProjectSettingsCurrent' -and $launcher -match '/allow-stale-settings' -and $launcher -match '\[switch\]\$AllowStaleSettings') 'the launcher checks starts only and accepts /allow-stale-settings and -AllowStaleSettings'
