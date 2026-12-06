param([Parameter(Mandatory)][string]$QueueDir, [Parameter(Mandatory)][string]$Scratch)

# Offline checks of how the engine gets and guards its settings and of what it files upstream: one merge rule,
# a launcher's settings file that survives other resolves and is honoured for its own root only, validation,
# disabled accounts, the structured engine-repair issue, hold release by engine ancestry, the banked-reset lock,
# the pinned-copy identity and the Patterns. Dot-sourced by the fast suite's 'engine' group.

Write-Host 'Settings: one merge rule, a launcher file per run, validation'
$utf8 = [Text.UTF8Encoding]::new($false)
$root = Join-Path $Scratch 'settings'
$null = New-Item -ItemType Directory -Force -Path $root
$savedEnv = Set-QueueEnvironment @{ AGENT_QUEUE_CONFIG = $null; AGENT_QUEUE_CONFIG_JSON = $null; AGENT_QUEUE_CONFIG_JSON_ROOT = $null; AGENT_QUEUE_CONFIG_JSON_SHA256 = $null; AGENT_QUEUE_PROJECT_ROOT = $null }
$newProject = {
    param([string]$Name, [string]$Yaml)
    $dir = Join-Path $root $Name
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $dir '.afkmode')
    [IO.File]::WriteAllText((Join-Path $dir '.afkmode\config.yml'), $Yaml, $utf8)
    $dir
}
try {
    # S5: mappings merge, lists and scalars replace, a null never overrides.
    $base = @{ GeminiReview = @{ Enabled = $false; TimeoutSeconds = 180; CooldownMinutes = 60 }; RunBudget = @{ Enabled = $true; low = @{ WarnMinutes = 45; MaxMinutes = 120 } }; List = @(1, 2); Scalar = 'a'; Keep = 5 }
    $over = @{ GeminiReview = @{ Enabled = $true }; RunBudget = $null; List = @(3); Scalar = 'b'; Added = @{ x = 1 } }
    $merged = Merge-QueueSettings -Base $base -Over $over
    Assert-That ($merged.GeminiReview.Enabled -eq $true -and $merged.GeminiReview.TimeoutSeconds -eq 180 -and $merged.GeminiReview.CooldownMinutes -eq 60 -and
        $merged.RunBudget.Enabled -eq $true -and $merged.RunBudget.low.MaxMinutes -eq 120 -and @($merged.List).Count -eq 1 -and $merged.List[0] -eq 3 -and
        $merged.Scalar -eq 'b' -and $merged.Keep -eq 5 -and $merged.Added.x -eq 1) 'mappings merge key by key, lists and scalars replace, and a null never overrides a default'
    $mergeProject = & $newProject 'merge' "queue:`n  HeadroomFloor: { Weekly: 20 }`n  Judgment: { Model: other-model }`n  GeminiReview: { Enabled: true }`n  RunBudget:`n  Repair: { MaxOpen: 5 }`n"
    $cfg = Get-QueueConfig -RepoRoot $mergeProject
    Assert-That ($cfg.HeadroomFloor.Weekly -eq 20 -and $cfg.HeadroomFloor.FiveHour -eq 40 -and $cfg.Judgment.Model -eq 'other-model' -and $cfg.Judgment.MaxMinutes -eq 20 -and
        $cfg.GeminiReview.Enabled -eq $true -and $cfg.GeminiReview.TimeoutSeconds -eq 180 -and $cfg.RunBudget.Enabled -eq $true -and $cfg.RunBudget.low.MaxMinutes -eq 120 -and
        $cfg.Repair.MaxOpen -eq 5 -and $cfg.Repair.Enabled -eq $true) 'a project that names one key of a default mapping keeps the sibling defaults; an empty YAML key leaves the default alone'

    # S1: a settings file is honoured for its own root only.
    $rootA = & $newProject 'rootA' "queue:`n  GitHubUser: from-afkmode-a`n"
    $rootB = & $newProject 'rootB' "queue:`n  GitHubUser: from-afkmode-b`n"
    $jsonFile = Join-Path $root 'launcher-settings.json'
    [IO.File]::WriteAllText($jsonFile, '{ "GitHubUser": "from-file" }', $utf8)
    $null = Set-QueueEnvironment @{ AGENT_QUEUE_CONFIG_JSON = $jsonFile; AGENT_QUEUE_CONFIG_JSON_ROOT = ($rootA + '\') }
    $own = (Get-QueueResolvedSection -ProjectRoot $rootA.ToUpperInvariant()).GitHubUser
    $other = (Get-QueueResolvedSection -ProjectRoot $rootB).GitHubUser
    Assert-That ($own -eq 'from-file' -and $other -eq 'from-afkmode-b') 'a launcher''s settings file serves its own project root (however spelled), and another root asks afkmode'
    $null = Set-QueueEnvironment @{ AGENT_QUEUE_CONFIG_JSON = $null; AGENT_QUEUE_CONFIG_JSON_ROOT = $null }

    # B1: one file per launcher run, never deleted by another resolve, removed by its own launcher.
    $session = Start-QueueSettingsSession -ProjectRoot $rootA
    $sessionFile = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_CONFIG_JSON')
    (Get-Item -LiteralPath $sessionFile).LastWriteTimeUtc = [DateTime]::UtcNow.AddDays(-3)
    $helper = Join-Path $root 'second-launcher.ps1'
    [IO.File]::WriteAllText($helper, @'
param([string]$QueueDir, [string]$Project)
$ErrorActionPreference = 'Stop'
. (Join-Path $QueueDir 'AgentQueue.Config.ps1')
$null = Start-QueueSettingsSession -ProjectRoot $Project   # a second launcher of the same project; it exits without cleaning up
$null = Get-QueueResolvedSection -ProjectRoot $Project -Refresh
Write-Output ([Environment]::GetEnvironmentVariable('AGENT_QUEUE_CONFIG_JSON'))
'@, $utf8)
    $second = Invoke-TestNative powershell.exe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $helper, '-QueueDir', $QueueDir, '-Project', $rootA)
    $secondFile = $second.Output.Trim()
    Assert-That ($second.ExitCode -eq 0 -and (Test-Path -LiteralPath $sessionFile) -and (Test-Path -LiteralPath $secondFile) -and (Split-Path -Leaf $sessionFile) -ne (Split-Path -Leaf $secondFile)) 'a watcher''s settings file survives another launcher and another resolve (one file per run, even an old one)'
    $stillReads = (Get-QueueResolvedSection -ProjectRoot $rootA).GitHubUser
    Assert-That ($stillReads -eq 'from-afkmode-a' -and $session.GitHubUser -eq 'from-afkmode-a') 'every later read of that watcher still works'
    Remove-QueueDeadSettingsFiles -ProjectRoot $rootA
    Assert-That ((Test-Path -LiteralPath $sessionFile) -and -not (Test-Path -LiteralPath $secondFile)) 'cleanup removes only the files of launchers that are gone'
    [IO.File]::WriteAllText($sessionFile, '{ "GitHubUser": "tampered" }', $utf8)
    $tamper = try { $null = Get-QueueResolvedSection -ProjectRoot $rootA; '' } catch { $_.Exception.Message }
    Assert-That ($tamper -match 'changed after the launcher wrote it') 'a settings file that no longer matches its hash is refused'
    Remove-QueueSettingsFile
    Assert-That (-not (Test-Path -LiteralPath $sessionFile) -and -not [Environment]::GetEnvironmentVariable('AGENT_QUEUE_CONFIG_JSON')) 'the launcher removes its own file and the variables that name it'
    $inMemory = Get-QueueResolvedSection -ProjectRoot $rootB -Refresh
    Assert-That ($inMemory.GitHubUser -eq 'from-afkmode-b' -and @(Get-ChildItem -LiteralPath $rootB -Recurse -File -Filter '*.json' -ErrorAction SilentlyContinue).Count -eq 0 -and -not (Test-Path -LiteralPath (Join-Path $rootB '.agent-run'))) 'a process the launcher did not start resolves in memory and writes nothing'

    # S6: validation.
    $check = { param([hashtable]$Section) try { Test-QueueSettings -Section $Section -ProjectRoot $rootA; '' } catch { $_.Exception.Message } }
    $formFeed = [string][char]12
    Assert-That ((& $check @{ Gates = @(@{ Name = 'G'; Command = "tools${formFeed}ool.py" }) }) -match 'control character') 'a control character from a double-quoted YAML string is refused'
    Assert-That ((& $check @{ Accounts = @(@{ Provider = 'claude'; Name = 'a'; Home = "~${formFeed}oo" }) }) -match 'control character') 'in any string of the settings, not only in gates'
    Assert-That ((& $check @{ Project = @{ Name = 'P'; RepairScope = "line one`nline two`tindented" } }) -eq '') 'free-text keys may hold line breaks and tabs'
    $absolute = (Join-Path $rootA 'tools\check.py')
    Assert-That ((& $check @{ Gates = @(@{ Name = 'G'; Command = 'python'; Arguments = @($absolute) }) }) -match 'inside the project') 'an absolute path under the project root in a gate argument is refused'
    Assert-That ((& $check @{ Gates = @(@{ Name = 'G'; Command = $absolute }) }) -match 'queue\.Gates\.G\.Command') 'a gate command under the project root is refused, naming the key'
    Assert-That ((& $check @{ AgyVerbs = @{ check = @{ Tooling = @($absolute) } } }) -match 'AgyVerbs\.check\.Tooling') 'an absolute tooling path under the project root is refused'
    Assert-That ((& $check @{ Project = @{ Name = 'P'; PromptFile = $absolute } }) -match 'Project\.PromptFile') 'an absolute prompt file under the project root is refused'
    Assert-That ((& $check @{ Gates = @(@{ Name = 'G'; Command = 'python'; Arguments = @('tools/check.py', 'C:\Windows\notepad.exe') }) }) -eq '') 'a relative path, and an absolute one outside the project, are fine'
    Assert-That ((& $check @{ Repair = @{ EngineIssueDetail = 'verbose' } }) -match 'EngineIssueDetail') 'an unknown Repair.EngineIssueDetail value is refused'
    $warnings = @(Test-QueueSettings -Section @{ Repair = @{ Enabled = $true; Typo = 1 }; Patterns = @{ CheckCommand = 'x' } } -ProjectRoot $rootA 3>&1 | ForEach-Object { [string]$_ })
    Assert-That ($warnings.Count -eq 2 -and ($warnings -join ' ') -match 'Repair\.Typo' -and ($warnings -join ' ') -match 'Patterns\.CheckCommand') 'an unknown key under Repair or Patterns is warned about, by name'

    # B3: the startup messages name the key and its layer.
    $noProject = try { Initialize-QueueProject -Project $null } catch { $_.Exception.Message }
    $noUser = try { Get-QueueGitHubUser -Config @{} } catch { $_.Exception.Message }
    Assert-That ($noProject -match 'queue\.Project.*\.afkmode/config\.yml' -and $noUser -match 'queue\.GitHubUser.*profile') 'a missing Project or GitHubUser is reported with its key and the layer it belongs in'

    # S4: a disabled account stays out of the queue.
    $accounts = @(Get-QueueAccounts -Config @{ Accounts = @(@{ Provider = 'claude'; Name = 'a'; Home = '~/a' }, @{ Provider = 'codex'; Name = 'b'; Home = '~/b'; Disabled = $true }, @{ Provider = 'codex'; Name = 'c'; Home = '~/c'; Disabled = $false }) })
    Assert-That (($accounts | ForEach-Object { $_.Key }) -join ',' -eq 'claude:a,codex:c') 'an account with Disabled: true is not a queue account'

    # Patterns.
    $psd1 = Join-Path $root 'patterns.psd1'
    [IO.File]::WriteAllText($psd1, "@{ Patterns = @{ CheckCommands = 'tools[/\\]check\.py'; ValidationCommands = 'smoke_check'; EvidenceDirs = @('docs/qa'); RepairableLogs = '^docs/qa/[^/]+\.log$'; TestProcesses = 'capture\.mjs'; MeasurementUnits = @('entry-day') } }", $utf8)
    $savedPatterns = Set-QueueEnvironment @{ AGENT_QUEUE_CONFIG = $psd1 }
    $evidence = Get-QueueEvidencePathPattern
    $units = Join-QueueRegexAlternatives -Builtin 'Test-AgentQueue' -Extra ([string](Get-QueuePatternSetting 'CheckCommands'))
    Assert-That ('docs/qa/shot.png' -match $evidence -and 'docs/qa/notes.md' -notmatch $evidence -and 'build/out.bin' -match $evidence -and 'src/a.py' -notmatch $evidence -and
        'python tools/check.py' -match $units -and 'Test-AgentQueue.ps1' -match $units -and 'python other.py' -notmatch $units) 'Patterns.EvidenceDirs and CheckCommands add to what the engine always recognises'
    $script:QueuePatternCache = $null
    $env:AGENT_QUEUE_TEST_PROCESSES = ''
    Assert-That ('node capture.mjs' -match (Get-QueueTestToolingPattern) -and 'python -m http.server 8000' -match (Get-QueueTestToolingPattern) -and 'node build.js' -notmatch (Get-QueueTestToolingPattern)) 'Patterns.TestProcesses adds to python -m http.server'
    $null = Set-QueueEnvironment @{ AGENT_QUEUE_CONFIG = $null }
    $script:QueuePatternCache = $null
    $noPatterns = Get-QueueEvidencePathPattern
    $env:AGENT_QUEUE_TEST_PROCESSES = $null
    Assert-That ('docs/qa/shot.png' -notmatch $noPatterns -and 'build/out.bin' -match $noPatterns -and 'node capture.mjs' -notmatch (Get-QueueTestToolingPattern) -and 'python -m http.server' -match (Get-QueueTestToolingPattern)) 'with no Patterns the engine recognises only its own paths and tooling'
    $null = Set-QueueEnvironment $savedPatterns
    $script:QueuePatternCache = $null
}
finally { $null = Set-QueueEnvironment $savedEnv; Remove-QueueSettingsFile }

Write-Host 'Settings: engine repairs file structured fields only'
$savedShared = Set-QueueEnvironment @{ AGENT_QUEUE_SHARED_STATE = $null }   # one ledger per state root: each root stands for a machine
$repairRoot = Join-Path $Scratch 'repairs'
$null = New-Item -ItemType Directory -Force -Path $repairRoot
$secret = 'EVIDENCE-LINE-from-a-private-log src/internal/path'
$fileRepair = { param([string]$Home1, [string]$Signature, [hashtable]$Settings = @{}, [string]$Detail = '', [string]$State = '')
    $stateRoot = Join-Path $repairRoot $(if ($State) { $State } else { 'machine-a' })
    $null = New-Item -ItemType Directory -Force -Path $stateRoot
    $repairSettings = @{ Enabled = $true; MaxOpen = 20; EngineRepository = 'owner/engine-public' }
    foreach ($k in $Settings.Keys) { $repairSettings[$k] = $Settings[$k] }
    New-QueueRepairIssue -Repository $Home1 -StateRoot $stateRoot -Title 'Private project thing broke in a private way' -Body $secret -Signature $Signature -Affected @(7, 8) `
        -Config @{ Repair = $repairSettings } -RepairTarget 'engine' -RepairFile 'AgentQueue.Task.ps1' }
$issueOf = { param($Filed) Invoke-QueueInRepository -Repository $Filed.Repository -HomeRepository 'owner/private-project' -Action { Get-QueueIssue -Repository $Filed.Repository -Number $Filed.Number } }
$a = & $fileRepair 'owner/private-project' 'map-proof:source:no-proof'
$issueA = & $issueOf $a
$evidenceFiles = @(Get-ChildItem -LiteralPath (Join-Path $repairRoot 'machine-a\engine-repairs') -File -ErrorAction SilentlyContinue)
Assert-That ($a.State -eq 'filed' -and $issueA.body -notmatch 'EVIDENCE-LINE|private' -and $issueA.title -notmatch 'Private|private' -and $issueA.body -notmatch 'no-proof' -and $issueA.body -match 'Failure signature: `map-proof-[0-9a-f]{10}`' -and
    $issueA.body.Contains('AgentQueue.Task.ps1') -and $issueA.body.Contains('Failure class: `map-proof`') -and $issueA.body.Contains('Tasks held until this lands: 2')) 'the upstream engine repair has no free text by default: a class and signature hash, the engine file, a generic title'
Assert-That ($evidenceFiles.Count -eq 1 -and [IO.File]::ReadAllText($evidenceFiles[0].FullName).Contains('EVIDENCE-LINE') -and [IO.File]::ReadAllText($evidenceFiles[0].FullName).Contains('Private project thing')) 'the full evidence stays on this machine, under the project''s run root'
$loopSignature = 'loop:cat ~/bob/SecretGame/data/boss.json'
$loop = & $fileRepair 'owner/private-project' $loopSignature
$issueLoop = & $issueOf $loop
$loopMarker = [regex]::Match([string]$issueLoop.body, 'signature=(\S*) -->').Groups[1].Value
$loopEvidence = @(Get-ChildItem -LiteralPath (Join-Path $repairRoot 'machine-a\engine-repairs') -File | Where-Object { [IO.File]::ReadAllText($_.FullName).Contains('SecretGame') })
Assert-That ($loop.State -eq 'filed' -and (([string]$issueLoop.title + [string]$issueLoop.body) -notmatch 'SecretGame|bob|boss|Users|cat') -and $issueLoop.body -match 'Failure signature: `loop-[0-9a-f]{10}`' -and $issueLoop.body.Contains('Failure class: `loop`') -and $loopMarker -match '^loop-[0-9a-f]{10}$' -and $issueLoop.title -match 'loop-[0-9a-f]{10}$') 'a loop signature carrying a path publishes only the class and a hash: no path, command or user name in the title, body or marker'
Assert-That ($loopEvidence.Count -eq 1) 'the raw loop signature stays in the local evidence file'
$loopAgain = & $fileRepair 'owner/other-project' $loopSignature @{} '' 'machine-d'
Assert-That ($loopAgain.Number -eq $loop.Number) 'the same raw signature from another project maps to the same upstream repair (the hash dedupes)'
$other = & $fileRepair 'owner/private-project' 'GameSpecificName:thing'
$issueOther = & $issueOf $other
Assert-That ($issueOther.body.Contains('Failure class: `other`') -and $issueOther.body -notmatch 'GameSpecific') 'a class outside the whitelist is published as other'
$full = & $fileRepair 'owner/private-project' 'review:model-unsupported' @{ EngineIssueDetail = 'full' }
$issueFull = & $issueOf $full
Assert-That ($full.State -eq 'filed' -and $issueFull.body.Contains('EVIDENCE-LINE') -and $issueFull.title.Contains('Private project thing')) 'EngineIssueDetail: full is the explicit opt-in to free text upstream'
$bad = try { $null = ConvertTo-QueueRepairToken -Value 'a b/c\d:e`r`n$(x)'; ConvertTo-QueueRepairToken -Value 'a b/c\d:e' } catch { 'error' }
Assert-That ($bad -eq 'abcd:e') 'a structured field is cut down to letters, digits and . _ : -'
$project = & $fileRepair 'owner/private-project' 'sig-for-project' @{ EngineIssueDetail = 'structured'; EvidenceInProject = $true } '' 'machine-c'
Assert-That ($project.State -eq 'filed') 'an engine repair with EvidenceInProject files'
$inProject = @(Get-QueueFakeIssues | Where-Object { [string]$_.title -like 'Engine repair evidence:*' })
Assert-That ($inProject.Count -eq 1 -and ([string]$inProject[0].body).Contains('EVIDENCE-LINE')) 'EvidenceInProject puts the full evidence in an issue of the project''s own repository'

# S8: GitHub is the truth (machines agree), closed repairs leave the ledger, unsigned filings count, the cap holds.
$fresh = Join-Path $Scratch 'repairs-s8'
$null = New-Item -ItemType Directory -Force -Path $fresh
$capSettings = @{ MaxOpen = 2; EngineRepository = 'owner/engine-s8' }
$fileS8 = { param([string]$Sig, [string]$State = 'machine-a')
    $stateRoot = Join-Path $fresh $State
    $null = New-Item -ItemType Directory -Force -Path $stateRoot
    New-QueueRepairIssue -Repository 'owner/private-project' -StateRoot $stateRoot -Title 'x' -Body 'b' -Signature $Sig -Affected @(1) -Config @{ Repair = $capSettings } -RepairTarget 'engine' -RepairFile 'AgentQueue.Git.ps1' }
$m1 = & $fileS8 'sig-one' 'machine-a'
$m2 = & $fileS8 'sig-one' 'machine-b'
Assert-That ($m1.State -eq 'filed' -and $m2.State -eq 'existing' -and $m2.Number -eq $m1.Number) 'another machine (its own ledger) finds the open repair on GitHub instead of filing it again'
$u1 = & $fileS8 '' 'machine-a'
$u2 = & $fileS8 '' 'machine-b'
Assert-That ($u1.State -eq 'filed' -and $u2.Number -eq 0 -and $u2.State -match 'cap of 2') 'a repair without a signature counts toward MaxOpen'
Invoke-QueueInRepository -Repository 'owner/engine-s8' -HomeRepository 'owner/private-project' -Action { Update-QueueFakeIssue -Number $m1.Number -Action { param($i) $i.state = 'CLOSED' } }
$u3 = & $fileS8 'sig-three' 'machine-a'
$ledger = Read-QueueJson -Path (Join-Path (Get-QueueAccountStateRoot -RunRoot (Join-Path $fresh 'machine-a')) 'engine-repairs.json')
Assert-That ($u3.State -eq 'filed' -and @($ledger.PSObject.Properties | Where-Object { [int]$_.Value.number -eq $m1.Number }).Count -eq 0) 'a closed repair frees its slot and leaves the ledger'

$null = Set-QueueEnvironment $savedShared

Write-Host 'Settings: engine holds are released by ancestry only'
$shaRepo = Join-Path $Scratch 'sha-repo'
$null = New-Item -ItemType Directory -Force -Path $shaRepo
$gitSha = { $r = Invoke-TestNative git (@('-C', $shaRepo, '-c', 'user.name=t', '-c', 'user.email=t@t') + $args); if ($r.ExitCode -ne 0) { throw $r.Output }; $r.Output.Trim() }
$null = & $gitSha init -q -b main
$null = & $gitSha commit -q --allow-empty -m a; $shaA = & $gitSha rev-parse HEAD
$null = & $gitSha commit -q --allow-empty -m b; $shaB = & $gitSha rev-parse HEAD
$null = & $gitSha commit -q --allow-empty -m c; $shaC = & $gitSha rev-parse HEAD
$null = & $gitSha checkout -q -b other $shaA
$null = & $gitSha commit -q --allow-empty -m side; $shaSide = & $gitSha rev-parse HEAD
function Get-QueueEngineCheckout { $shaRepo }
Assert-That ((Test-QueueEngineDescendant -Held $shaB -Running $shaC) -and -not (Test-QueueEngineDescendant -Held $shaB -Running $shaA) -and -not (Test-QueueEngineDescendant -Held $shaB -Running $shaB) -and
    -not (Test-QueueEngineDescendant -Held $shaB -Running $shaSide) -and -not (Test-QueueEngineDescendant -Held $shaB -Running ('0' * 40)) -and (Test-QueueEngineDescendant -Held '' -Running $shaB) -and -not (Test-QueueEngineDescendant -Held $shaB -Running '')) 'only a strict descendant of the held engine counts as the fix being loaded (a rollback, a sibling or an unknown commit does not)'
$holdRoot = Join-Path $Scratch 'holds'
$null = New-Item -ItemType Directory -Force -Path $holdRoot
$snapshotNow = [pscustomobject]@{ commit = $shaB; hash = 'h' }
function Get-QueueEngineSnapshot { $snapshotNow }
$holdFiled = New-QueueRepairIssue -Repository 'owner/private-project' -StateRoot $holdRoot -Title 'x' -Body 'b' -Signature 'hold-sig' -Affected @(7) -Config @{ Repair = @{ Enabled = $true; MaxOpen = 3; EngineRepository = 'owner/engine-holds' } } -RepairTarget 'engine' -RepairFile 'AgentQueue.Git.ps1'
Set-QueueHold -StateRoot $holdRoot -IssueNumber 7 -RepairIssue $holdFiled.Number -RepairRepository 'owner/engine-holds' -Reason 'hold-sig'
$closedAt = (Get-Date).AddHours(-2)
Invoke-QueueInRepository -Repository 'owner/engine-holds' -HomeRepository 'owner/private-project' -Action {
    Update-QueueFakeIssue -Number $holdFiled.Number -Action { param($i) $i.state = 'CLOSED'
        $i | Add-Member -NotePropertyName closedAt -NotePropertyValue $closedAt.ToString('o') -Force
        $i | Add-Member -NotePropertyName stateReason -NotePropertyValue 'COMPLETED' -Force } }
$pollHolds = { @(Update-QueueHolds -StateRoot $holdRoot -Repository 'owner/private-project' -WatcherStarted (Get-Date)) }
$snapshotNow = [pscustomobject]@{ commit = $shaA; hash = 'h' }
$rolledBack = @(& $pollHolds)
$snapshotNow = [pscustomobject]@{ commit = $shaSide; hash = 'h' }
$sibling = @(& $pollHolds)
$snapshotNow = [pscustomobject]@{ commit = $shaC; hash = 'h' }
$fixed = @(& $pollHolds)
Assert-That ($rolledBack.Count -eq 0 -and $sibling.Count -eq 0 -and ($fixed -join ',') -eq '7') 'a rollback to an older engine releases nothing; a descendant of the held engine does'

Write-Host 'Settings: banked reset lock and contract'
$resetRoot = Join-Path $Scratch 'resets'
$null = New-Item -ItemType Directory -Force -Path $resetRoot
$account = [pscustomobject]@{ Provider = 'codex'; Name = 'alpha'; Home = (Join-Path $resetRoot 'codex-home'); Key = 'codex:alpha' }
$sha1 = [Security.Cryptography.SHA1]::Create()
try {
    $homeHash = -join ($sha1.ComputeHash([Text.Encoding]::UTF8.GetBytes(([string]$account.Home).ToLowerInvariant())) | Select-Object -First 8 | ForEach-Object { $_.ToString('x2') })
    $lockHash = -join ($sha1.ComputeHash([Text.Encoding]::UTF8.GetBytes(("reset $homeHash").ToLowerInvariant())) | Select-Object -First 10 | ForEach-Object { $_.ToString('x2') })
}
finally { $sha1.Dispose() }
$probeLock = {
    # Another process asks for the same machine-wide lock: it must not get it while this one runs.
    $code = "`$m = New-Object Threading.Mutex(`$false, 'Local\AgentQueueHostState-$lockHash'); if (`$m.WaitOne(600)) { 'free' } else { 'held' }"
    (Invoke-TestNative powershell.exe @('-NoProfile', '-Command', $code) -Seconds 30).Output.Trim()
}
$observed = @{ admission = ''; command = ''; arguments = $null }
$reply = Invoke-QueueBankedReset -Config @{} -Account $account -StateRoot $resetRoot -IssueNumber 12 -ConfirmAdmission { $observed.admission = & $probeLock; $true } -Invoker { param($acc, $arguments) $observed.command = & $probeLock; $observed.arguments = @($arguments); [pscustomobject]@{ outcome = 'reset'; limits = $null } }
$free = & $probeLock
Assert-That ($observed.admission -eq 'held' -and $observed.command -eq 'held' -and $free -eq 'free' -and $reply.outcome -eq 'reset') 'the admission check and the command run under one machine-wide lock per account home, released afterwards'
$keyIndex = [array]::IndexOf($observed.arguments, '--idempotency-key')
$again = $null
$null = Invoke-QueueBankedReset -Config @{} -Account $account -StateRoot $resetRoot -IssueNumber 12 -Invoker { param($acc, $arguments) $script:resetArgs2 = @($arguments); [pscustomobject]@{ outcome = 'reset'; limits = $null } }
$null = Invoke-QueueBankedReset -Config @{} -Account $account -StateRoot $resetRoot -IssueNumber 13 -Invoker { param($acc, $arguments) $script:resetArgs3 = @($arguments); [pscustomobject]@{ outcome = 'reset'; limits = $null } }
$key1 = $observed.arguments[$keyIndex + 1]; $key2 = $script:resetArgs2[[array]::IndexOf($script:resetArgs2, '--idempotency-key') + 1]; $key3 = $script:resetArgs3[[array]::IndexOf($script:resetArgs3, '--idempotency-key') + 1]
Assert-That ($keyIndex -ge 0 -and $key1 -eq $key2 -and $key1 -ne $key3 -and $key1 -match '^[0-9a-f]{16}$') 'the command gets an idempotency key, the same for retries of one task and account'
$rejected = Invoke-QueueBankedReset -Config @{} -Account $account -StateRoot $resetRoot -IssueNumber 14 -ConfirmAdmission { $false } -Invoker { throw 'must not run' }
Assert-That ($rejected.outcome -eq 'taskUnavailable') 'a task that is no longer admitted spends nothing'
$commandScript = Join-Path $resetRoot 'redeem.ps1'
[IO.File]::WriteAllText($commandScript, @'
param([Parameter(ValueFromRemainingArguments = $true)]$Rest)
$Rest -join ' ' | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'redeem-args.txt')
@{ outcome = 'reset'; limits = @{ rateLimits = @{ primary = @{ usedPercent = 10; windowDurationMins = 300 } } } } | ConvertTo-Json -Depth 6
'@, $utf8)
$viaCommand = Invoke-QueueBankedReset -Config @{ Resets = @{ RedeemCommand = @('powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $commandScript) } } -Account $account -StateRoot $resetRoot -IssueNumber 15
Assert-That ($viaCommand.outcome -eq 'reset' -and $null -ne $viaCommand.limits -and [IO.File]::ReadAllText((Join-Path $resetRoot 'redeem-args.txt')) -match '--idempotency-key [0-9a-f]{16}') 'a command that prints one (multi-line) JSON object as its whole stdout is understood'
$noisy = Join-Path $resetRoot 'noisy.ps1'
[IO.File]::WriteAllText($noisy, "Write-Output 'starting'`n'{ `"outcome`": `"reset`" }'", $utf8)
$noisyReply = try { $null = Invoke-QueueBankedReset -Config @{ Resets = @{ RedeemCommand = @('powershell.exe', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $noisy) } } -Account $account -StateRoot $resetRoot -IssueNumber 16; '' } catch { $_.Exception.Message }
Assert-That ($noisyReply -match 'exactly one JSON object') 'extra stdout lines are refused with a message that states the contract'

Write-Host 'Settings: the engine copy identity and the template'
$copyRoot = Join-Path $Scratch 'copies'
$null = New-Item -ItemType Directory -Force -Path $copyRoot
$templateProject = Join-Path $copyRoot 'project'
$templateEngine = Join-Path $copyRoot 'engine-checkout'
$null = New-Item -ItemType Directory -Force -Path (Join-Path $templateProject '.afkmode'), (Join-Path $templateProject 'tools\queue'), (Join-Path $templateEngine 'queue\tools\queue')
[IO.File]::WriteAllText((Join-Path $templateEngine 'queue\Launch-AgentQueue.ps1'), '# the checkout launcher', $utf8)
Copy-Item -LiteralPath (Join-Path $QueueDir '..\..\templates\Use-QueueEngine.ps1') -Destination (Join-Path $templateProject 'tools\queue')
[IO.File]::WriteAllText((Join-Path $templateProject '.afkmode\config.yml'), "queue:`n  Engine:`n    Checkout: '$templateEngine'`n", $utf8)
$copies = Join-Path $templateProject '.agent-run\engine'
$oldSha = 'a' * 40; $ownSha = 'b' * 40
foreach ($sha in $oldSha, $ownSha) { $null = New-Item -ItemType Directory -Force -Path (Join-Path $copies "$sha\tools\queue"); [IO.File]::WriteAllText((Join-Path $copies "$sha\Launch-AgentQueue.ps1"), "# copy $sha", $utf8) }
[IO.File]::WriteAllText((Join-Path $copies "$oldSha\engine-snapshot.json"), '{ "commit": "' + $oldSha + '", "hash": "x" }', $utf8)
[IO.File]::WriteAllText((Join-Path $copies "$ownSha\engine-snapshot.json"), '{ "source": "afkmode/queue", "commit": "' + $ownSha + '", "hash": "x" }', $utf8)
$templateProbe = Join-Path $copyRoot 'probe.ps1'
[IO.File]::WriteAllText($templateProbe, @'
param([string]$Project, [string]$Current)
$ErrorActionPreference = 'Stop'
. (Join-Path $Project 'tools\queue\Use-QueueEngine.ps1')
[IO.File]::WriteAllText((Join-Path $Project '.agent-run\engine\current'), $Current)
[ordered]@{ start = (Get-QueueEngineRootFolder); shim = (Get-QueueEngineDir) } | ConvertTo-Json -Compress
'@, $utf8)
$probeFor = { param([string]$Current) $r = Invoke-TestNative powershell.exe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $templateProbe, '-Project', $templateProject, '-Current', $Current) -Seconds 60
    try { $r.Output | ConvertFrom-Json } catch { [pscustomobject]@{ start = "error: $($r.Output)"; shim = '' } } }
$withOld = & $probeFor $oldSha
$withOwn = & $probeFor $ownSha
$checkoutQueue = Join-Path $templateEngine 'queue'
Assert-That ($withOld.start -eq $checkoutQueue -and $withOwn.start -eq $checkoutQueue) 'the start script always runs the launcher of the engine checkout, whatever copy is pinned'
Assert-That ($withOld.shim -eq (Join-Path $checkoutQueue 'tools\queue') -and $withOwn.shim -eq (Join-Path $copies "$ownSha\tools\queue")) 'a shim ignores a leftover copy without the engine identity and uses the running watcher''s own copy'
$fakeBin = Join-Path $copyRoot 'bin'
$null = New-Item -ItemType Directory -Force -Path $fakeBin
[IO.File]::WriteAllText((Join-Path $fakeBin 'afkmode.cmd'), "@echo off`r`necho a warning from afkmode 1>&2`r`necho { `"Engine`": { `"Checkout`": `"$($templateEngine.Replace('\', '/'))`" } }`r`nexit /b 0`r`n", [Text.Encoding]::ASCII)
$savedPath = $env:PATH
try {
    $env:PATH = $fakeBin + ';' + $env:PATH
    $withWarning = & $probeFor $ownSha
}
finally { $env:PATH = $savedPath }
Assert-That ($withWarning.start -eq $checkoutQueue) 'a warning on afkmode''s stderr is no part of the settings (Windows PowerShell 5.1 included)'

Write-Host 'Settings: promoting a pin'
$parseTokens = $null; $parseErrors = $null
$promote = [Management.Automation.Language.Parser]::ParseFile((Join-Path $QueueDir '..\..\Promote-AgentQueue.ps1'), [ref]$parseTokens, [ref]$parseErrors)
$pinFunction = $promote.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Set-QueueProfilePin' }, $true) | Select-Object -First 1
Invoke-Expression $pinFunction.Extent.Text
$yamlFile = Join-Path $root 'profile.yml'
$yaml = "# my profile`r`nother:`r`n  Engine:`r`n    Pin: `"keep-me`"`r`nqueue:`r`n  Engine:`r`n    Pin: `"old`"   # old pin`r`n    Checkout: x`r`n"
[IO.File]::WriteAllBytes($yamlFile, ([byte[]](0xEF, 0xBB, 0xBF)) + $utf8.GetBytes($yaml))
Set-QueueProfilePin -Path $yamlFile -Sha ('c' * 40)
$written = [IO.File]::ReadAllBytes($yamlFile)
$writtenText = $utf8.GetString($written, 3, $written.Length - 3)
Assert-That ($written[0] -eq 0xEF -and $written[1] -eq 0xBB -and $writtenText.Contains('Pin: "keep-me"') -and $writtenText.Contains('Pin: "' + ('c' * 40) + '"') -and -not $writtenText.Contains('"old"') -and
    $writtenText.Contains("`r`n") -and -not [regex]::IsMatch($writtenText, "(?<!`r)`n")) 'the pin under queue/Engine is rewritten; another Engine mapping, the BOM and the CRLF line endings are left alone'
