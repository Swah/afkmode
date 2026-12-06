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

# A project reached through a junction is still the top of its checkout.
$junction = Join-Path $root 'junction'
$null = New-Item -ItemType Junction -Path $junction -Target $hostCheckout
$message = & $outcome $junction
Assert-That ($message -eq 'ok' -and @($script:staleWarnings | Where-Object { $_ -match 'not the top' }).Count -eq 0) 'a project reached through a junction is compared, not skipped'
[IO.Directory]::Delete($junction)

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

# The fetch keeps the user's own ssh command (core.sshCommand): the marker script must run.
$sshCheckout = & $clone 'ssh'
$marker = Join-Path $root 'ssh-marker.txt'
$markerScript = (Join-Path $root 'ssh-marker.sh').Replace([string][char]92, '/')
[IO.File]::WriteAllText($markerScript, "echo ran > '" + $marker.Replace([string][char]92, '/') + "'`nexit 1`n", $utf8)
$null = & $git $sshCheckout @('config', 'core.sshCommand', "sh $markerScript")
$null = & $git $sshCheckout @('remote', 'set-url', 'origin', 'ssh://example.invalid/none.git')
$null = & $outcome $sshCheckout
Assert-That (Test-Path -LiteralPath $marker) 'the fetch uses the configured core.sshCommand instead of an injected one'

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

# A checkout with core.autocrlf=true: git's line-ending warnings are not file names, and an LF rewrite of identical content is no difference.
$crlfCheckout = & $clone 'crlf' 'true'
$crlfFile = Join-Path $crlfCheckout '.afkmode\config.yml'
[IO.File]::WriteAllText($crlfFile, ([IO.File]::ReadAllText($crlfFile) -replace "`r`n", "`n"), $utf8)
$message = & $outcome $crlfCheckout
Assert-That ($message -eq 'ok') 'with core.autocrlf=true an identical file rewritten with LF line endings is not a difference (no line-ending warning is listed as a file)'
[IO.File]::AppendAllText($crlfFile, "  Extra: 1`n")
Assert-That ((& $outcome $crlfCheckout) -match '\.afkmode/config\.yml') 'with core.autocrlf=true a real edit is still refused'

# The hooks file and Project.PromptFile are compared too; a folder inside another repository is skipped.
$pathsCheckout = & $clone 'paths'
$null = New-Item -ItemType Directory -Force -Path (Join-Path $pathsCheckout 'tools\queue')
[IO.File]::WriteAllText((Join-Path $pathsCheckout 'tools\queue\queue.hooks.ps1'), "# hooks`n", $utf8)
[IO.File]::WriteAllText((Join-Path $pathsCheckout 'prompt.md'), "prompt`n", $utf8)
$null = New-Item -ItemType Directory -Force -Path (Join-Path $pathsCheckout 'docs')
[IO.File]::WriteAllText((Join-Path $pathsCheckout 'docs\x.md'), "x`n", $utf8)
foreach ($a in @(@('add', '-A'), @('commit', '-q', '-m', 'hooks and prompt'), @('push', '-q', 'origin', 'main'))) { $null = & $git $pathsCheckout $a }
$withPrompt = { param([string]$Dir) try { Assert-QueueProjectSettingsCurrent -ProjectRoot $Dir -Branch 'main' -ExtraPaths @('prompt.md') 3>$null; 'ok' } catch { $_.Exception.Message } }
[IO.File]::AppendAllText((Join-Path $pathsCheckout 'tools\queue\queue.hooks.ps1'), "# edited`n")
Assert-That ((& $withPrompt $pathsCheckout) -match 'queue\.hooks\.ps1') 'an edited hooks file is a settings difference'
$null = & $git $pathsCheckout @('checkout', '-q', '--', 'tools')
[IO.File]::AppendAllText((Join-Path $pathsCheckout 'docs\x.md'), "edited`n")
$literal = try { Assert-QueueProjectSettingsCurrent -ProjectRoot $pathsCheckout -Branch 'main' -ExtraPaths @('docs/[x].md') 3>$null; 'ok' } catch { $_.Exception.Message }
Assert-That ($literal -eq 'ok') 'a prompt file named with pattern characters is a literal name: docs/x.md changing is not a difference for docs/[x].md'
$null = & $git $pathsCheckout @('checkout', '-q', '--', 'docs')
[IO.File]::AppendAllText((Join-Path $pathsCheckout 'prompt.md'), "edited`n")
Assert-That ((& $withPrompt $pathsCheckout) -match 'prompt\.md' -and (& $outcome $pathsCheckout) -eq 'ok') 'Project.PromptFile is compared when named, and ignored otherwise'
$inner = Join-Path $pathsCheckout 'inner'
$null = New-Item -ItemType Directory -Path (Join-Path $inner '.afkmode')
$message = & $outcome $inner
Assert-That ($message -eq 'ok' -and $script:staleWarnings.Count -ge 1) 'a folder that is only inside another checkout is skipped with a warning, never compared with that checkout''s remote'
