Set-StrictMode -Version Latest

# ---- Map proof: the host's supervised regeneration of a proved-map artifact (host-artifact hook, engine API 1) ----
# Test fixture: a generic copy of the hook a project with a host artifact supplies.
# A worker never waits for tools/record_levels.py. When a change can move a shipped map's
# proof (generation code, proof-relevant simulation, parameters, seeds or semantic data),
# the host runs the recorder on the exact candidate after the worker completes and after its gates:
# a fresh import, then the recorder under its own timeout, job object and run marker, at most
# MapProof.Concurrency at a time on this machine, with its log and per-map report kept in the task
# root. Its time is a host phase ('map-proof'), never the worker's budget. The artifact it writes is
# staged and committed with the code. At publication, an integrated candidate whose proof inputs
# differ from the ones the artifact was generated for is regenerated and committed before the
# publication gates (README, "Map proof").
#
# Pass criteria are the recorder's report, not its exit code alone: every expected map (from the seed
# catalog) proved, the file written, and the host's own read of the file holding exactly the expected
# maps. Any other outcome restores the previous artifact and publishes nothing.
#
# Identical validated inputs are never proved twice: map-proofs.json in the host state maps the hash
# of every proof input (the tree entries under InputPaths, which covers generation and simulation
# code that the project's own inputs hash leaves out, the recorder definition and the engine binary) to
# the artifact the recorder produced for them and the artifact it started from. A candidate already
# holding that artifact is current; one holding the starting artifact gets the stored result.

$script:QueueHostArtifactDefaults = [ordered]@{
    Enabled              = $true
    TimeoutMinutes       = 30
    ImportTimeoutMinutes = 10
    Concurrency          = 1
    Artifact             = 'data/levels/levels.json'
    InputPaths           = @('src/sim/', 'tools/record_levels.py', 'data/params/', 'data/levels/', 'project.toml')
    Command              = 'tools\engine.ps1'
    ImportArguments      = @('--headless', '--audio-driver', 'Dummy', '--editor', '--import')
    Arguments            = @('--headless', '--audio-driver', 'Dummy', '--path', '.', '--script', 'res://tools/record_levels.py')
    # The recorder's report path is appended after '--' in this form.
    ReportArgument       = '--report={0}'
}
$script:QueueHostArtifactMaxRecords = 200

function Get-QueueHostArtifactSettings {
    <# MapProof from the config over the defaults above. #>
    param($Config)
    $settings = [ordered]@{}
    foreach ($k in $script:QueueHostArtifactDefaults.Keys) { $settings[$k] = $script:QueueHostArtifactDefaults[$k] }
    $own = $null
    if ($Config -is [System.Collections.IDictionary] -and $Config.Contains('MapProof')) { $own = $Config['MapProof'] }
    if ($own -is [System.Collections.IDictionary]) { foreach ($k in $own.Keys) { $settings[[string]$k] = $own[$k] } }
    return [pscustomobject]$settings
}

function Get-QueueHostArtifactRequest {
    <# 'required' when the issue's metadata says `map_proof: required`, or the worker's result reports
       `map proof: required` (or `unsure`) as a validation_run or passed_checks entry; else ''. An
       explicit request makes an ambiguous change regenerate; nothing can switch the phase off for a
       change whose paths need it. #>
    param([string]$Body = '', $Result = $null)
    if ((Get-MetadataValue -Body $Body -Name 'map_proof') -match '^(?i)required$') { return 'required' }
    if ($null -ne $Result) {
        foreach ($name in 'validation_run', 'passed_checks') {
            $property = $Result.PSObject.Properties[$name]
            if ($null -eq $property) { continue }
            foreach ($line in @($property.Value)) { if ([string]$line -match '^\s*map proof:\s*(required|unsure)\b') { return 'required' } }
        }
    }
    return ''
}

function Test-QueueHostArtifactNeeded {
    <# Whether this change needs the map proof, and why. ChangedPaths $null = unknown: needed.
       A change whose every path is outside InputPaths (UI, views, copy, docs, queue tooling) skips it,
       unless Request is 'required'. #>
    param([Parameter(Mandatory)]$Config, [AllowNull()][string[]]$ChangedPaths, [string]$Request = '')
    $s = Get-QueueHostArtifactSettings -Config $Config
    if (-not [bool]$s.Enabled) { return [pscustomobject]@{ Needed = $false; Reason = 'map proof disabled in the queue config'; Paths = @() } }
    if ($Request -eq 'required') { return [pscustomobject]@{ Needed = $true; Reason = 'explicitly requested (map_proof: required)'; Paths = @() } }
    if ($null -eq $ChangedPaths) { return [pscustomobject]@{ Needed = $true; Reason = 'the changed paths could not be listed'; Paths = @() } }
    $inputs = @(@($s.InputPaths) + @([string]$s.Artifact))
    $hits = @($ChangedPaths | Where-Object { $_ -and (Test-QueuePathUnder -Path $_ -Prefixes $inputs) })
    if ($hits.Count -eq 0) { return [pscustomobject]@{ Needed = $false; Reason = 'no proof input changed (UI, copy, docs or tooling only)'; Paths = @() } }
    $shown = @($hits | Select-Object -First 4) -join ', '
    if ($hits.Count -gt 4) { $shown += (' and {0} more' -f ($hits.Count - 4)) }
    return [pscustomobject]@{ Needed = $true; Reason = "proof inputs changed: $shown"; Paths = $hits }
}

function Get-QueueHostArtifactInputKey {
    <# The hash of everything the recorder's result depends on except the artifact itself: the
       recorder definition, the engine binary it resolves to, and the tree entries (path and blob)
       under InputPaths in Tree. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)]$Config, [Parameter(Mandatory)][string]$Tree)
    $s = Get-QueueHostArtifactSettings -Config $Config
    $definition = Get-QueueGateDefinitionKey -RepoRoot $RepoRoot -Gate @{ Name = 'Map proof'; Command = [string]$s.Command
        Arguments = @(@($s.Arguments) + @($s.ImportArguments)); TimeoutMinutes = 0 }
    $entries = @(Get-QueueGitPathList -RepoRoot $RepoRoot -Arguments @('ls-tree', '-r', '-z', '--full-tree', $Tree))
    $kept = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $entries) {
        $tab = $entry.IndexOf("`t")
        if ($tab -lt 0) { continue }
        $path = $entry.Substring($tab + 1)
        if (-not (Test-QueuePathUnder -Path $path -Prefixes @($s.InputPaths))) { continue }
        if (Test-QueuePathUnder -Path $path -Prefixes @([string]$s.Artifact)) { continue }
        $kept.Add($entry)
    }
    return (Get-QueueSha256Text -Text ("map-proof-v1`n" + $definition + "`n" + ($kept.ToArray() -join "`n")))
}

function Get-QueueHostArtifactStatePath { param([Parameter(Mandatory)][string]$StateRoot) Join-Path $StateRoot 'map-proofs.json' }

function Get-QueueFileSha256 {
    <# The SHA-256 of a file's bytes, or '' when it does not exist. #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return (-join ($sha.ComputeHash([IO.File]::ReadAllBytes($Path)) | ForEach-Object { $_.ToString('x2') })) }
    finally { $sha.Dispose() }
}

function Get-QueueHostArtifactRecord {
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Key)
    $all = $null
    try { $all = Read-QueueJson -Path (Get-QueueHostArtifactStatePath -StateRoot $StateRoot) } catch { $all = $null }
    if ($null -eq $all -or $all.PSObject.Properties.Name -notcontains $Key) { return $null }
    return $all.$Key
}

function Add-QueueHostArtifactRecord {
    <# Stores the produced artifact under its hash and records Key -> {before, after}. #>
    param([Parameter(Mandatory)][string]$StateRoot, [Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][string]$ArtifactPath,
        [Parameter(Mandatory)][hashtable]$Entry)
    $store = Join-Path $StateRoot 'map-proofs'
    $null = New-Item -ItemType Directory -Force -Path $store
    $copy = Join-Path $store ([string]$Entry.after + '.json')
    if (-not (Test-Path -LiteralPath $copy -PathType Leaf)) {
        $temp = "$copy.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp"
        Copy-Item -LiteralPath $ArtifactPath -Destination $temp
        Move-Item -LiteralPath $temp -Destination $copy -Force
    }
    $path = Get-QueueHostArtifactStatePath -StateRoot $StateRoot
    Invoke-QueueStateLocked -Name $path -Action {
        $all = [ordered]@{}
        $old = Read-QueueJson -Path $path
        if ($null -ne $old) { foreach ($p in $old.PSObject.Properties) { $all[$p.Name] = $p.Value } }
        $all.Remove($Key)
        $all[$Key] = $Entry
        while ($all.Count -gt $script:QueueHostArtifactMaxRecords) { $all.RemoveAt(0) }
        Write-QueueJson -Path $path -Value $all
    }
}

function Enter-QueueHostArtifactSlot {
    <# One of Limit host-wide named mutexes for recorder runs (separate from the gate slots, so a
       30-minute proof does not hold a gate slot). Returns the held mutex, or $null without a limit. #>
    param([int]$Limit = 1, [int]$TimeoutMinutes = 240, [string]$Note = '')
    if ($Limit -le 0) { return $null }
    $namespace = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_GATE_NAMESPACE')
    if ([string]::IsNullOrWhiteSpace($namespace)) { $namespace = 'AgentQueueHostGate' }
    $until = (Get-Date).AddMinutes($TimeoutMinutes)
    $announced = $false
    while ($true) {
        for ($i = 0; $i -lt $Limit; $i++) {
            $mutex = New-Object Threading.Mutex($false, "Local\$namespace-mapproof-$i")
            $held = $false
            try { $held = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
            if ($held) { return $mutex }
            $mutex.Dispose()
        }
        if (-not $announced) {
            Write-Host ("Waiting for a map-proof slot ({0} at a time on this machine){1}." -f $Limit, $(if ($Note) { ": $Note" } else { '' }))
            if (Get-Command Write-QueueStep -ErrorAction SilentlyContinue) { Write-QueueStep -Step 'waiting for a map-proof slot' -Detail ("{0} at a time{1}" -f $Limit, $(if ($Note) { "; $Note" } else { '' })) }
            $announced = $true
        }
        if ((Get-Date) -ge $until) { throw "No map-proof slot freed up within $TimeoutMinutes minutes." }
        Start-Sleep -Seconds 3
    }
}

function New-QueueHostArtifactOutcome {
    <# A gate-shaped outcome (New-QueueGateOutcome) plus the map-proof fields: Changed (the artifact
       differs from before the phase), Lines (one per map, for the report) and Report. Kind:
       current | reused | proved (passed); no-proof | missing-answers (a design or content verdict:
       class 'proof'); gate-timeout | missing | refused (machine: class 'infra'); failed |
       write-failed (the recorder crashed, printed no report or wrote an incomplete file). #>
    param([Parameter(Mandatory)][string]$Kind, [string]$Detail = '', [int]$Seconds = 0, [int]$ExitCode = -1,
        [bool]$Changed = $false, [string[]]$Lines = @(), $Report = $null)
    $gateKind = if ($Kind -in @('current', 'reused', 'proved')) { 'passed' } else { $Kind }
    $outcome = New-QueueGateOutcome -Name 'Map proof' -Kind $gateKind -Detail $Detail -Seconds $Seconds -ExitCode $ExitCode -Signature ("map-proof:$Kind")
    $outcome | Add-Member -NotePropertyName ProofKind -NotePropertyValue $Kind
    $outcome | Add-Member -NotePropertyName Changed -NotePropertyValue $Changed
    $outcome | Add-Member -NotePropertyName Lines -NotePropertyValue @($Lines)
    $outcome | Add-Member -NotePropertyName Report -NotePropertyValue $Report
    return $outcome
}

function Format-QueueHostArtifactLines {
    <# One line per map from the recorder's report, then the skipped hand-authored maps. #>
    param($Report)
    if ($null -eq $Report) { return @() }
    $lines = @()
    foreach ($m in @($Report.maps)) {
        if ($null -eq $m) { continue }
        $secs = [Math]::Round(([double]$m.ms) / 1000, 1)
        if ([string]$m.verdict -eq 'proved') {
            $lines += ('seed {0} {1} ({2}): proved at attempt {3}{4}, {5} s' -f $m.seed, $m.mode, $m.theme, $m.attempt, $(if ($m.kept_recorded) { ' (recorded attempt kept)' } else { '' }), $secs)
        }
        else {
            $lines += ('seed {0} {1} ({2}): {3} after {4} attempts, {5} s; {6}' -f $m.seed, $m.mode, $m.theme, $m.verdict, $m.attempts_tried, $secs, [string]$m.detail)
        }
    }
    foreach ($k in @($Report.skipped)) {
        if ($null -eq $k) { continue }
        $lines += ('seed {0} {1} ({2}): not recorded, hand-authored {3}; validate it separately when its proof assumptions change' -f $k.seed, $k.mode, $k.theme, $k.proto_map)
    }
    return $lines
}

function Test-QueueHostArtifactArtifact {
    <# The host's own check of a written artifact: JSON with a 'maps' object holding exactly the
       report's expected keys, each with an attempt and a plan. Returns '' or the problem. #>
    param([Parameter(Mandatory)][string]$Path, $Report)
    if ($null -eq $Report) { return 'no report' }
    $expected = @($Report.expected | ForEach-Object { [string]$_ })
    if ($expected.Count -eq 0) { return 'the report expects no maps (an empty seed catalog is not a proof)' }
    try { $data = [IO.File]::ReadAllText($Path) | ConvertFrom-Json } catch { return "the artifact is not readable JSON: $($_.Exception.Message)" }
    if ($null -eq $data -or $data.PSObject.Properties.Name -notcontains 'maps') { return 'the artifact has no maps object' }
    $keys = @($data.maps.PSObject.Properties.Name)
    $missing = @($expected | Where-Object { $keys -notcontains $_ })
    $extra = @($keys | Where-Object { $expected -notcontains $_ })
    if ($missing.Count -gt 0) { return ('the artifact lacks expected maps: {0}' -f ($missing -join ', ')) }
    if ($extra.Count -gt 0) { return ('the artifact holds maps the seed catalog does not expect: {0}' -f ($extra -join ', ')) }
    foreach ($k in $keys) {
        $entry = $data.maps.$k
        if ($null -eq $entry -or $entry.PSObject.Properties.Name -notcontains 'attempt' -or $entry.PSObject.Properties.Name -notcontains 'plan') { return "map $k has no attempt or plan" }
    }
    return ''
}

function Invoke-QueueHostArtifact {
    <# Regenerates the proved-map artifact on the checkout's exact content, or proves it current.
       Returns New-QueueHostArtifactOutcome. On any outcome that is not passed, the artifact is restored
       to its bytes from before the phase. Logs and the report go under LogDir. #>
    param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)]$Config, [string]$StateRoot = '',
        [Parameter(Mandatory)][string]$LogDir, [string]$RunId = '', [int]$IssueNumber = 0, [string]$ProcessLogPath = '', [string]$Label = '')
    $s = Get-QueueHostArtifactSettings -Config $Config
    $artifact = Join-Path $RepoRoot (([string]$s.Artifact).Replace('/', [IO.Path]::DirectorySeparatorChar))
    $null = New-Item -ItemType Directory -Force -Path $LogDir
    $key = ''
    try { $key = Get-QueueHostArtifactInputKey -RepoRoot $RepoRoot -Config $Config -Tree (Get-QueueContentTree -RepoRoot $RepoRoot) }
    catch { Write-Warning "Map proof inputs could not be hashed; the recorder runs: $($_.Exception.Message)" }
    $current = Get-QueueFileSha256 -Path $artifact
    $record = if ($key -and $StateRoot) { Get-QueueHostArtifactRecord -StateRoot $StateRoot -Key $key } else { $null }
    if ($null -ne $record) {
        if ([string]$record.after -eq $current -and $current) {
            Write-QueueStep -Step 'map proof current' -Detail ('the artifact is the one proved for these inputs at {0} (run {1})' -f $record.at, $record.run)
            return (New-QueueHostArtifactOutcome -Kind 'current' -Detail ('not rerun: this artifact was proved for identical inputs at {0} (run {1}, #{2}, {3}s)' -f $record.at, $record.run, $record.issue, $record.seconds) -Lines @($record.lines))
        }
        $stored = Join-Path (Join-Path $StateRoot 'map-proofs') ([string]$record.after + '.json')
        if ([string]$record.before -eq $current -and (Get-QueueFileSha256 -Path $stored) -eq [string]$record.after) {
            Copy-Item -LiteralPath $stored -Destination $artifact -Force
            Write-QueueStep -Step 'map proof reused' -Detail ('identical inputs proved at {0} (run {1})' -f $record.at, $record.run)
            return (New-QueueHostArtifactOutcome -Kind 'reused' -Changed $true -Detail ('not rerun: identical inputs and starting artifact were proved at {0} (run {1}, #{2}, {3}s); its artifact is applied' -f $record.at, $record.run, $record.issue, $record.seconds) -Lines @($record.lines))
        }
    }
    $before = if ($current) { [IO.File]::ReadAllBytes($artifact) } else { $null }
    $restore = {
        if ((Get-QueueFileSha256 -Path $artifact) -ne $current) {
            if ($null -ne $before) { [IO.File]::WriteAllBytes($artifact, $before) } else { Remove-Item -LiteralPath $artifact -Force -ErrorAction SilentlyContinue }
        }
        Remove-Item -LiteralPath "$artifact.tmp" -Force -ErrorAction SilentlyContinue
    }
    # A fresh import first: a worktree's import cache may predate the candidate.
    $import = Invoke-QueueGate -RepoRoot $RepoRoot -LogPath (Join-Path $LogDir 'map-proof-import') -RunId $RunId -ProcessLogPath $ProcessLogPath `
        -Label $(if ($Label) { "map proof, $Label" } else { 'map proof' }) -Gate @{ Name = 'Map proof import'; Command = [string]$s.Command
        Arguments = @($s.ImportArguments); TimeoutMinutes = [double]$s.ImportTimeoutMinutes }
    if (-not $import.Passed) {
        & $restore
        $kind = Get-QueueGateKind -Outcome $import
        if ($kind -notin @('gate-timeout', 'missing', 'refused')) { $kind = 'failed' }
        return (New-QueueHostArtifactOutcome -Kind $kind -Seconds $import.Seconds -ExitCode $import.ExitCode -Detail ("The import before the map proof did not pass.`n" + [string]$import.Detail))
    }
    $report = Join-Path $LogDir 'map-proof-report.json'
    Remove-Item -LiteralPath $report -Force -ErrorAction SilentlyContinue
    $arguments = @(@($s.Arguments) + @('--', ([string]$s.ReportArgument -f $report)))
    $slot = Enter-QueueHostArtifactSlot -Limit ([int]$s.Concurrency) -Note $(if ($Label) { $Label } else { $RepoRoot })
    try {
        $run = Invoke-QueueGate -RepoRoot $RepoRoot -LogPath (Join-Path $LogDir 'map-proof') -RunId $RunId -ProcessLogPath $ProcessLogPath -NoGateSlot `
            -Label $(if ($Label) { "map proof, $Label" } else { 'map proof' }) -Gate @{ Name = 'Map proof'; Command = [string]$s.Command
            Arguments = $arguments; TimeoutMinutes = [double]$s.TimeoutMinutes }
    }
    finally { Exit-QueueGateSlot -Mutex $slot }
    $data = $null
    if (Test-Path -LiteralPath $report -PathType Leaf) { try { $data = [IO.File]::ReadAllText($report) | ConvertFrom-Json } catch { $data = $null } }
    $lines = @(Format-QueueHostArtifactLines -Report $data)
    $summary = if ($null -ne $data) { "Recorder: $([string]$data.verdict), $([string]$data.detail)`n" + ($lines -join "`n") + "`n`n" } else { '' }
    $detail = $summary + [string]$run.Detail
    $kind = Get-QueueGateKind -Outcome $run
    if ($kind -in @('gate-timeout', 'missing', 'refused')) {
        & $restore
        $what = if ($kind -eq 'gate-timeout') { "The recorder did not finish within $($s.TimeoutMinutes) minutes (MapProof.TimeoutMinutes); it was stopped and the previous artifact kept. Its log shows the last map it started.`n" } else { '' }
        return (New-QueueHostArtifactOutcome -Kind $kind -Seconds $run.Seconds -ExitCode $run.ExitCode -Detail ($what + $detail) -Lines $lines -Report $data)
    }
    $verdict = if ($null -ne $data) { [string]$data.verdict } else { '' }
    if ($run.Passed -and $verdict -eq 'proved' -and [bool]$data.written) {
        $problem = Test-QueueHostArtifactArtifact -Path $artifact -Report $data
        if ($problem) {
            & $restore
            return (New-QueueHostArtifactOutcome -Kind 'failed' -Seconds $run.Seconds -ExitCode $run.ExitCode -Detail ("The recorder said proved, but the host's check of the artifact failed: $problem`n" + $detail) -Lines $lines -Report $data)
        }
        $after = Get-QueueFileSha256 -Path $artifact
        if ($key -and $StateRoot) {
            try {
                Add-QueueHostArtifactRecord -StateRoot $StateRoot -Key $key -ArtifactPath $artifact -Entry @{ before = $current; after = $after; at = (Get-Date).ToString('o')
                    run = $RunId; issue = $IssueNumber; seconds = [int]$run.Seconds; lines = @($lines) }
            }
            catch { Write-Warning "Could not record the map proof: $($_.Exception.Message)" }
        }
        return (New-QueueHostArtifactOutcome -Kind 'proved' -Seconds $run.Seconds -ExitCode 0 -Changed ($after -ne $current) -Detail $detail -Lines $lines -Report $data)
    }
    & $restore
    $proofKind = switch ($verdict) {
        'no_proof' { 'no-proof' }
        'missing_answers' { 'missing-answers' }
        'write_failed' { 'write-failed' }
        default { 'failed' }
    }
    if ($proofKind -eq 'failed' -and $run.Passed) { $detail = "The recorder exited 0 without a complete proof report; that is not a pass.`n" + $detail }
    elseif ($proofKind -eq 'failed') { $detail = "The recorder failed before reporting (a script error or crash); its log shows why.`n" + $detail }
    return (New-QueueHostArtifactOutcome -Kind $proofKind -Seconds $run.Seconds -ExitCode $run.ExitCode -Detail $detail -Lines $lines -Report $data)
}

function Get-QueueHostArtifactClass {
    <# 'proof' (a design or content verdict: the change does not prove, or a map needs answers
       the shipped cache lacks: an owner decision or a cache step, never a blind rerun or a fix
       round), 'infra' (timeout, missing or refused command) or 'source' (the recorder crashed or
       wrote an incomplete file: a fix round with its log). #>
    param([Parameter(Mandatory)]$Outcome)
    $kind = if ($null -ne $Outcome.PSObject.Properties['ProofKind']) { [string]$Outcome.ProofKind } else { Get-QueueGateKind -Outcome $Outcome }
    if ($kind -in @('no-proof', 'missing-answers')) { return 'proof' }
    if ($kind -in @('gate-timeout', 'missing', 'refused')) { return 'infra' }
    return 'source'
}

function Format-QueueHostArtifactDiagnosis {
    <# What a failed map proof means and what to do next. #>
    param([Parameter(Mandatory)]$Outcome)
    $kind = [string]$Outcome.ProofKind
    $lines = @("Map proof: $kind after $([int]$Outcome.Seconds)s ($(Get-QueueHostArtifactClass -Outcome $Outcome)). The previous levels.json is kept and nothing is published.")
    switch ($kind) {
        'no-proof' { $lines += 'A shipped map has no proof in its attempt budget under this change: a design or content outcome, not an implementation defect. The owner decides (parameters, content or the change itself); the queue never weakens the proof, removes a seed or reruns an identical search.' }
        'missing-answers' { $lines += 'A map is unproved and its search lacked cached answers. Refresh the cache on this candidate under the approved cost policy, commit it to the preserved candidate, then return the issue to agent:ready: the host proves the candidate again before publishing.' }
        'gate-timeout' { $lines += 'The recorder hit the host limit (MapProof.TimeoutMinutes). The candidate is preserved; raise the limit or rerun on a quiet machine. Not a source failure.' }
        'failed' { $lines += 'The recorder crashed or exited without a complete report. Run it once on the candidate and read the first error.' }
        'write-failed' { $lines += 'The recorder proved every map but could not write the artifact; the previous file is kept.' }
    }
    return ($lines -join "`n")
}
