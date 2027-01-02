Set-StrictMode -Version Latest

# Where the queue's settings come from. The engine does not read per-project settings files: it asks
# `afkmode config --json --section queue --project <root>`, which merges the profile, project, machine and
# local layers. Everything here runs in Windows PowerShell 5.1 and PowerShell 7.
#
# Order of precedence, first match wins:
#   1. AGENT_QUEUE_CONFIG            a .psd1 that replaces everything (the self-tests' disposable configs).
#   2. AGENT_QUEUE_CONFIG_JSON       a JSON file holding the resolved `queue` section of ONE project root,
#      + AGENT_QUEUE_CONFIG_JSON_ROOT  named by the second variable. Only a launcher (Launch-AgentQueue.ps1)
#                                    writes it, one file per watcher run, so every process of that watcher
#                                    sees the settings the watcher started with. It is honoured only for
#                                    that root and deleted when the launcher exits.
#   3. afkmode config                run once per process and root, answered from memory afterwards. Nothing
#                                    is persisted, so a process the launcher did not start (a shim, the
#                                    supervisor, a script run by hand) always sees the current settings.

. (Join-Path $PSScriptRoot 'AgentQueue.NativeArguments.ps1')

$script:QueueConfigDir = $PSScriptRoot
$script:QueueResolvedSections = @{}
$script:QueueResolvedJson = ''

function ConvertTo-QueueHashtable {
    <# A parsed JSON value as the engine's own types: objects become hashtables (the callers test
       -is [hashtable] and -is [IDictionary]; Import-PowerShellDataFile gave the same), arrays stay arrays
       (one-element and empty ones too), decimals become doubles and whole numbers Int32 when they fit. #>
    param([AllowNull()]$Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [string] -or $Value -is [bool]) { return $Value }
    # PowerShell 7 turns an ISO-looking JSON string into a DateTime; the engine compares and writes these as text.
    if ($Value -is [DateTime]) { return $Value.ToString('o') }
    if ($Value -is [DateTimeOffset]) { return $Value.ToString('o') }
    if ($Value -is [System.Management.Automation.PSCustomObject] -or $Value -is [System.Collections.IDictionary]) {
        $table = @{}
        if ($Value -is [System.Collections.IDictionary]) {
            foreach ($key in @($Value.Keys)) { $table[[string]$key] = ConvertTo-QueueHashtable -Value $Value[$key] }
        }
        else {
            foreach ($property in $Value.PSObject.Properties) { $table[[string]$property.Name] = ConvertTo-QueueHashtable -Value $property.Value }
        }
        return $table
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $items = New-Object System.Collections.Generic.List[object]
        foreach ($item in $Value) { $items.Add((ConvertTo-QueueHashtable -Value $item)) }
        return , $items.ToArray()
    }
    if ($Value -is [decimal]) { return [double]$Value }
    if ($Value -is [long] -and $Value -ge [int]::MinValue -and $Value -le [int]::MaxValue) { return [int]$Value }
    return $Value
}

function ConvertFrom-QueueConfigJson {
    <# A resolved `queue` section from JSON text, as hashtables. A `{ "queue": { ... } }` wrapper is accepted. #>
    param([Parameter(Mandatory)][string]$Text, [string]$Source = 'the queue settings')
    try { $parsed = ConvertFrom-Json -InputObject $Text } catch { throw "$Source is not valid JSON: $($_.Exception.Message)" }
    $section = ConvertTo-QueueHashtable -Value $parsed
    if ($section -isnot [hashtable]) { throw "$Source must hold a JSON object." }
    if ($section.Count -eq 1 -and $section.ContainsKey('queue') -and $section['queue'] -is [hashtable]) { $section = $section['queue'] }
    return $section
}

function Get-QueueRootKey {
    <# One spelling of a project root for comparing and caching: full path, no trailing separator, lower case. #>
    param([Parameter(Mandatory)][string]$Root)
    $full = $Root
    try { $full = [IO.Path]::GetFullPath($Root) } catch { }
    return $full.TrimEnd('\', '/').ToLowerInvariant()
}

function Get-QueueSha256Text {
    param([Parameter(Mandatory)][string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return (-join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)) | ForEach-Object { $_.ToString('x2') })) }
    finally { $sha.Dispose() }
}

function Read-QueueConfigJson {
    <# A resolved `queue` section from a launcher's settings file. When the launcher also exported the content
       hash (AGENT_QUEUE_CONFIG_JSON_SHA256) a file that no longer matches is refused. #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "The queue settings file $Path (AGENT_QUEUE_CONFIG_JSON) does not exist." }
    $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    $expected = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_CONFIG_JSON_SHA256')
    if (-not [string]::IsNullOrWhiteSpace($expected) -and (Get-QueueSha256Text -Text $text) -ne $expected) {
        throw "The queue settings file $Path changed after the launcher wrote it."
    }
    return (ConvertFrom-QueueConfigJson -Text $text -Source "The queue settings file $Path")
}

function Get-QueueSettingsFileDir {
    param([Parameter(Mandatory)][string]$ProjectRoot)
    return (Join-Path $ProjectRoot '.agent-run\engine')
}

function Remove-QueueDeadSettingsFiles {
    <# Deletes the settings files of launchers that are gone. A file belongs to the process id in its name; a
       file whose process still runs is never touched. #>
    param([Parameter(Mandatory)][string]$ProjectRoot)
    $dir = Get-QueueSettingsFileDir -ProjectRoot $ProjectRoot
    foreach ($candidate in @(Get-ChildItem -LiteralPath $dir -Filter 'settings-*.json' -File -ErrorAction SilentlyContinue)) {
        if ($candidate.Name -cnotmatch '^settings-(\d+)-\d+\.json$') { continue }
        if ($null -ne (Get-Process -Id ([int]$Matches[1]) -ErrorAction SilentlyContinue)) { continue }
        Remove-Item -LiteralPath $candidate.FullName -ErrorAction SilentlyContinue
    }
}

function Publish-QueueSettingsFile {
    <# For a launcher only. Writes the resolved settings of this watcher run to
       <root>\.agent-run\engine\settings-<launcher pid>-<ticks>.json (written beside it, then moved, so a reader
       never sees half of it) and exports it with the root it is for. Remove-QueueSettingsFile deletes it when
       the launcher ends. Returns the path. #>
    param([Parameter(Mandatory)][string]$ProjectRoot, [Parameter(Mandatory)][string]$Json,
        # Where to write it, and the root to export it for, when they are not the project's own (the self-tests'
        # supervisor stands in for a launcher this way).
        [string]$Directory = '', [string]$ForRoot = '')
    $dir = if ($Directory) { $Directory } else { Get-QueueSettingsFileDir -ProjectRoot $ProjectRoot }
    if (-not $ForRoot) { $ForRoot = $ProjectRoot }
    $null = New-Item -ItemType Directory -Force -Path $dir
    if (-not $Directory) { Remove-QueueDeadSettingsFiles -ProjectRoot $ProjectRoot }
    $path = Join-Path $dir ('settings-{0}-{1}.json' -f $PID, [DateTime]::UtcNow.Ticks)
    $temp = "$path.tmp"
    [IO.File]::WriteAllText($temp, $Json, [Text.UTF8Encoding]::new($false))
    Move-Item -LiteralPath $temp -Destination $path -ErrorAction Stop
    [Environment]::SetEnvironmentVariable('AGENT_QUEUE_CONFIG_JSON', $path)
    [Environment]::SetEnvironmentVariable('AGENT_QUEUE_CONFIG_JSON_ROOT', $ForRoot)
    [Environment]::SetEnvironmentVariable('AGENT_QUEUE_CONFIG_JSON_SHA256', (Get-QueueSha256Text -Text $Json))
    return $path
}

function Remove-QueueSettingsFile {
    <# Deletes the settings file this process published and clears the variables that name it. #>
    $path = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_CONFIG_JSON')
    foreach ($name in 'AGENT_QUEUE_CONFIG_JSON', 'AGENT_QUEUE_CONFIG_JSON_ROOT', 'AGENT_QUEUE_CONFIG_JSON_SHA256') { [Environment]::SetEnvironmentVariable($name, $null) }
    if ($path -and (Split-Path -Leaf $path) -cmatch '^settings-(\d+)-\d+\.json$' -and [int]$Matches[1] -eq $PID) {
        Remove-Item -LiteralPath $path -ErrorAction SilentlyContinue
    }
}

function Invoke-QueueAfkmodeConfig {
    <# Runs `afkmode config --json --section queue --project <root>` and returns its stdout. Fails closed:
       without the command, or when it reports an error, the queue does not start on guessed settings.
       Environment (optional) sets variables for that one run (the security guard reads a project layer alone). #>
    param([Parameter(Mandatory)][string]$ProjectRoot, [hashtable]$Environment = @{})
    $command = Get-Command -Name 'afkmode' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $command) {
        throw "The 'afkmode' command was not found on PATH. The queue reads its settings from 'afkmode config --json --section queue --project <root>'; install afkmode-core (uv tool install afkmode-core, or pip install) and try again."
    }
    $arguments = @('config', '--json', '--section', 'queue', '--project', $ProjectRoot)
    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $command.Source
    $info.Arguments = ($arguments | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::UTF8
    $info.StandardErrorEncoding = [Text.Encoding]::UTF8
    # Python writes its stdout in the console's code page unless told otherwise.
    $info.EnvironmentVariables['PYTHONUTF8'] = '1'
    $info.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'
    foreach ($name in @($Environment.Keys)) { $info.EnvironmentVariables[[string]$name] = [string]$Environment[$name] }
    $process = Start-QueueNativeWithoutInput -StartInfo $info
    try {
        $out = $process.StandardOutput.ReadToEndAsync()
        $err = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(60000)) { try { $process.Kill() } catch { }; throw "'afkmode config' did not finish within 60 seconds." }
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { throw "'afkmode config' failed with exit code $($process.ExitCode) for project ${ProjectRoot}: $($err.Result.Trim())" }
        return $out.Result
    }
    finally { $process.Dispose() }
}

# ---- Merging and checking the settings ----------------------------------------------------------

function Merge-QueueSettings {
    <# One merge rule for every layer, the one afkmode itself uses: mappings merge key by key, lists and
       scalars replace, and a null value (an empty YAML key) never overrides anything. Returns Base. #>
    param([Parameter(Mandatory)][hashtable]$Base, [Parameter(Mandatory)][hashtable]$Over)
    foreach ($key in @($Over.Keys)) {
        $value = $Over[$key]
        if ($null -eq $value) { continue }
        if ($value -is [hashtable] -and $Base.ContainsKey($key) -and $Base[$key] -is [hashtable]) { $Base[$key] = Merge-QueueSettings -Base $Base[$key] -Over $value }
        else { $Base[$key] = $value }
    }
    return $Base
}

function Get-QueueSettingStrings {
    <# Every string leaf of a settings value with its dotted path and the name of the key it sits under. #>
    param([AllowNull()]$Value, [string]$Path, [string]$Leaf = '')
    if ($null -eq $Value) { return }
    if ($Value -is [string]) { [pscustomobject]@{ Path = $Path; Leaf = $Leaf; Text = $Value }; return }
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($key in @($Value.Keys)) { Get-QueueSettingStrings -Value $Value[$key] -Path "$Path.$key" -Leaf ([string]$key) }
        return
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $index = 0
        foreach ($item in $Value) { Get-QueueSettingStrings -Value $item -Path "$Path[$index]" -Leaf $Leaf; $index++ }
    }
}

function Get-QueueWeeklyUsageTarget {
    param([Parameter(Mandatory)][hashtable]$Entry, [string]$Label = 'queue.Accounts entry')
    if (-not $Entry.ContainsKey('WeeklyUsageTargetPercent')) { return 90.0 }
    $value = $Entry.WeeklyUsageTargetPercent
    $target = 0.0
    if (($value -isnot [ValueType] -and $value -isnot [string]) -or
        -not [double]::TryParse([string]$value, [Globalization.NumberStyles]::Float,
            [Globalization.CultureInfo]::InvariantCulture, [ref]$target) -or
        [double]::IsNaN($target) -or $target -lt 0 -or $target -gt 100) {
        throw "$Label.WeeklyUsageTargetPercent must be a number from 0 to 100."
    }
    return $target
}

function ConvertTo-QueuePingTime {
    <# queue.PingAt as HH:mm, or '' when it is not set. Unquoted YAML reads 10:30 as the number 630 (base 60). #>
    param([AllowNull()]$Value)
    $text = ([string]$Value).Trim()
    if (-not $text) { return '' }
    if ($text -match '^\d{3,4}$' -and [int]$text -lt 1440) { $text = '{0:00}:{1:00}' -f [Math]::Floor([int]$text / 60), ([int]$text % 60) }
    if ($text -notmatch '^([01]?[0-9]|2[0-3]):[0-5][0-9]$') { throw "queue.PingAt must be a local time such as '05:00' (24-hour, in quotes), not '$text'." }
    return $text.PadLeft(5, '0')
}

function Test-QueueSettings {
    <# What the engine refuses before anything is claimed, however the layers got there:
       - a control character in a string (a double-quoted YAML string turns "\f", "\t", "\n", "\r", "\b" of a
         Windows path or a regular expression into one; only the free-text keys may hold line breaks and tabs),
       - an absolute path under the project root where a path relative to the checkout is meant: a gate or a
         tooling path must resolve in each task's own worktree, not in the main checkout,
       - an unknown key under a mapping whose keys are all known (a warning). #>
    param([Parameter(Mandatory)][hashtable]$Section, [Parameter(Mandatory)][string]$ProjectRoot)
    if ($Section.ContainsKey('Accounts')) {
        $accounts = @($Section.Accounts)
        for ($index = 0; $index -lt $accounts.Count; $index++) {
            $entry = $accounts[$index]
            if ($entry -isnot [hashtable]) { continue }
            $label = "queue.Accounts[$index]"
            if ($entry.ContainsKey('Weight')) {
                Write-Warning "$label uses obsolete Weight, which has no effect on this engine. Remove Weight from the account settings and use WeeklyUsageTargetPercent (90 by default, for example 75 for a shared subscription)."
            }
            $null = Get-QueueWeeklyUsageTarget -Entry $entry -Label $label
        }
    }
    if ($Section.ContainsKey('WorktreesRoot') -and -not [string]::IsNullOrWhiteSpace([string]$Section['WorktreesRoot'])) {
        $text = [Environment]::ExpandEnvironmentVariables([string]$Section['WorktreesRoot'])
        if ($text -notmatch '^([A-Za-z]:[\\/]|\\\\)') { throw "queue.WorktreesRoot must be an absolute folder (a drive letter and a path), not '$text'." }
    }
    if ($Section.ContainsKey('PingAt')) { $null = ConvertTo-QueuePingTime $Section['PingAt'] }
    if ($Section.ContainsKey('EvidenceUpload') -and [string]$Section['EvidenceUpload'] -cnotin @('', 'auto', 'none', 'release', 'issue-attach')) {
        throw "queue.EvidenceUpload must be auto, none, release or issue-attach, not '$($Section['EvidenceUpload'])'."
    }
    if ($Section.ContainsKey('Cloud') -and $Section['Cloud'] -is [hashtable]) {
        $cloud = $Section['Cloud']
        if ($cloud.ContainsKey('Execution') -and $cloud['Execution'] -is [hashtable]) {
            foreach ($provider in @($cloud['Execution'].Keys)) {
                if ([string]$cloud['Execution'][$provider] -cnotin @('local', 'cloud')) { throw "queue.Cloud.Execution.$provider must be local or cloud, not '$($cloud['Execution'][$provider])'." }
                if ([string]$cloud['Execution'][$provider] -eq 'cloud' -and $provider -cnotin @('claude', 'codex')) { Write-Warning "queue.Cloud.Execution.$provider has no effect: only claude and codex have cloud sessions the queue can start, so its tasks run locally." }
            }
        }
        foreach ($name in 'StartMinutes', 'CheckpointMinutes', 'SilentMinutes') {
            $number = 0.0
            if ($cloud.ContainsKey($name) -and (-not [double]::TryParse([string]$cloud[$name], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -or $number -lt 1)) {
                throw "queue.Cloud.$name must be a number of minutes, 1 or more, not '$($cloud[$name])'."
            }
        }
    }
    $freeText = @('RepairScope', 'PreflightHint', 'Notes')
    foreach ($item in @(Get-QueueSettingStrings -Value $Section -Path 'queue')) {
        $pattern = if ($freeText -contains $item.Leaf) { '[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]' } else { '[\x00-\x1f\x7f]' }
        if ($item.Text -match $pattern) {
            throw ("{0} contains a control character. A double-quoted YAML string turns \f, \t, \n, \r and \b into one: write Windows paths and regular expressions in single quotes (or use forward slashes)." -f $item.Path)
        }
    }
    $root = (Get-QueueRootKey -Root $ProjectRoot) + '\'
    $pathValues = New-Object System.Collections.Generic.List[object]
    foreach ($gate in @($(if ($Section.ContainsKey('Gates')) { $Section['Gates'] }))) {
        if ($gate -isnot [hashtable]) { continue }
        foreach ($field in 'Command', 'Arguments') {
            if ($gate.ContainsKey($field)) { foreach ($v in @($gate[$field])) { $pathValues.Add(@("Gates.$($gate['Name']).$field", $v)) } }
        }
    }
    if ($Section.ContainsKey('AgyVerbs') -and $Section['AgyVerbs'] -is [hashtable]) {
        foreach ($verb in @($Section['AgyVerbs'].Keys)) {
            $entry = $Section['AgyVerbs'][$verb]
            if ($entry -is [hashtable] -and $entry.ContainsKey('Tooling')) { foreach ($v in @($entry['Tooling'])) { $pathValues.Add(@("AgyVerbs.$verb.Tooling", $v)) } }
        }
    }
    if ($Section.ContainsKey('Project') -and $Section['Project'] -is [hashtable] -and $Section['Project'].ContainsKey('PromptFile')) { $pathValues.Add(@('Project.PromptFile', $Section['Project']['PromptFile'])) }
    foreach ($pair in $pathValues) {
        $text = $pair[1]
        if ($text -isnot [string] -or [string]::IsNullOrWhiteSpace($text) -or -not [IO.Path]::IsPathRooted($text)) { continue }
        if (($text.Replace('/', '\').ToLowerInvariant() + '\').StartsWith($root)) {
            throw ("queue.{0} is the absolute path {1}, inside the project. Write it relative to the project root without a leading ./ (for example tools/check.py): a task runs it from its own worktree, not from the main checkout." -f $pair[0], $text)
        }
    }
    # A project check (Kind: check) is a gate whose command the engine builds (AgentQueue.Checks.ps1).
    $checkKnown = @('Name', 'Kind', 'Command', 'TimeoutMinutes', 'SnapshotTimeoutSeconds', 'MaxAttempts', 'Requires', 'ProtectedPaths', 'AlwaysRun')
    $allGates = @($(if ($Section.ContainsKey('Gates')) { $Section['Gates'] }))
    $checkGateCount = 0
    foreach ($gate in $allGates) {
        if ($gate -isnot [hashtable] -or -not $gate.ContainsKey('Kind')) { continue }
        $checkGateCount++
        $label = "queue.Gates.$($gate['Name'])"
        if ([string]$gate['Kind'] -cne 'check') { throw "$label.Kind must be 'check' (a project check run by afkmode) or left out, not '$($gate['Kind'])'." }
        if ([string]::IsNullOrWhiteSpace([string]$gate['Name'])) { throw 'A Kind: check gate needs a Name.' }
        if ($checkGateCount -gt 1) { throw "queue.Gates has more than one Kind: check gate. One project check judges a task (its baseline is taken once); put every check in the project's afkmode configuration." }
        if ($gate.ContainsKey('Arguments') -and @($gate['Arguments']).Count -gt 0) { throw "$label takes no Arguments: the engine builds the check command (afkmode check run with the task's baseline)." }
        foreach ($refused in 'Scope', 'AbortPattern') {
            if ($gate.ContainsKey($refused)) { throw "$label.$refused does not apply to a Kind: check gate: a project check judges every publishable completion, and its result is not read with a pattern." }
        }
        if ($gate.ContainsKey('Command') -and -not [string]::IsNullOrWhiteSpace([string]$gate['Command'])) {
            $command = [string]$gate['Command']
            if ([IO.Path]::GetFileName($command) -notmatch '^afkmode(\.exe|\.ps1)?$') {
                throw "$label.Command must be afkmode (a name on PATH, or an absolute path to afkmode.exe or afkmode.ps1), or left out: a project check runs the afkmode check runner."
            }
            if (-not [IO.Path]::IsPathRooted($command) -and $command -match '[\\/]') {
                throw "$label.Command '$command' is a relative path, which would resolve inside the task's tree. Use a name on PATH or an absolute path."
            }
        }
        foreach ($numeric in @(@('TimeoutMinutes', $false), @('SnapshotTimeoutSeconds', $false), @('MaxAttempts', $true))) {
            if (-not $gate.ContainsKey($numeric[0]) -or $null -eq $gate[$numeric[0]] -or "$($gate[$numeric[0]])" -eq '') { continue }
            $number = 0.0
            if (-not [double]::TryParse([string]$gate[$numeric[0]], [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -or $number -lt 0 -or ($number -eq 0 -and -not $numeric[1])) {
                throw "$label.$($numeric[0]) must be a $(if ($numeric[1]) { 'number of 0 or more' } else { 'positive number' }), not '$($gate[$numeric[0]])'."
            }
        }
        if ($gate.ContainsKey('ProtectedPaths')) {
            foreach ($protected in @($gate['ProtectedPaths'])) {
                $text = ([string]$protected).Trim()
                if (-not $text -or [IO.Path]::IsPathRooted($text) -or $text -match '^[A-Za-z]:' -or @($text -split '[\\/]') -contains '..') {
                    throw "$label.ProtectedPaths entry '$protected' must be a path or glob relative to the project root, without '..'."
                }
            }
        }
        if ($gate.ContainsKey('Requires')) {
            foreach ($required in @($gate['Requires'])) {
                $match = @($allGates | Where-Object { $_ -is [hashtable] -and [string]$_['Name'] -ceq [string]$required })
                if ($match.Count -eq 0) { throw "$label.Requires names '$required', which is not a gate in queue.Gates." }
                if ($match[0].ContainsKey('Kind')) { throw "$label.Requires names '$required', which is a project check itself; require a build or import gate." }
            }
        }
        foreach ($key in @($gate.Keys)) { if ($checkKnown -cnotcontains [string]$key) { Write-Warning "Unknown key $label.$key (the engine ignores it for a Kind: check gate)." } }
    }
    if ($Section.ContainsKey('Repair') -and $Section['Repair'] -is [hashtable] -and $Section['Repair'].ContainsKey('EngineIssueDetail') -and @('structured', 'full') -cnotcontains [string]$Section['Repair']['EngineIssueDetail']) {
        throw "queue.Repair.EngineIssueDetail must be 'structured' (the default) or 'full', not '$($Section['Repair']['EngineIssueDetail'])'."
    }
    if ($Section.ContainsKey('Repair') -and $Section['Repair'] -is [hashtable] -and $Section['Repair'].ContainsKey('AllowedPaths')) {
        foreach ($entry in @($Section['Repair']['AllowedPaths'])) {
            $text = ([string]$entry).Trim()
            if (-not $text -or [IO.Path]::IsPathRooted($text) -or $text -match '^[A-Za-z]:' -or @($text -split '[\\/]') -contains '..') {
                throw "queue.Repair.AllowedPaths entry '$entry' must be a path relative to the project root, without '..'."
            }
        }
    }
    $defaults = Import-PowerShellDataFile -LiteralPath (Join-Path $script:QueueConfigDir 'queue.defaults.psd1')
    foreach ($name in 'Dashboard', 'Cloud', 'BrowserBroker', 'Repair', 'GeminiReview', 'Judgment', 'FindingMatch', 'Resets', 'Engine', 'HeadroomFloor', 'InFlightCost', 'Patterns') {
        if ($Section.ContainsKey($name) -and $Section[$name] -is [hashtable] -and $defaults[$name] -is [hashtable]) {
            foreach ($key in @($Section[$name].Keys)) {
                if (-not $defaults[$name].ContainsKey($key)) { Write-Warning "Unknown queue setting $name.$key (the engine ignores it; check the spelling against queue.defaults.psd1)." }
            }
        }
    }
}

function Get-QueueResolvedSection {
    <# The resolved `queue` section for one project root (hashtable; empty when nothing configures it).
       A launcher's settings file wins, but only for the root it was written for; otherwise afkmode is asked
       once per process and root, validated, and kept in memory. Nothing is written to disk. #>
    param([Parameter(Mandatory)][string]$ProjectRoot, [switch]$Refresh)
    $key = Get-QueueRootKey -Root $ProjectRoot
    if (-not $Refresh) {
        $file = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_CONFIG_JSON')
        $fileRoot = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_CONFIG_JSON_ROOT')
        if (-not [string]::IsNullOrWhiteSpace($file) -and -not [string]::IsNullOrWhiteSpace($fileRoot) -and (Get-QueueRootKey -Root $fileRoot) -eq $key) { return (Read-QueueConfigJson -Path $file) }
        if ($script:QueueResolvedSections.ContainsKey($key)) { return $script:QueueResolvedSections[$key] }
    }
    $json = Invoke-QueueAfkmodeConfig -ProjectRoot $ProjectRoot
    $section = ConvertFrom-QueueConfigJson -Text $json -Source "The output of 'afkmode config' for $ProjectRoot"
    Test-QueueSettings -Section $section -ProjectRoot $ProjectRoot
    $script:QueueResolvedSections[$key] = $section
    $script:QueueResolvedJson = $json
    return $section
}

function Start-QueueSettingsSession {
    <# For a launcher (and the self-tests' supervisor): resolves the settings afresh, validates them, writes this
       run's settings file and exports it. Returns the section. #>
    param([Parameter(Mandatory)][string]$ProjectRoot)
    $section = Get-QueueResolvedSection -ProjectRoot $ProjectRoot -Refresh
    $null = Publish-QueueSettingsFile -ProjectRoot $ProjectRoot -Json $script:QueueResolvedJson
    return $section
}

function Get-QueueDefaultSharedState {
    <# The machine-wide account state folder: queue.SharedState when set, else %LOCALAPPDATA%\AgentQueue.
       (The folder keeps its name so state written by earlier engines carries over.) #>
    param([AllowNull()]$Section = $null)
    if ($Section -is [System.Collections.IDictionary] -and $Section.Contains('SharedState') -and -not [string]::IsNullOrWhiteSpace([string]$Section['SharedState'])) {
        return [Environment]::ExpandEnvironmentVariables([string]$Section['SharedState'])
    }
    $base = [Environment]::GetEnvironmentVariable('LOCALAPPDATA')
    if ([string]::IsNullOrWhiteSpace($base)) { $base = Join-Path ([Environment]::GetFolderPath('UserProfile')) 'AppData\Local' }
    return (Join-Path $base 'AgentQueue')
}

function Get-QueueDashboardSettings {
    <# queue.Dashboard over its defaults (queue.defaults.psd1): Port 8765, AutoStart true, OpenOnStart true, TraceTabs false. #>
    param([AllowNull()]$Section = $null)
    $settings = @{ Port = 8765; AutoStart = $true; OpenOnStart = $true; TraceTabs = $false }
    if ($Section -is [System.Collections.IDictionary] -and $Section.Contains('Dashboard') -and $Section['Dashboard'] -is [System.Collections.IDictionary]) {
        foreach ($key in @($settings.Keys)) {
            if ($Section['Dashboard'].Contains($key) -and $null -ne $Section['Dashboard'][$key]) { $settings[$key] = $Section['Dashboard'][$key] }
        }
    }
    # A bad dashboard setting must never prevent a watcher from starting or enable focus-stealing tabs.
    $port = 0
    if (-not [int]::TryParse([string]$settings.Port, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
        Write-Warning 'Invalid Dashboard.Port. Automatic dashboard startup is disabled.'
        $settings.AutoStart = $false
        $port = 8765
    }
    return @{ Port = $port; AutoStart = ([string]$settings.AutoStart -eq 'true'); OpenOnStart = ([string]$settings.OpenOnStart -eq 'true')
        TraceTabs = ([string]$settings.TraceTabs -eq 'true') }
}

function Invoke-QueueSettingsGit {
    <# One git command with its stdout and stderr kept apart (a warning on stderr is never a file name) and a deadline.
       Returns Code (-1 when it timed out or did not start), Out and Err as line arrays. #>
    param([Parameter(Mandatory)][string]$ProjectRoot, [Parameter(Mandatory)][string[]]$Arguments, [int]$Seconds = 60, [hashtable]$Environment = @{})
    $psi = New-Object Diagnostics.ProcessStartInfo 'git', ((@('-C', $ProjectRoot) + @($Arguments) | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' ')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables['GIT_LITERAL_PATHSPECS'] = '1'   # a file name such as docs/[x].md is a name, never a pattern
    foreach ($name in $Environment.Keys) { $psi.EnvironmentVariables[$name] = [string]$Environment[$name] }
    try { $process = [Diagnostics.Process]::Start($psi) }
    catch { return [pscustomobject]@{ Code = -1; Out = @(); Err = @([string]$_.Exception.Message) } }
    $out = $process.StandardOutput.ReadToEndAsync(); $err = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($Seconds * 1000)) {
        # Kill() ends only the git.exe launcher; the real git and its transport (ssh, git-remote-https) are its children.
        try { $null = & (Join-Path $env:SystemRoot 'System32\taskkill.exe') /PID $process.Id /T /F 2>&1 } catch { }
        try { $process.Kill() } catch { }
        try { $null = $process.WaitForExit(5000) } catch { }
        $process.Dispose()
        return [pscustomobject]@{ Code = -1; Out = @(); Err = @("timed out after $Seconds s") }
    }
    $process.WaitForExit()
    $split = { param([string]$Text) @($Text -split "\r?\n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) }
    $result = [pscustomobject]@{ Code = $process.ExitCode; Out = @(& $split $out.Result); Err = @(& $split $err.Result) }
    $process.Dispose()
    return $result
}

function Assert-QueueProjectSettingsCurrent {
    <# Before a watcher starts: the project's own settings (<root>\.afkmode, its host hooks file and Project.PromptFile
       when set) must match the remote default branch. The engine reads them from this checkout, so a checkout that is
       behind (or carries uncommitted edits there) would run on settings the project no longer has, for example without
       a newer gate. Fetches the branch (bounded, never prompting; a failed fetch, such as offline, only warns), then
       lists the files that differ from origin/<branch> in the working tree, plus new files not ignored. Throws naming
       them; with -Allow it warns instead. A folder that is not itself the top of a git checkout is skipped with a
       warning. Returns nothing. #>
    param([Parameter(Mandatory)][string]$ProjectRoot, [string]$Branch = '', [string[]]$ExtraPaths = @(), [switch]$Allow, $FetchContext = $null)
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Write-Warning 'git is not on PATH: the project settings were not compared with the remote.'; return }
    $run = { param([string[]]$A, [int]$Seconds = 60, [hashtable]$Environment = @{}) Invoke-QueueSettingsGit -ProjectRoot $ProjectRoot -Arguments $A -Seconds $Seconds -Environment $Environment }
    # The top of a checkout, however the path is spelled (a junction included): git prints no prefix there.
    $prefix = & $run @('rev-parse', '--show-prefix')
    $same = ($prefix.Code -eq 0 -and @($prefix.Out | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count -eq 0)
    if (-not $same) { Write-Warning "$ProjectRoot is not the top of a git checkout: its settings were not compared with a remote."; return }
    if ([string]::IsNullOrWhiteSpace($Branch)) {
        $current = & $run @('symbolic-ref', '--short', '-q', 'HEAD')
        if ($current.Code -eq 0 -and $current.Out.Count -gt 0) { $Branch = $current.Out[0].Trim() }
    }
    if ([string]::IsNullOrWhiteSpace($Branch)) { Write-Warning 'No default branch is known: the project settings were not compared with the remote.'; return }
    $remoteRef = "refs/remotes/origin/$Branch"
    $fetch = Invoke-QueueStartupFetch -ProjectRoot $ProjectRoot -Branch $Branch -Context $FetchContext
    if ($fetch.Code -ne 0) { Write-Warning "Could not fetch origin/${Branch} ($(($fetch.Err -join ' ').Trim())); comparing the project settings with the last fetched copy, which may itself be stale." }
    if ((& $run @('rev-parse', '--verify', '-q', "$remoteRef^{commit}")).Code -ne 0) { Write-Warning "origin/${Branch} is not known here: the project settings were not compared with the remote."; return }
    $paths = @('.afkmode', 'tools/queue/queue.hooks.ps1')
    foreach ($extra in @($ExtraPaths)) {
        $path = ([string]$extra).Trim() -replace '\\', '/'
        if ($path -and -not [IO.Path]::IsPathRooted($path) -and $path -notmatch '(^|/)\.\.(/|$)') { $paths += $path }
    }
    $changed = & $run (@('diff', '--name-only', $remoteRef, '--') + $paths)
    if ($changed.Code -ne 0) { Write-Warning "Could not compare the project settings with origin/${Branch}: $(($changed.Err -join ' ').Trim())"; return }
    $added = & $run (@('ls-files', '--others', '--exclude-standard', '--') + $paths)
    $files = @(@($changed.Out) + @(if ($added.Code -eq 0) { $added.Out } else { @() }) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique)
    if ($files.Count -eq 0) { return }
    $list = ($files | ForEach-Object { "  $_" }) -join [Environment]::NewLine
    if ($Allow) {
        Write-Warning ("Starting with project settings that differ from origin/${Branch} (-AllowStaleSettings):{0}{1}" -f [Environment]::NewLine, $list)
        return
    }
    throw ("The project settings in this checkout differ from origin/${Branch}; a watcher started now would not run on the project's current settings. Differing files:{0}{1}{0}" -f [Environment]::NewLine, $list) +
        "Fast-forward this checkout (git pull --ff-only) or commit and push the settings change, then start again. To start anyway, add /allow-stale-settings."
}

function Invoke-QueueStartupFetch {
    param([string]$ProjectRoot, [string]$Branch, $Context, [switch]$Engine)
    $run = { param([string[]]$A) Invoke-QueueSettingsGit -ProjectRoot $ProjectRoot -Arguments $A }
    # The fetch never waits for a credential prompt or a dead network.
    $fetchEnvironment = @{ GIT_TERMINAL_PROMPT = '0'; GCM_INTERACTIVE = 'never' }
    # Only where the user chose no ssh command of their own (GIT_SSH_COMMAND, GIT_SSH, core.sshCommand).
    $sshConfigured = $false
    foreach ($variable in 'GIT_SSH_COMMAND', 'GIT_SSH') { if (-not [string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($variable))) { $sshConfigured = $true } }
    if (-not $sshConfigured -and (& $run @('config', '--get', 'core.sshCommand')).Out.Count -gt 0) { $sshConfigured = $true }
    if (-not $sshConfigured) { $fetchEnvironment['GIT_SSH_COMMAND'] = 'ssh -o BatchMode=yes -o ConnectTimeout=15' }
    $url = ((& $run @('remote','get-url','origin')).Out -join '')
    $user = ''
    if ($Context -and $url -match '^https?://') {
        if ($url -notmatch '^https://(?:[a-z0-9_-]+@)?github\.com/(?<slug>[a-z0-9_.-]+/[a-z0-9_.-]+?)(?:\.git)?/?$') {
            throw 'Startup fetch requires a github.com HTTPS origin without embedded credentials.'
        }
        $slug = $Matches.slug
        $bound = if ($Engine) { $Context.EngineRepository } else { $Context.Repository }
        if ($bound -and $bound -ine $slug) { throw "Refusing startup fetch of $slug (expected $bound)." }
        if (-not $Context.Auth -and -not $Context.Failure) {
            try {
                $Context.User = Initialize-QueueGitHubAuth -Config $Context.Config -GitHubUser $Context.User
                # Keep only in memory, scoped to fetch children. Never run hooks or engine checks under this login.
                $Context.Auth = @{}
                foreach ($key in $script:QueueGitHubPrevious.Keys) { $Context.Auth[$key] = [Environment]::GetEnvironmentVariable($key) }
            }
            catch { $Context.Auth = $null; $Context.Failure = $_.Exception.Message }
            finally { Restore-QueueGitHubAuth }
        }
        if ($Context.Failure) { return @{ Code = 1; Err = $Context.Failure } }
        $user = $Context.User
        $fetchEnvironment = $Context.Auth
    }
    elseif ($Context -and (Get-QueueRemoteKind $url) -eq 'ssh') {
        $script:QueueGitHubPrevious = @{}
        try {
            $user = Get-QueueGitHubUser $Context.Config $Context.User
            Invoke-QueueWithoutGitHubCredential { Assert-QueueSshIdentity $ProjectRoot $url $user }
        }
        finally { Restore-QueueGitHubAuth }
    }
    $arguments = @('-c','http.lowSpeedLimit=1000','-c','http.lowSpeedTime=20','-c','http.followRedirects=false',
        '-c','http.extraHeader=','-c','core.hooksPath=NUL','fetch','-q','--no-tags','--no-recurse-submodules','origin',
        "+refs/heads/${Branch}:refs/remotes/origin/$Branch")
    $result = Invoke-QueueSettingsGit $ProjectRoot $arguments 40 $fetchEnvironment
    if ($user -and $result.Code -ne 0) {
        $why = if (($result.Err -join ' ') -match 'authenticat|denied|password|401|403|repository not found') {
            "access denied for $user. Check origin, repository permissions and /github-user"
        } else { "fetch failed as $user. Check network connectivity and origin" }
        return @{ Code = $result.Code; Err = $why }
    }
    return $result
}
