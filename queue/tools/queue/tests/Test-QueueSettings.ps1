param([Parameter(Mandatory)][string]$QueueDir, [Parameter(Mandatory)][string]$Scratch)

# Offline checks of how the engine gets and guards its settings and of what it files upstream: one merge rule,
# the launcher's settings file hash, validation, the structured engine-repair issue, hold release by engine
# ancestry, the banked-reset idempotency and the pinned-copy identity. Dot-sourced by the fast suite's 'engine' group.

Write-Host 'Settings: one merge rule, a launcher file per run, validation'
$utf8 = [Text.UTF8Encoding]::new($false)
$root = Join-Path $Scratch 'settings'
$null = New-Item -ItemType Directory -Force -Path $root
$savedEnv = Set-QueueEnvironment @{ AGENT_QUEUE_CONFIG = $null; AGENT_QUEUE_CONFIG_JSON = $null; AGENT_QUEUE_CONFIG_JSON_ROOT = $null; AGENT_QUEUE_CONFIG_JSON_SHA256 = $null; AGENT_QUEUE_PROJECT_ROOT = $null }
try {
    # Mappings merge, lists and scalars replace, a null never overrides.
    $base = @{ GeminiReview = @{ Enabled = $false; TimeoutSeconds = 180 }; RunBudget = @{ Enabled = $true }; List = @(1, 2); Scalar = 'a'; Keep = 5 }
    $over = @{ GeminiReview = @{ Enabled = $true }; RunBudget = $null; List = @(3); Scalar = 'b' }
    $merged = Merge-QueueSettings -Base $base -Over $over
    Assert-That ($merged.GeminiReview.Enabled -eq $true -and $merged.GeminiReview.TimeoutSeconds -eq 180 -and $merged.RunBudget.Enabled -eq $true -and
        @($merged.List).Count -eq 1 -and $merged.List[0] -eq 3 -and $merged.Scalar -eq 'b' -and $merged.Keep -eq 5) 'mappings merge key by key, lists and scalars replace, and a null never overrides a default'

    $rootA = Join-Path $root 'rootA'
    $null = New-Item -ItemType Directory -Force -Path (Join-Path $rootA '.afkmode')
    [IO.File]::WriteAllText((Join-Path $rootA '.afkmode\config.yml'), "queue:`n  GitHubUser: from-afkmode-a`n", $utf8)
    $null = Start-QueueSettingsSession -ProjectRoot $rootA
    $sessionFile = [Environment]::GetEnvironmentVariable('AGENT_QUEUE_CONFIG_JSON')
    [IO.File]::WriteAllText($sessionFile, '{ "GitHubUser": "tampered" }', $utf8)
    $tamper = try { $null = Get-QueueResolvedSection -ProjectRoot $rootA; '' } catch { $_.Exception.Message }
    Assert-That ($tamper -match 'changed after the launcher wrote it') 'a settings file that no longer matches its hash is refused'
    Remove-QueueSettingsFile

    $check = { param([hashtable]$Section) try { Test-QueueSettings -Section $Section -ProjectRoot $rootA; '' } catch { $_.Exception.Message } }
    Assert-That ((& $check @{ Accounts = @(@{ Provider = 'claude'; Name = 'a'; Home = "~$([char]12)oo" }) }) -match 'control character') 'a control character in a setting is refused'
    Assert-That ((& $check @{ Gates = @(@{ Name = 'G'; Command = (Join-Path $rootA 'tools\check.py') }) }) -match 'queue\.Gates\.G\.Command') 'an absolute command under the project root is refused'
}
finally { $null = Set-QueueEnvironment $savedEnv; Remove-QueueSettingsFile }

Write-Host 'Settings: engine repairs file structured fields only'
$savedShared = Set-QueueEnvironment @{ AGENT_QUEUE_SHARED_STATE = $null }
$repairRoot = Join-Path $Scratch 'repairs'
$null = New-Item -ItemType Directory -Force -Path $repairRoot
$fileRepair = { param([string]$Signature)
    New-QueueRepairIssue -Repository 'owner/private-project' -StateRoot $repairRoot -Title 'Private project thing broke in a private way' -Body 'EVIDENCE-LINE-from-a-private-log src/internal/path' -Signature $Signature -Affected @(7, 8) `
        -Config @{ Repair = @{ Enabled = $true; MaxOpen = 20; EngineRepository = 'owner/engine-public' } } -RepairTarget 'engine' -RepairFile 'AgentQueue.Task.ps1' }
$issueOf = { param($Filed) Invoke-QueueInRepository -Repository $Filed.Repository -HomeRepository 'owner/private-project' -Action { Get-QueueIssue -Repository $Filed.Repository -Number $Filed.Number } }
$a = & $fileRepair 'map-proof:source:no-proof'
$issueA = & $issueOf $a
Assert-That ($a.State -eq 'filed' -and (([string]$issueA.title + [string]$issueA.body) -notmatch 'EVIDENCE-LINE|private|no-proof') -and $issueA.body -match 'Failure signature: `map-proof-[0-9a-f]{10}`') 'the upstream engine repair has no free text and no project repository by default: a class and signature hash, a generic title'
$loop = & $fileRepair 'loop:cat ~/bob/SecretGame/data/boss.json'
$issueLoop = & $issueOf $loop
Assert-That ($loop.State -eq 'filed' -and (([string]$issueLoop.title + [string]$issueLoop.body) -notmatch 'SecretGame|bob|boss|Users|cat') -and $issueLoop.body -match 'Failure signature: `loop-[0-9a-f]{10}`') 'a signature carrying a path publishes only the class and a hash: no path, command or user name in the title, body or marker'
$null = Set-QueueEnvironment $savedShared

Write-Host 'Settings: engine holds are released by ancestry only'
$shaRepo = Join-Path $Scratch 'sha-repo'
$null = New-Item -ItemType Directory -Force -Path $shaRepo
$gitSha = { $r = Invoke-TestNative git (@('-C', $shaRepo, '-c', 'user.name=t', '-c', 'user.email=t@t') + $args); if ($r.ExitCode -ne 0) { throw $r.Output }; $r.Output.Trim() }
$null = & $gitSha init -q -b main
$null = & $gitSha commit -q --allow-empty -m a; $shaA = & $gitSha rev-parse HEAD
$null = & $gitSha commit -q --allow-empty -m b; $shaB = & $gitSha rev-parse HEAD
$null = & $gitSha commit -q --allow-empty -m c; $shaC = & $gitSha rev-parse HEAD
function Get-QueueEngineCheckout { $shaRepo }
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
$snapshotNow = [pscustomobject]@{ commit = $shaC; hash = 'h' }
$fixed = @(& $pollHolds)
Assert-That ($rolledBack.Count -eq 0 -and ($fixed -join ',') -eq '7') 'a rollback to an older engine releases nothing; a descendant of the held engine does'

Write-Host 'Settings: banked reset idempotency'
$resetRoot = Join-Path $Scratch 'resets'
$null = New-Item -ItemType Directory -Force -Path $resetRoot
$account = [pscustomobject]@{ Provider = 'codex'; Name = 'alpha'; Home = (Join-Path $resetRoot 'codex-home'); Key = 'codex:alpha' }
$resetKey = { param([int]$Issue) $script:resetArgs = @()
    $null = Invoke-QueueBankedReset -Config @{} -Account $account -StateRoot $resetRoot -IssueNumber $Issue -Invoker { param($acc, $arguments) $script:resetArgs = @($arguments); [pscustomobject]@{ outcome = 'reset'; limits = $null } }
    $script:resetArgs[[array]::IndexOf($script:resetArgs, '--idempotency-key') + 1] }
$key1 = & $resetKey 12; $key2 = & $resetKey 12; $key3 = & $resetKey 13
$rejected = Invoke-QueueBankedReset -Config @{} -Account $account -StateRoot $resetRoot -IssueNumber 14 -ConfirmAdmission { $false } -Invoker { throw 'must not run' }
Assert-That ($key1 -match '^[0-9a-f]{16}$' -and $key1 -eq $key2 -and $key1 -ne $key3 -and $rejected.outcome -eq 'taskUnavailable') 'a reset is spent once per task and account (retries share an idempotency key), and not at all for a task no longer admitted'

Write-Host 'Settings: the engine copy identity'
$copyRoot = Join-Path $Scratch 'copies'
$templateProject = Join-Path $copyRoot 'project'
$templateEngine = Join-Path $copyRoot 'engine-checkout'
$null = New-Item -ItemType Directory -Force -Path (Join-Path $templateProject '.afkmode'), (Join-Path $templateProject 'tools\queue'), (Join-Path $templateEngine 'queue\tools\queue')
[IO.File]::WriteAllText((Join-Path $templateEngine 'queue\Launch-AgentQueue.ps1'), '# the checkout launcher', $utf8)
Copy-Item -LiteralPath (Join-Path $QueueDir '..\..\templates\Use-QueueEngine.ps1') -Destination (Join-Path $templateProject 'tools\queue')
[IO.File]::WriteAllText((Join-Path $templateProject '.afkmode\config.yml'), "queue:`n  Engine:`n    Checkout: '$templateEngine'`n", $utf8)
$copies = Join-Path $templateProject '.agent-run\engine'
$oldSha = 'a' * 40
$null = New-Item -ItemType Directory -Force -Path (Join-Path $copies "$oldSha\tools\queue")
[IO.File]::WriteAllText((Join-Path $copies "$oldSha\Launch-AgentQueue.ps1"), "# copy $oldSha", $utf8)
[IO.File]::WriteAllText((Join-Path $copies "$oldSha\engine-snapshot.json"), '{ "commit": "' + $oldSha + '", "hash": "x" }', $utf8)
[IO.File]::WriteAllText((Join-Path $copies 'current'), $oldSha)
$templateProbe = Join-Path $copyRoot 'probe.ps1'
[IO.File]::WriteAllText($templateProbe, @'
param([string]$Project)
$ErrorActionPreference = 'Stop'
. (Join-Path $Project 'tools\queue\Use-QueueEngine.ps1')
[ordered]@{ start = (Get-QueueEngineRootFolder); shim = (Get-QueueEngineDir) } | ConvertTo-Json -Compress
'@, $utf8)
$r = Invoke-TestNative powershell.exe @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $templateProbe, '-Project', $templateProject) -Seconds 60
$withOld = try { $r.Output | ConvertFrom-Json } catch { [pscustomobject]@{ start = "error: $($r.Output)"; shim = '' } }
$checkoutQueue = Join-Path $templateEngine 'queue'
Assert-That ($withOld.start -eq $checkoutQueue -and $withOld.shim -eq (Join-Path $checkoutQueue 'tools\queue')) 'the start script runs the checkout launcher, and a shim ignores a pinned copy without the engine identity'
