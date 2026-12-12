# Offline checks for the Antigravity batch's fixed validation verbs and worker-result reading
# (AgentQueue.AgyValidation.ps1). A disposable Git repository stands in for the worktree; a stub
# gate runner replaces Invoke-QueueGate, so no Godot, Python or model is launched.
# Windows PowerShell 5.1 and PowerShell 7.
[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
foreach ($module in @('Common', 'Git', 'AgyValidation')) { . (Join-Path $PSScriptRoot "AgentQueue.$module.ps1") }
function Assert-True([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Assert-Throws([scriptblock]$Action, [string]$Message) {
    $threw = $false; try { $null = & $Action } catch { $threw = $true }
    Assert-True $threw $Message
}
# The verbs are the project's: the settings name each verb's gates and the tooling it must not have changed.
$import = @{ Name = 'Asset import'; Command = 'tools\godot.ps1'; Arguments = @('--headless', '--audio-driver', 'Dummy', '--editor', '--import'); TimeoutMinutes = 10 }
$preflight = @{ Name = 'Compile preflight'; Command = 'tools\godot.ps1'; Arguments = @('--headless', '--audio-driver', 'Dummy', '--script', 'res://tests/smoke.gd'); TimeoutMinutes = 3 }
$content = @{ Name = 'Content checks'; Command = 'python'; Arguments = @('tools\check.py'); TimeoutMinutes = 2 }
$config = @{ AgyVerbs = @{
        import = @{ Tooling = @('tools/godot.ps1'); Gates = @($import) }
        preflight = @{ Tooling = @('tools/godot.ps1', 'tools/check.py', 'tools/import/build_data.py'); Gates = @($import, $preflight, $content) }
        translations = @{ Tooling = @('tools/import/build_data.py', 'tools/import/test_build_data.py')
            Gates = @(@{ Name = 'Data build'; Command = 'python'; Arguments = @('tools\import\build_data.py'); TimeoutMinutes = 3 },
                @{ Name = 'Data build test'; Command = 'python'; Arguments = @('tools\import\test_build_data.py'); TimeoutMinutes = 3 }) }
        web = @{ Tooling = @('tools/build.ps1', 'tools/godot.ps1'); GodotExportTemplates = '4.1.stable'
            Gates = @(@{ Name = 'Web export'; Command = 'powershell.exe'; Arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'tools\build.ps1', '-Target', 'web'); TimeoutMinutes = 15 }) }
    } }
$root = Join-Path $repo ('.agent-scratch\agy-validation-' + [guid]::NewGuid().ToString('N'))
$utf8 = New-Object Text.UTF8Encoding($false)
function Write-FixtureFile([string]$Relative, [string]$Text) {
    $path = Join-Path $root $Relative
    $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path)
    [IO.File]::WriteAllText($path, $Text, $utf8)
}
$script:calls = New-Object 'System.Collections.Generic.List[string]'
$script:failGate = ''
$runner = {
    param($Worktree, $Gate, $LogPath, $RunId)
    Assert-True ($Worktree -eq $root) 'A verb targeted another checkout'
    Assert-QueueGodotLaunch -Command ([string]$Gate.Command) -Arguments @($Gate.Arguments)
    $script:calls.Add([string]$Gate.Name)
    $ok = ([string]$Gate.Name -ne $script:failGate)
    [pscustomobject]@{ Passed = $ok; Kind = $(if ($ok) { 'passed' } else { 'failed' }); ExitCode = $(if ($ok) { 0 } else { 1 }); Seconds = 0; Detail = $(if ($ok) { '' } else { 'fixture failure' }) }
}
try {
    foreach ($file in @('tools/godot.ps1', 'tools/build.ps1', 'tools/check.py', 'tools/import/build_data.py', 'tools/import/test_build_data.py', 'src/game.py')) {
        Write-FixtureFile $file "# fixture $file`n"
    }
    $git = { param([string[]]$a) Invoke-QueueGitChecked -RepoRoot $root -Arguments (@('-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false', '-c', 'core.autocrlf=false') + $a) }
    $null = & $git @('init', '-q', '-b', 'main')
    $null = & $git @('add', '-A')
    $null = & $git @('commit', '-q', '-m', 'base')
    $base = (& $git @('rev-parse', 'HEAD')).Trim()
    $logs = Join-Path $root '.agent-scratch\logs'

    # Routing: each verb runs its host-defined gates in order; every Godot launch is headless.
    $expected = @{
        import = 'Asset import'; preflight = 'Asset import,Compile preflight,Content checks'
        translations = 'Data build,Data build test'
    }
    foreach ($verb in $expected.Keys) {
        $script:calls.Clear()
        $v = Invoke-AgyValidationVerb -Verb $verb -Worktree $root -BaseSha $base -LogDir $logs -GateRunner $runner -Config $config
        Assert-True ($v.Passed -and -not $v.Refused -and ($script:calls -join ',') -eq $expected[$verb]) "Verb $verb routed to [$($script:calls -join ',')]"
    }
    Assert-Throws { Get-AgyValidationGates -Verb 'compile' -Config $config } 'An unknown verb was accepted'
    Assert-Throws { Get-AgyValidationGates -Verb 'test' -Config $config } 'The retired test verb was accepted'
    Assert-Throws { Get-AgyValidationVerbNames -Config @{ AgyVerbs = @{ claim = @{ Tooling = @(); Gates = @() } } } } 'A verb that shadows a batch command was accepted'
    Assert-True (@(Get-AgyValidationVerbNames -Config @{}).Count -eq 0) 'A project without AgyVerbs has verbs'
    foreach ($verb in (Get-AgyValidationVerbNames -Config $config)) {
        foreach ($gate in @((Get-AgyValidationGates -Verb $verb -Config $config).Gates)) {
            Assert-True (@($gate.Arguments | Where-Object { [string]$_ -match '[;&|<>`]' }).Count -eq 0) "Verb $verb has a shell metacharacter argument"
        }
    }

    # A failed gate stops the verb.
    $script:calls.Clear(); $script:failGate = 'Compile preflight'
    $v = Invoke-AgyValidationVerb -Verb 'preflight' -Worktree $root -BaseSha $base -LogDir $logs -GateRunner $runner -Config $config
    Assert-True (-not $v.Passed -and ($script:calls -join ',') -eq 'Asset import,Compile preflight' -and $v.Detail -like 'Compile preflight failed*') 'A failure did not stop later gates'
    $script:failGate = ''

    # Game edits are allowed; a changed host tool is refused before anything runs.
    Write-FixtureFile 'src/game.py' "# worker edit`n"
    $script:calls.Clear()
    Assert-True ((Invoke-AgyValidationVerb -Verb 'preflight' -Worktree $root -BaseSha $base -LogDir $logs -GateRunner $runner -Config $config).Passed) 'A game edit blocked the preflight verb'
    Write-FixtureFile 'tools/godot.ps1' "# worker altered the launcher`n"
    $script:calls.Clear()
    $v = Invoke-AgyValidationVerb -Verb 'import' -Worktree $root -BaseSha $base -LogDir $logs -GateRunner $runner -Config $config
    Assert-True ($v.Refused -and -not $v.Passed -and $script:calls.Count -eq 0 -and $v.Detail -like '*tools/godot.ps1*') 'A worker-edited launcher was run'
    Assert-True ((Invoke-AgyValidationVerb -Verb 'translations' -Worktree $root -BaseSha $base -LogDir $logs -GateRunner $runner -Config $config).Passed) 'An unrelated tool edit blocked translations'
    $null = & $git @('add', '-A')
    Assert-True ((Invoke-AgyValidationVerb -Verb 'import' -Worktree $root -BaseSha $base -LogDir $logs -GateRunner $runner -Config $config).Refused) 'A staged launcher edit was run'
    $null = & $git @('checkout', '-q', $base, '--', 'tools/godot.ps1')
    Assert-True ((Invoke-AgyValidationVerb -Verb 'import' -Worktree $root -BaseSha $base -LogDir $logs -GateRunner $runner -Config $config).Passed) 'A restored launcher stayed refused'
    [IO.File]::Delete((Join-Path $root 'tools\import\build_data.py'))
    Assert-True ((Invoke-AgyValidationVerb -Verb 'translations' -Worktree $root -BaseSha $base -LogDir $logs -GateRunner $runner -Config $config).Refused) 'A deleted tool was not refused'
    $null = & $git @('checkout', '-q', $base, '--', 'tools/import/build_data.py')

    # Web export: templates come from the owner's profile into the worktree's redirected APPDATA.
    $fakeAppData = Join-Path $root '.agent-scratch\owner-appdata'
    $templates = Join-Path $fakeAppData 'Godot\export_templates\4.1.stable'
    $null = New-Item -ItemType Directory -Force -Path $templates
    [IO.File]::WriteAllText((Join-Path $templates 'version.txt'), "4.1.stable`n")
    Assert-Throws { Copy-AgyWebTemplates -Worktree $root -SourceAppData $fakeAppData -Version '4.1.stable' } 'A missing Web template was accepted'
    [IO.File]::WriteAllText((Join-Path $templates 'web_nothreads_debug.zip'), 'zip')
    $target = Copy-AgyWebTemplates -Worktree $root -SourceAppData $fakeAppData -Version '4.1.stable'
    Assert-True ((Test-Path -LiteralPath (Join-Path $target 'web_nothreads_debug.zip')) -and (Test-Path -LiteralPath (Join-Path $root '.agent-scratch\.gdignore'))) 'Web templates were not staged'
    Assert-True ($target.StartsWith((Join-Path $root '.agent-scratch\appdata\'), [StringComparison]::OrdinalIgnoreCase)) 'Web templates were staged outside the worktree scratch'
    $script:calls.Clear()
    Assert-True ((Invoke-AgyValidationVerb -Verb 'web' -Worktree $root -BaseSha $base -LogDir $logs -GateRunner $runner -Config $config).Passed -and ($script:calls -join ',') -eq 'Web export') 'Web verb did not run the export'

    # Worker result: absent, valid, unparsable; publication text precedence and status refusal.
    Assert-True ($null -eq (Read-AgyWorkerResult -Worktree $root)) 'A missing worker result was invented'
    $resultPath = Join-Path $root '.agent-scratch\agy-result.json'
    [IO.File]::WriteAllText($resultPath, '{"status":"completed","summary":"Did it.","commit_title":"Add the thing","commit_description":["One","Two"],"validation_run":["preflight verb"],"limitations":[],"blocking_reason":""}', $utf8)
    $result = Read-AgyWorkerResult -Worktree $root
    $text = Resolve-AgyPublishText -Result $result
    Assert-True ($text.CommitTitle -eq 'Add the thing' -and ($text.CommitDescription -join '|') -eq 'One|Two' -and $text.Summary -eq 'Did it.' -and @($text.ValidationRun).Count -eq 1 -and @($text.Limitations).Count -eq 0) 'Result fields were not used'
    $explicit = Resolve-AgyPublishText -Result $result -CommitTitle 'Owner title' -CommitDescription @('Owner line')
    Assert-True ($explicit.CommitTitle -eq 'Owner title' -and ($explicit.CommitDescription -join '|') -eq 'Owner line' -and $explicit.Summary -eq 'Did it.') 'Explicit text did not win'
    $none = Resolve-AgyPublishText -Result $null
    Assert-True ($none.CommitTitle -eq '' -and @($none.CommitDescription).Count -eq 0) 'A missing result produced text'
    $blocked = '{"status":"blocked","summary":"Stuck.","blocking_reason":"Needs an owner decision."}' | ConvertFrom-Json
    Assert-Throws { Resolve-AgyPublishText -Result $blocked } 'A blocked result was published'
    Assert-True ((Get-AgyResultField $blocked 'blocking_reason') -eq 'Needs an owner decision.') 'Blocking reason unreadable'
    [IO.File]::WriteAllText($resultPath, '{ not json', $utf8)
    Assert-Throws { Read-AgyWorkerResult -Worktree $root } 'An unparsable result was accepted'
    Write-Host 'PASS: Antigravity validation verbs, host-tool pinning, Web templates and worker result'
}
finally {
    # Git marks object files read-only; clear that before deleting the fixture checkout.
    if (Test-Path -LiteralPath $root) {
        Get-ChildItem -LiteralPath $root -Recurse -Force -File | ForEach-Object { $_.IsReadOnly = $false }
        [IO.Directory]::Delete($root, $true)
    }
}
