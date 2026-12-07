[CmdletBinding()]
param(
    # The engine commit to check: a sha or ref of the engine checkout's origin/main.
    [string]$Commit = 'refs/remotes/origin/main',
    # A YAML file (usually the profile) whose `Pin:` line under `Engine:` is rewritten to the checked sha.
    [string]$ProfilePath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Optional. Watchers run the latest origin/main by default, so nothing needs promoting. This runs the engine's
# fast and smoke checks on one pushed commit and prints its sha; with -ProfilePath that sha is written as the
# queue.Engine.Pin troubleshooting override (remove the line, or set it to latest, to go back to the default).
# Running watchers keep their engine until they are restarted. Run it from a short checkout path: the
# suites build nested test repositories near Windows' 260-character limit.
$repo = (& git -C $PSScriptRoot rev-parse --show-toplevel)
if ($LASTEXITCODE -ne 0) { throw 'Promote-AgentQueue.ps1 must run from a checkout of the engine repository.' }
$sha = (& git -C $repo rev-parse --verify "$Commit^{commit}")
if ($LASTEXITCODE -ne 0) { throw "Unknown commit: $Commit" }
& git -C $repo merge-base --is-ancestor $sha refs/remotes/origin/main
if ($LASTEXITCODE -ne 0) {
    # A commit pushed since the last fetch: fetch once and ask again.
    & git -C $repo fetch -q origin main
    & git -C $repo merge-base --is-ancestor $sha refs/remotes/origin/main
    if ($LASTEXITCODE -ne 0) { throw "$sha is not on origin/main, even after fetching it." }
}

function Set-QueueProfilePin {
    <# Rewrites `Pin:` inside the `Engine:` mapping that sits under the top-level `queue:` mapping of a YAML file,
       line by line, so comments, line endings and the byte-order mark of the file stay as they are. The sha is
       quoted: a hex string made of digits and one 'e' would otherwise read as a number. #>
    param([string]$Path, [string]$Sha)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Profile file not found: $Path" }
    $bytes = [IO.File]::ReadAllBytes($Path)
    $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $text = [Text.UTF8Encoding]::new($false).GetString($bytes, $(if ($hasBom) { 3 } else { 0 }), $bytes.Length - $(if ($hasBom) { 3 } else { 0 }))
    $newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = [regex]::Split($text, '\r?\n')
    $queueIndent = -1
    $engineIndent = -1
    $done = $false
    for ($i = 0; $i -lt $lines.Length; $i++) {
        $line = $lines[$i]
        if ($line -match '^\s*$' -or $line -match '^\s*#') { continue }
        $indent = ([regex]::Match($line, '^\s*')).Length
        if ($engineIndent -ge 0 -and $indent -le $engineIndent) { $engineIndent = -1 }
        if ($queueIndent -ge 0 -and $indent -le $queueIndent) { $queueIndent = -1; $engineIndent = -1 }
        if ($queueIndent -lt 0 -and $line -match '^(\s*)queue:\s*(#.*)?$' -and $Matches[1].Length -eq 0) { $queueIndent = 0; continue }
        if ($queueIndent -ge 0 -and $engineIndent -lt 0 -and $line -match '^(\s+)Engine:\s*(#.*)?$') { $engineIndent = $Matches[1].Length; continue }
        if ($engineIndent -ge 0 -and $line -match '^(\s+)Pin:\s*.*$') { $lines[$i] = '{0}Pin: "{1}"' -f $Matches[1], $Sha; $done = $true; break }
    }
    if (-not $done) { throw "No 'Pin:' line under 'queue:' / 'Engine:' in $Path. Add it (queue: / Engine: / Pin: `"$Sha`") and run this again." }
    $out = [Text.UTF8Encoding]::new($false).GetBytes(($lines -join $newline))
    if ($hasBom) { $out = [byte[]](0xEF, 0xBB, 0xBF) + $out }
    [IO.File]::WriteAllBytes($Path, $out)
}

# A short folder: the suites build nested test repositories, and a longer path breaks Windows' 260-character limit.
$work = Join-Path $repo ".agent-scratch\aqp\$($sha.Substring(0, 10))"
$null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $work)
& git -C $repo worktree add --detach $work $sha
if ($LASTEXITCODE -ne 0) { throw 'Could not make a worktree for the checks.' }
try {
    $test = Join-Path $work 'queue\tools\queue\Test-AgentQueue.ps1'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $test
    if ($LASTEXITCODE -ne 0) { throw 'The fast checks failed; nothing was promoted.' }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $test -Smoke
    if ($LASTEXITCODE -ne 0) { throw 'The smoke checks failed; nothing was promoted.' }
}
finally { & git -C $repo worktree remove $work }
if ($ProfilePath) {
    Set-QueueProfilePin -Path $ProfilePath -Sha $sha
    Write-Host "Engine.Pin in $ProfilePath is now $sha (an override of the latest-engine default). Each watcher takes it at its next start."
}
Write-Host $sha
