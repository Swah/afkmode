param([string]$QueueDir, [Parameter(Mandatory)][string]$Scratch)

# Offline checks of the opt-in Antigravity worker (AgentQueue.Antigravity.ps1, Invoke-AgentRunner.ps1
# -Runtime antigravity) with a stub agy. Dot-sourced by Test-AgentQueue.ps1 in the 'auth' part, the
# shortest, because the stub run starts a runner process.

Write-Host 'Antigravity worker (opt-in): Gemini quota ranking, credits-off guarded run (stub agy)'
$agyBucket = { param($window, $left) @{ window = $window; remaining_fraction = $left; reset_time = '2030-01-01T00:00:00Z' } }
$agyUsage = { param($weeklyLeft) @{ command = @{ data = @{ groups = @(
                    @{ name = 'Gemini Models'; buckets = @((& $agyBucket 'weekly' $weeklyLeft), (& $agyBucket '5h' 0.5)) },
                    @{ name = 'Claude and GPT models'; buckets = @((& $agyBucket 'weekly' 1.0), (& $agyBucket '5h' 1.0)) }) } } } | ConvertTo-Json -Depth 8 }
$agySpent = ConvertFrom-AgyUsageJson -Text (& $agyUsage 0.0)
$agyFull = ConvertFrom-AgyUsageJson -Text (& $agyUsage 0.9)
$gcfg = @{ AutoOrder = @('claude', 'codex'); Accounts = @(@{ Provider = 'antigravity'; Name = 'gemini' }) }
$gpick = { param($runner, $windows, $task = 'any')
    $root = Join-Path $Scratch ('agy-acct-' + [guid]::NewGuid().ToString('N').Substring(0, 6)); $null = New-Item -ItemType Directory -Force -Path $root
    $p = Select-QueueAgentAccount -Config $gcfg -RunRoot $root -RunnerAgent $runner -TaskAgent $task -Difficulty 'high' -QuotaReader { param($a) $windows }.GetNewClosure()
    if ($null -ne $p.Account) { '{0}/{1}' -f $p.Account.Key, $p.Tier } else { 'none: ' + ((@($p.Skipped) | ForEach-Object { $_.Reason }) -join '; ') } }
Assert-That ($agySpent.Weekly.UsedPercent -eq 100 -and $agySpent.FiveHour.UsedPercent -eq 50 -and
    (& $gpick 'auto' $agyFull) -like 'none:*' -and (& $gpick 'antigravity' $agySpent) -like 'none:*quota exhausted*' -and
    (& $gpick 'antigravity' $null) -like 'none:*usage windows unavailable*' -and
    (& $gpick 'auto' $agyFull 'antigravity') -eq 'antigravity:gemini/whole-task') 'an opted-in Antigravity worker needs verified Gemini quota headroom'

$agyHome = Join-Path $Scratch 'agy-worker'
$null = New-Item -ItemType Directory -Force -Path (Join-Path $agyHome 'gemini\antigravity-cli'), (Join-Path $agyHome 'work')
[IO.File]::WriteAllText((Join-Path $agyHome 'agy.cmd'), ('@node "%~dp0agy.js" %*' + "`r`n"))
[IO.File]::WriteAllText((Join-Path $agyHome 'agy.js'), @'
const fs = require('fs'), path = require('path');
const args = process.argv.slice(2), value = name => args[args.indexOf(name) + 1];
const fail = (code, why) => { console.error(why); process.exit(code); };
const message = JSON.parse(fs.readFileSync(0, 'utf8').split(/\r?\n/).filter(Boolean)[0]);
if (message.event !== 'user' || !String(message.message.content).includes('agy-fixture')) fail(11, 'prompt');
const settings = JSON.parse(fs.readFileSync(value('--settings'), 'utf8'));
const gitRule = settings.permissions.deny.map(rule => rule.match(/^command\(regex:\(\?i\)(.*)\)$/)).find(Boolean);
if (settings.useG1Credits !== false || !gitRule || !new RegExp(gitRule[1], 'i').test('git -C . commit -am x')) fail(12, 'settings');
if (!args.includes('--sandbox') || args.includes('--dangerously-skip-permissions') || settings.toolPermission !== 'proceed-in-sandbox') fail(15, 'sandbox');
if (value('--model') !== 'gemini-4-hydrogen-medium' || process.env.GEMINI_API_KEY) fail(13, 'model or key');
const hooks = fs.readFileSync(path.join(process.cwd(), '.agents', 'hooks.json'), 'utf8');
if (!/godot-launch-hook\.js.*--antigravity/.test(hooks) || !process.env.AGENT_QUEUE_DENIED_PATHS.includes('.agents/hooks.json')) fail(14, 'guard');
console.log(JSON.stringify({ event: 'init', conversation_id: 'c1', init: { model: value('--model') } }));
console.log(JSON.stringify({ event: 'result', result: { conversation_id: 'c1', status: 'SUCCESS', response: '{}',
  structured_output: { status: 'completed', summary: 'agy fixture' },
  usage: { input_tokens: 30, cache_read_tokens: 10, output_tokens: 4, thinking_tokens: 2 } } }));
'@)
[IO.File]::WriteAllText((Join-Path $agyHome 'prompt.md'), 'agy-fixture')
$agyEnv = @{ AGY_CLI_PATH = (Join-Path $agyHome 'agy.cmd'); AGENT_QUEUE_AGY_GEMINI_ROOT = (Join-Path $agyHome 'gemini'); GEMINI_API_KEY = 'must-not-reach-agy' }
$agyPrevious = @{}
foreach ($name in $agyEnv.Keys) { $agyPrevious[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $agyEnv[$name]) }
# One runner launch (about 4 s); the refusals run the same preflight in process.
$agyRefusal = { try { Assert-AgyWorkerProfile -Cli $agyEnv.AGY_CLI_PATH -WorkingDirectory (Join-Path $agyHome 'work'); '' } catch { $_.Exception.Message } }
$agySettings = Join-Path $agyHome 'gemini\antigravity-cli\settings.json'
try {
    [IO.File]::WriteAllText($agySettings, '{}')
    $agyRes = Invoke-TestNative -File 'powershell.exe' -Seconds 60 -Arguments @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $QueueDir 'Invoke-AgentRunner.ps1'),
        '-Runtime', 'antigravity', '-RepoRoot', (Join-Path $agyHome 'work'), '-PromptPath', (Join-Path $agyHome 'prompt.md'), '-SchemaPath', (Join-Path $QueueDir 'task-result.schema.json'),
        '-Model', 'gemini-4-hydrogen-medium', '-MaxMinutes', '1', '-ResultPath', (Join-Path $agyHome 'ok\result.json'),
        '-EventsPath', (Join-Path $agyHome 'ok\events.jsonl'), '-StderrPath', (Join-Path $agyHome 'ok\stderr.log'))
    $agyHookRemoved = -not (Test-Path -LiteralPath (Join-Path $agyHome 'work\.agents'))
    [IO.File]::WriteAllText($agySettings, '{"useG1Credits": true}')
    $agyPaid = & $agyRefusal
    [IO.File]::WriteAllText($agySettings, '{}')
    $mcpDir = New-Item -ItemType Directory -Path (Join-Path $agyHome 'work\_agents')
    [IO.File]::WriteAllText((Join-Path $mcpDir.FullName 'mcp_config.json'), '{"mcpServers":{"fixture":{"command":"unused"}}}')
    $agyMcp = & $agyRefusal
}
finally { foreach ($name in $agyEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $agyPrevious[$name]) } }
$agyResult = Join-Path $agyHome 'ok\result.json'
$agySummary = if (Test-Path -LiteralPath $agyResult) { (Get-Content -Raw -LiteralPath $agyResult | ConvertFrom-Json).summary } else { '' }
$agyTokens = Get-QueueRunUsage -EventsPath (Join-Path $agyHome 'ok\events.jsonl')
Assert-That ($agySummary -eq 'agy fixture' -and $agyHookRemoved -and $agyTokens.input -eq 30 -and
    $agyTokens.cached -eq 10 -and $agyTokens.output -eq 4 -and $agyTokens.reasoning -eq 2 -and
    $agyPaid -match 'useG1Credits') 'a guarded, credits-off Antigravity run returns its result and usage and removes the temporary hook, while enabled AI credits refuse it'
Assert-That ($agyMcp -match 'MCP server definitions') 'an Antigravity worker refuses workspace MCP servers before the CLI can start them'
if ($agySummary -ne 'agy fixture') { Write-Host $agyRes.Output }
