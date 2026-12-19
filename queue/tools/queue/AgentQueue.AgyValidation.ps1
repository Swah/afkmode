Set-StrictMode -Version Latest

# Fixed validation verbs and worker-result reading for the Antigravity issue batch. The verbs are
# defined by the project (AgyVerbs in the queue settings), for example:
#   AgyVerbs = @{ import = @{ Tooling = @('tools/engine.ps1'); Gates = @(@{ Name = 'Asset import'; Command = 'tools\engine.ps1'
#       Arguments = @('--headless', '--editor', '--import'); TimeoutMinutes = 10 }) } }
# The permission profile grants these verbs without review, so each one runs only host-defined commands,
# takes no script, path or tool payload, and refuses to run when the worker changed a host tool it would
# execute (the paths in Tooling). A verb with GodotExportTemplates = '<version>' (and optionally
# TemplateFiles) first stages the owner's Godot export templates into the worktree's scratch.
# Game code still runs headless inside Godot, exactly as in the queue's own gates.

$script:AgyBuiltInCommands = @('init', 'status', 'next', 'claim', 'gate', 'publish', 'park', 'cleanup', 'summary')

function Get-AgyValidationVerbSettings {
    <# The configured verbs: name -> @{ Tooling; Gates; GodotExportTemplates; TemplateFiles }. Names are
       lower-case words that never shadow a batch command. #>
    param([AllowNull()]$Config)
    $verbs = @{}
    if ($Config -is [System.Collections.IDictionary] -and $Config.Contains('AgyVerbs') -and $Config['AgyVerbs'] -is [System.Collections.IDictionary]) {
        foreach ($name in @($Config['AgyVerbs'].Keys)) {
            if ([string]$name -cnotmatch '^[a-z][a-z0-9-]*$' -or $script:AgyBuiltInCommands -contains [string]$name) { throw "Invalid AgyVerbs name: $name" }
            $verbs[[string]$name] = $Config['AgyVerbs'][$name]
        }
    }
    return $verbs
}

function Get-AgyValidationVerbNames {
    param([AllowNull()]$Config)
    return @((Get-AgyValidationVerbSettings -Config $Config).Keys | Sort-Object)
}

function Get-AgyValidationGates {
    <# The host-defined gate list for one verb, in run order, and the tracked files that must still
       match the claim base before any of them may run. #>
    param([Parameter(Mandatory)][string]$Verb, [Parameter(Mandatory)]$Config)
    $verbs = Get-AgyValidationVerbSettings -Config $Config
    if (-not $verbs.ContainsKey($Verb)) { throw "Unknown validation verb: $Verb" }
    $entry = $verbs[$Verb]
    $gates = @(@($entry['Gates']) | ForEach-Object {
            @{ Name = [string]$_['Name']; Command = [string]$_['Command']; Arguments = @(@($_['Arguments']) | ForEach-Object { [string]$_ })
                TimeoutMinutes = $(if ($_.ContainsKey('TimeoutMinutes')) { [double]$_['TimeoutMinutes'] } else { 10 }) } })
    return [pscustomobject]@{
        Verb = $Verb; Tooling = @(@($entry['Tooling']) | ForEach-Object { [string]$_ }); Gates = $gates
        GodotExportTemplates = $(if ($entry.ContainsKey('GodotExportTemplates')) { [string]$entry['GodotExportTemplates'] } else { '' })
        TemplateFiles = $(if ($entry.ContainsKey('TemplateFiles')) { @(@($entry['TemplateFiles']) | ForEach-Object { [string]$_ }) } else { @('version.txt', 'web_nothreads_debug.zip') })
    }
}

function Get-AgyChangedTooling {
    <# The pinned tool paths that differ from the claim base in the worktree (tracked edits, staged
       edits, deletions, or a reparse point standing in for the file). Empty when all match. #>
    param([Parameter(Mandatory)][string]$Worktree, [Parameter(Mandatory)][string]$BaseSha, [Parameter(Mandatory)][string[]]$Paths)
    $changed = @()
    foreach ($relative in $Paths) {
        $full = Join-Path $Worktree ($relative -replace '/', '\')
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { $changed += $relative; continue }
        $probe = $full
        $boundary = [IO.Path]::GetFullPath($Worktree).TrimEnd('\')
        $linked = $false
        while ($probe -and $probe.Length -gt $boundary.Length) {
            if ((Get-Item -Force -LiteralPath $probe).Attributes -band [IO.FileAttributes]::ReparsePoint) { $linked = $true; break }
            $probe = Split-Path -Parent $probe
        }
        if ($linked) { $changed += $relative; continue }
        $diff = Invoke-QueueGit -RepoRoot $Worktree -Arguments @('diff', '--quiet', $BaseSha, '--', $relative)
        if ($diff.ExitCode -ne 0) { $changed += $relative }
    }
    return @($changed)
}

function Copy-AgyWebTemplates {
    <# Agent launches may redirect APPDATA into the worktree's scratch, where Godot finds no export
       templates. Copies the files the export preset needs (default: the Web preset's two) from the owner's profile. #>
    param([Parameter(Mandatory)][string]$Worktree, [string]$SourceAppData = $env:APPDATA, [Parameter(Mandatory)][string]$Version,
        [string[]]$Files = @('version.txt', 'web_nothreads_debug.zip'))
    $files = @($Files)
    $source = if ($SourceAppData) { Join-Path $SourceAppData "Godot\export_templates\$Version" } else { '' }
    $target = Join-Path $Worktree ".agent-scratch\appdata\Godot\export_templates\$Version"
    $missing = @($files | Where-Object { -not (Test-Path -LiteralPath (Join-Path $target $_) -PathType Leaf) })
    if ($missing.Count -eq 0) { return $target }
    foreach ($file in $missing) {
        if (-not $source -or -not (Test-Path -LiteralPath (Join-Path $source $file) -PathType Leaf)) {
            throw "Export template '$file' is not installed in the owner's profile ($source). Install the Godot export templates on a connected machine."
        }
    }
    $null = New-Item -ItemType Directory -Force -Path $target
    $ignore = Join-Path $Worktree '.agent-scratch\.gdignore'
    if (-not (Test-Path -LiteralPath $ignore)) { [IO.File]::WriteAllText($ignore, '') }
    foreach ($file in $missing) { Copy-Item -LiteralPath (Join-Path $source $file) -Destination (Join-Path $target $file) }
    return $target
}

function Invoke-AgyValidationVerb {
    <# Runs one verb's gates in order in the active worktree and stops at the first failure.
       GateRunner is Invoke-QueueGate unless a self-test supplies a stand-in. #>
    param([Parameter(Mandatory)][string]$Verb, [Parameter(Mandatory)][string]$Worktree, [Parameter(Mandatory)][string]$BaseSha,
        [Parameter(Mandatory)][string]$LogDir, [string]$RunId = '', [scriptblock]$GateRunner = $null, [Parameter(Mandatory)]$Config)
    $plan = Get-AgyValidationGates -Verb $Verb -Config $Config
    $changed = @(Get-AgyChangedTooling -Worktree $Worktree -BaseSha $BaseSha -Paths $plan.Tooling)
    if ($changed.Count -gt 0) {
        return [pscustomobject]@{
            Verb = $Verb; Passed = $false; Refused = $true; Checks = @(); Logs = ''
            Detail = "Refused: this worktree changed host tooling the '$Verb' verb would run ($($changed -join ', ')). Run that check under normal review, or ask the owner."
        }
    }
    if ($plan.GodotExportTemplates) {
        try { $null = Copy-AgyWebTemplates -Worktree $Worktree -Version $plan.GodotExportTemplates -Files $plan.TemplateFiles }
        catch {
            return [pscustomobject]@{ Verb = $Verb; Passed = $false; Refused = $false; Checks = @(); Logs = ''; Detail = $_.Exception.Message }
        }
    }
    $null = New-Item -ItemType Directory -Force -Path $LogDir
    $checks = @()
    $passed = $true
    $detail = ''
    foreach ($gate in @($plan.Gates)) {
        $log = Join-Path $LogDir (([string]$gate.Name) -replace '[^A-Za-z0-9._-]', '-')
        # A project check (Kind: check) compares with the base commit.
        $runnable = @(Set-QueueCheckBaseline -Gates @($gate) -Baseline (New-QueueCheckBaseline -Mode base -Base $BaseSha))[0]
        $res = if ($GateRunner) { & $GateRunner $Worktree $runnable $log $RunId }
            else { Invoke-QueueGate -RepoRoot $Worktree -Gate $runnable -LogPath $log -RunId $RunId }
        $ok = [bool]$res.Passed
        $text = [string]$res.Detail
        $snippet = if ($ok) { '' } elseif ($text.Length -gt 600) { $text.Substring(0, 600) } else { $text }
        $checks += [ordered]@{ name = [string]$gate.Name; passed = $ok; kind = [string]$res.Kind; exit = [int]$res.ExitCode; seconds = [int]$res.Seconds; detail = $snippet }
        if (-not $ok) { $passed = $false; $detail = "$($gate.Name) failed. $snippet"; break }
    }
    return [pscustomobject]@{ Verb = $Verb; Passed = $passed; Refused = $false; Checks = $checks; Logs = $LogDir; Detail = $detail }
}

function Read-AgyWorkerResult {
    <# The worker's structured result (tools/queue/task-result.schema.json fields) at
       <worktree>\.agent-scratch\agy-result.json, or $null when absent. Unparsable JSON throws. #>
    param([Parameter(Mandatory)][string]$Worktree)
    $path = Join-Path $Worktree '.agent-scratch\agy-result.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    $text = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
    try { return ($text | ConvertFrom-Json) }
    catch { throw "The worker result at $path is not valid JSON: $($_.Exception.Message)" }
}

function Get-AgyResultField {
    param($Result, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $Result -or -not $Result.PSObject.Properties[$Name]) { return $null }
    return $Result.$Name
}

function Resolve-AgyPublishText {
    <# Commit and completion text for publish: explicit parameters win; otherwise the worker result
       supplies commit_title, commit_description, summary, validation_run, limitations and assumptions. A result
       whose status is not 'completed' refuses publication (park instead). #>
    param($Result, [string]$CommitTitle = '', [string[]]$CommitDescription = @(), [string]$Summary = '',
        [string[]]$ValidationRun = @(), [string[]]$Limitations = @())
    $status = [string](Get-AgyResultField $Result 'status')
    if ($null -ne $Result -and $status -and $status -ne 'completed') {
        throw "The worker result says status '$status'. Park the issue instead of publishing."
    }
    $pick = {
        param($Explicit, [string]$Field)
        $values = @($Explicit | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
        if ($values.Count -gt 0) { return $values }
        return @(Get-AgyResultField $Result $Field | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).Trim() })
    }
    $title = if ($CommitTitle) { $CommitTitle.Trim() } else { ([string](Get-AgyResultField $Result 'commit_title')).Trim() }
    $summaryText = if ($Summary) { $Summary.Trim() } else { ([string](Get-AgyResultField $Result 'summary')).Trim() }
    return [pscustomobject]@{
        CommitTitle = $title
        CommitDescription = @(& $pick $CommitDescription 'commit_description')
        Summary = $summaryText
        ValidationRun = @(& $pick $ValidationRun 'validation_run')
        Limitations = @(& $pick $Limitations 'limitations')
        Assumptions = @(& $pick @() 'assumptions')
    }
}
