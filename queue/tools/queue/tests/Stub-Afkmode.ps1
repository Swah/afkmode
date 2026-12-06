# Offline stand-in for the `afkmode check` commands, used by tests\Test-CheckGates.ps1 (copied there as
# afkmode.ps1, because the engine only runs a program named afkmode). No project config, no providers: a
# "finding" is any line holding the word VIOLATION, which makes baselines easy to build in a test.
#   check snapshot --project P --session S    stores the violating lines of P as the baseline of S
#   check run --project P --json --session S | --base SHA
#                                             new violating lines are findings (exit 1), lines the baseline
#                                             already had are debt (exit 0); an unknown session is a
#                                             'baseline' error (exit 2)
#   check list --project P --json             one stub check plus the project's config file (a digest input)
#   check forget --project P --session S      deletes the stored baseline of S
#   version                                   AFKMODE_STUB_VERSION (default 1.0)
#   config --section check --json --project P   one check per `command: [..]` line of config.yml (and local.yml unless AFKMODE_IGNORE_PROJECT_LOCAL=1)
# Environment: AFKMODE_STUB_STATE (a folder; calls.log records every call), AFKMODE_STUB_MODE=error (every run
# is a setup failure of kind AFKMODE_STUB_KIND, default setup; AFKMODE_STUB_MODE=timeout is a 'timeout' error),
# AFKMODE_STUB_SNAPSHOT=fail (the snapshot fails). env.log records the environment each call saw.

$ErrorActionPreference = 'Stop'
$state = $env:AFKMODE_STUB_STATE
$words = @($args | ForEach-Object { [string]$_ })
[IO.File]::AppendAllText((Join-Path $state 'calls.log'), (($words -join ' ') + "`n"))
[IO.File]::AppendAllText((Join-Path $state 'env.log'), ((($words -join ' ') + " | ignore_local=$($env:AFKMODE_IGNORE_PROJECT_LOCAL) | nodefcwd=$($env:NoDefaultCurrentDirectoryInExePath) | nobytecode=$($env:PYTHONDONTWRITEBYTECODE) | pycache=$($env:PYTHONPYCACHEPREFIX) | cwd=$((Get-Location).Path)") + "`n"))
function Get-Option([string]$Name) {
    $i = [array]::IndexOf($words, $Name)
    if ($i -ge 0 -and $i + 1 -lt $words.Count) { return $words[$i + 1] }
    return ''
}
function Write-Report($Object, [int]$Code) { Write-Output ($Object | ConvertTo-Json -Depth 8 -Compress); exit $Code }
function Get-Violations([string]$Dir) {
    $found = @()
    foreach ($file in @(& git -C $Dir ls-files -co --exclude-standard)) {
        $path = Join-Path $Dir $file
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        $n = 0
        foreach ($line in [IO.File]::ReadAllLines($path)) {
            $n++
            if ($line -match 'VIOLATION') { $found += [pscustomobject]@{ path = [string]$file; line = $n; text = $line.Trim() } }
        }
    }
    return @($found)
}
function Get-BaseViolations([string]$Dir, [string]$Base) {
    $found = @()
    foreach ($row in @(& git -C $Dir grep -n --no-color VIOLATION $Base)) {
        $m = [regex]::Match([string]$row, '^[0-9a-f]+:(?<path>[^:]+):(?<line>\d+):(?<text>.*)$')
        if ($m.Success) { $found += [pscustomobject]@{ path = $m.Groups['path'].Value; line = [int]$m.Groups['line'].Value; text = $m.Groups['text'].Value.Trim() } }
    }
    return @($found)
}

$project = Get-Option '--project'
if (-not $project) { $project = (Get-Location).Path }
function Get-ConfigText {
    $text = ''
    foreach ($layer in '.afkmode\config.yml', '.afkmode\local.yml') {
        if ($layer -like '*local.yml' -and $env:AFKMODE_IGNORE_PROJECT_LOCAL -eq '1') { continue }
        $config = Join-Path $project $layer
        if (Test-Path -LiteralPath $config) { $text += [IO.File]::ReadAllText($config) }
    }
    return $text
}
if ($words[0] -eq 'version') { Write-Output $(if ($env:AFKMODE_STUB_VERSION) { $env:AFKMODE_STUB_VERSION } else { '1.0' }); exit 0 }
if ($words[0] -eq 'config') {
    # The resolved check section: each `command: [a, b, c]` line of the config is one check's argv.
    $checks = @()
    foreach ($line in ((Get-ConfigText) -split "`n")) {
        $m = [regex]::Match($line, '^\s*(?:-\s*)?command:\s*\[(?<items>.*)\]\s*$')
        if ($m.Success) { $checks += , @{ name = "check$($checks.Count + 1)"; command = @($m.Groups['items'].Value -split ',' | ForEach-Object { $_.Trim().Trim('"', "'") } | Where-Object { $_ }) } }
    }
    if ($env:AFKMODE_STUB_CONFIG -eq 'fail') { [Console]::Error.WriteLine('stub config failure'); exit 2 }
    Write-Output (@{ checks = @($checks) } | ConvertTo-Json -Depth 6 -Compress)
    exit 0
}
$sessions = Join-Path $state 'sessions'
$null = New-Item -ItemType Directory -Force -Path $sessions
switch ($words[1]) {
    'snapshot' {
        $session = Get-Option '--session'
        if ($env:AFKMODE_STUB_SNAPSHOT -eq 'fail') { Write-Report @{ schema = 'afkmode.findings/1'; check = 'all'; status = 'error'; kind = 'setup'; message = 'stub snapshot failure'; findings = @() } 2 }
        $file = Join-Path $sessions "$session.json"
        $created = -not (Test-Path -LiteralPath $file)
        if ($created) { [IO.File]::WriteAllText($file, (@{ session = $session; violations = @(Get-Violations $project) } | ConvertTo-Json -Depth 6 -Compress)) }
        Write-Report @{ schema = 'afkmode.check-snapshot/1'; session = $session; created = $created; status = 'captured'; check = 'all'; findings = @() } 0
    }
    'list' {
        Write-Output (@{ checks = @(@{ name = 'stub'; command = @('stub'); config = (Get-ConfigText) }) } | ConvertTo-Json -Depth 6 -Compress)
        exit 0
    }
    'forget' {
        $file = Join-Path $sessions ("$(Get-Option '--session').json")
        $existed = Test-Path -LiteralPath $file
        if ($existed) { [IO.File]::Delete($file) }
        Write-Report @{ schema = 'afkmode.findings/1'; check = 'all'; status = 'forgotten'; findings = @(); existed = $existed } 0
    }
    'run' {
        if ($env:AFKMODE_STUB_MODE -eq 'error') { Write-Report @{ schema = 'afkmode.findings/1'; check = 'all'; status = 'error'; kind = $(if ($env:AFKMODE_STUB_KIND) { $env:AFKMODE_STUB_KIND } else { 'setup' }); message = 'stub setup failure'; findings = @() } 2 }
        if ($env:AFKMODE_STUB_MODE -eq 'timeout') { Write-Report @{ schema = 'afkmode.findings/1'; check = 'all'; status = 'error'; kind = 'timeout'; message = 'stub check exceeded its time'; findings = @() } 2 }
        $session = Get-Option '--session'
        $base = Get-Option '--base'
        if ($session) {
            $file = Join-Path $sessions "$session.json"
            if (-not (Test-Path -LiteralPath $file)) { Write-Report @{ schema = 'afkmode.findings/1'; check = 'all'; status = 'error'; kind = 'baseline'; message = "No snapshot for session '$session'."; findings = @() } 2 }
            $before = @((Get-Content -Raw -LiteralPath $file | ConvertFrom-Json).violations)
        }
        else { $before = @(Get-BaseViolations $project $base) }
        $current = @(Get-Violations $project)
        $unused = New-Object System.Collections.ArrayList
        foreach ($b in $before) { $null = $unused.Add($b) }
        $findings = @(); $debt = @()
        foreach ($c in $current) {
            $hit = $null
            foreach ($b in $unused) { if ($b.path -ceq $c.path -and $b.text -ceq $c.text) { $hit = $b; break } }
            $row = @{ check = 'stub'; path = $c.path; line = $c.line; rule = 'no-violation'; severity = 'error'; subject = $c.text; message = "found $($c.text)"; fix = 'Remove the VIOLATION word.' }
            if ($null -ne $hit) { $unused.Remove($hit); $debt += $row } else { $findings += $row }
        }
        $status = if ($findings.Count -gt 0) { 'blocked' } else { 'passed' }
        Write-Report @{ schema = 'afkmode.findings/1'; check = 'all'; status = $status; findings = @($findings); debt = @($debt); checks = @(@{ name = 'stub'; status = $status }); changed_paths = @($current | ForEach-Object { $_.path }) } $(if ($findings.Count -gt 0) { 1 } else { 0 })
    }
    default { Write-Report @{ schema = 'afkmode.findings/1'; check = 'all'; status = 'error'; kind = 'setup'; message = "stub: unknown command $($words -join ' ')"; findings = @() } 2 }
}
