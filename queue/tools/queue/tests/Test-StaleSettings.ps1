param([Parameter(Mandatory)][string]$QueueDir, [Parameter(Mandatory)][string]$Scratch)

# Offline checks of the start-time comparison of a project's .afkmode with the remote default branch
# (Assert-QueueProjectSettingsCurrent): behind or edited is refused, also through a junction and with autocrlf,
# and the fetch keeps the user's ssh command. Dot-sourced by the fast suite's 'engine' group.

Write-Host 'Stale project settings (refused at start)'
$root = Join-Path $Scratch 'stale'
$null = New-Item -ItemType Directory -Force -Path $root
$utf8 = [Text.UTF8Encoding]::new($false)
$git = { param([string]$Dir, [string[]]$A) Invoke-QueueGitChecked -RepoRoot $Dir -Arguments $A }
$outcome = {
    # The message of a refusal, or 'ok'.
    param([string]$Dir)
    try { Assert-QueueProjectSettingsCurrent -ProjectRoot $Dir -Branch 'main' 3>$null; 'ok' } catch { $_.Exception.Message }
}
$remote = Join-Path $root 'remote.git'
$null = & $git $root @('init', '-q', '--bare', '-b', 'main', $remote)
$clone = {
    param([string]$Name, [string]$Autocrlf = 'false')
    $dir = Join-Path $root $Name
    $null = & $git $root @('clone', '-q', '-c', "core.autocrlf=$Autocrlf", $remote, $dir)
    foreach ($a in @(@('config', 'user.name', 'Queue Test'), @('config', 'user.email', 'queue@example.invalid'), @('config', 'commit.gpgsign', 'false'), @('config', 'core.autocrlf', $Autocrlf), @('checkout', '-q', '-B', 'main'))) { $null = & $git $dir $a }
    $dir
}
$seed = & $clone 'seed'
$null = New-Item -ItemType Directory -Path (Join-Path $seed '.afkmode')
[IO.File]::WriteAllText((Join-Path $seed '.afkmode\config.yml'), "queue:`n  Project: example`n", $utf8)
[IO.File]::WriteAllText((Join-Path $seed '.gitignore'), ".afkmode/local.yml`n", $utf8)
foreach ($a in @(@('add', '-A'), @('commit', '-q', '-m', 'settings'), @('push', '-q', '-u', 'origin', 'main'))) { $null = & $git $seed $a }
$hostCheckout = & $clone 'host'

# The remote gains a settings change the host has not pulled.
$equal = & $outcome $hostCheckout
[IO.File]::WriteAllText((Join-Path $seed '.afkmode\config.yml'), "queue:`n  Project: example`n  Gates: []`n", $utf8)
foreach ($a in @(@('commit', '-q', '-am', 'new settings'), @('push', '-q', 'origin', 'main'))) { $null = & $git $seed $a }
$message = & $outcome $hostCheckout
Assert-That ($equal -eq 'ok' -and $message -match 'differ from origin/main' -and $message -match '\.afkmode/config\.yml') 'settings equal to the remote branch start; a checkout behind them is refused, naming the file'
$null = & $git $hostCheckout @('pull', '-q', '--ff-only')

# A project reached through a junction is still the top of its checkout: an edit there is refused, not skipped.
[IO.File]::AppendAllText((Join-Path $hostCheckout '.afkmode\config.yml'), "  Extra: 1`n")
$junction = Join-Path $root 'junction'
$null = New-Item -ItemType Junction -Path $junction -Target $hostCheckout
$viaJunction = & $outcome $junction
[IO.Directory]::Delete($junction)
Assert-That ($viaJunction -match '\.afkmode/config\.yml') 'an uncommitted edit under .afkmode is refused, also through a junction'

# The fetch keeps the user's own ssh command (core.sshCommand): the marker script must run.
$sshCheckout = & $clone 'ssh'
$marker = Join-Path $root 'ssh-marker.txt'
$markerScript = (Join-Path $root 'ssh-marker.sh').Replace([string][char]92, '/')
[IO.File]::WriteAllText($markerScript, "echo ran > '" + $marker.Replace([string][char]92, '/') + "'`nexit 1`n", $utf8)
$null = & $git $sshCheckout @('config', 'core.sshCommand', "sh $markerScript")
$null = & $git $sshCheckout @('remote', 'set-url', 'origin', 'ssh://example.invalid/none.git')
$null = & $outcome $sshCheckout
Assert-That (Test-Path -LiteralPath $marker) 'the fetch uses the configured core.sshCommand instead of an injected one'

# A checkout with core.autocrlf=true: git's line-ending warnings are not file names, and an LF rewrite of identical content is no difference.
$crlfCheckout = & $clone 'crlf' 'true'
$crlfFile = Join-Path $crlfCheckout '.afkmode\config.yml'
[IO.File]::WriteAllText($crlfFile, ([IO.File]::ReadAllText($crlfFile) -replace "`r`n", "`n"), $utf8)
Assert-That ((& $outcome $crlfCheckout) -eq 'ok') 'with core.autocrlf=true an identical file rewritten with LF line endings is not a difference'
