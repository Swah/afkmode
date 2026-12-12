# Offline console fixtures. Pass -RunnerScratch with a fresh worktree scratch path
# to also exercise the real runner with a local CLI stub.
param([string]$RunnerScratch = '')

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AgentQueue.Display.ps1')

$start = [datetime]::UtcNow
$schema = @{ required = @('status', 'summary') } | ConvertTo-Json | ConvertFrom-Json

function Assert-Display {
    param($Actual, [string[]]$Expected)
    $actualLines = @($Actual | ForEach-Object { $_.ToString() })
    if ($actualLines.Count -ne $Expected.Count -or ($actualLines -join '\n') -cne ($Expected -join '\n')) {
        throw ("Expected [{0}], got [{1}]" -f ($Expected -join ' | '), ($actualLines -join ' | '))
    }
}

function Feed-Event {
    param($Display, [int]$Seconds, [string]$Json)
    Show-QueueProviderEvent $Display ($Json | ConvertFrom-Json) ($start.AddSeconds($Seconds))
}

$claude = New-QueueDisplay 'Claude' $schema $start
$claude.PublicReasoning = $true
$assistant = '{"type":"assistant","uuid":"first","thinking_display":"summarized","message":{"content":[{"type":"thinking","thinking":"Check the slot log first."},{"type":"text","text":"I found the duplicate output."}]}}'
$output = & {
    Feed-Event $claude 1 $assistant
    Feed-Event $claude 2 $assistant
    Feed-Event $claude 3 '{"type":"assistant","thinking_display":"full","message":{"content":[{"type":"thinking","thinking":"PRIVATE"},{"type":"redacted_thinking","data":"PRIVATE"}]}}'
    foreach ($time in 10..40) {
        Feed-Event $claude $time '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"path":"secret.txt"}},{"type":"tool_use","name":"Edit"},{"type":"tool_use","name":"PowerShell","input":{"command":"powershell -File tools/queue/Test-AgentQueue.ps1"}}]}}'
    }
    Show-QueueActivity $claude ($start.AddSeconds(46))
    Show-QueueActivity $claude ($start.AddSeconds(48))
    Feed-Event $claude 49 '{"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":"Permission denied by the launch guard."}]}}'
} 6>&1
Assert-Display $output @('[Claude reasoning] Check the slot log first.', 'I found the duplicate output.',
    '[Activity] Validation tool activity.', '[Claude tool error] Permission denied by the launch guard.')
$output | ForEach-Object { Write-Host $_ }

$codex = New-QueueDisplay 'Codex' $schema $start
$codex.PublicReasoning = $true
$codex.CodexItemTextIsPublic = $true
$output = & {
    Feed-Event $codex 0 '{"type":"error","message":"`--dangerously-bypass-hook-trust` is enabled. Enabled hooks may run without review for this invocation."}'
    Feed-Event $codex 1 '{"type":"item.updated","item":{"type":"reasoning","id":"item_1","text":"Compare the logs."}}'
    Feed-Event $codex 2 '{"type":"item.completed","item":{"type":"reasoning","id":"item_1","text":"Compare the logs.\nThen inspect the wrapper."}}'
    Feed-Event $codex 3 '{"type":"response_item","payload":{"type":"reasoning","id":"rs_1","summary":[{"type":"summary_text","text":"Compare the logs.\nThen inspect the wrapper."},{"type":"summary_text","text":"Keep  the spacing.\nKeep the line break."}],"text":"PRIVATE"}}'
    Feed-Event $codex 4 '{"type":"response_item","payload":{"type":"reasoning","content":[{"type":"reasoning_text","text":"PRIVATE"}],"text":"PRIVATE"}}'
    Feed-Event $codex 5 '{"type":"item.completed","item":{"type":"agent_message","text":"The slot viewer is the second renderer."}}'
    Feed-Event $codex 6 '{"type":"item.completed","item":{"type":"agent_message","text":"{\"status\":\"completed\",\"summary\":\"Premature handoff.\"}"}}'
    foreach ($time in 10..50) {
        Feed-Event $codex $time '{"type":"item.started","item":{"type":"command_execution","command":"Get-Content raw.log -Tail 30"}}'
    }
    Feed-Event $codex 51 '{"type":"item.completed","item":{"type":"command_execution","exit_code":0,"aggregated_output":"RAW TOOL PAYLOAD"}}'
    Feed-Event $codex 51 '{"type":"item.completed","item":{"type":"command_execution","exit_code":1,"aggregated_output":"RAW TOOL PAYLOAD"}}'
    Feed-Event $codex 51 '{"type":"item.completed","item":{"type":"command_execution","exit_code":1,"aggregated_output":"RAW TOOL PAYLOAD"}}'
    Feed-Event $codex 51 '{"type":"item.completed","item":{"type":"command_execution","exit_code":2,"aggregated_output":"RAW TOOL PAYLOAD"}}'
    Feed-Event $codex 52 '{"type":"turn.failed","error":{"message":"Provider refused the request."}}'
    Feed-Event $codex 53 '{"type":"error","message":"Provider refused the request."}'
    Feed-Event $codex 53 '{"type":"response_item","payload":{"type":"reasoning","summary":[{"type":"reasoning_text","text":"PRIVATE"}]}}'
} 6>&1
Assert-Display $output @('[Codex reasoning] Compare the logs.', '[Codex reasoning] Then inspect the wrapper.',
    "[Codex reasoning] Keep  the spacing.`nKeep the line break.",
    'The slot viewer is the second renderer.', '[Activity] Command-line tool activity.',
    '[Codex tool error] Command exited with code 1. See events.jsonl.',
    '[Codex tool error] Command exited with code 2. See events.jsonl.', '[Codex error] Provider refused the request.')
if (-not $codex.UnrecognizedSummary) { throw 'Codex did not flag an unsupported summary payload.' }
$output | ForEach-Object { Write-Host $_ }

$codex = New-QueueDisplay 'Codex' $schema $start
$codex.PublicReasoning = $true
$codex.CodexItemTextIsPublic = $true
$flat = '{"type":"item.completed","item":{"type":"reasoning","id":"item_2","text":"First part.\n\nSecond part."}}'
$parts = '{"type":"response_item","payload":{"type":"reasoning","id":"rs_2","summary":[{"type":"summary_text","text":"First part."},{"type":"summary_text","text":"Second part."}]}}'
$output = & {
    Feed-Event $codex 1 $parts
    Feed-Event $codex 2 $flat
    Feed-Event $codex 3 '{"type":"turn.started"}'
    Feed-Event $codex 4 $flat
    Feed-Event $codex 5 $parts
} 6>&1
Assert-Display $output @('[Codex reasoning] First part.', '[Codex reasoning] Second part.', "[Codex reasoning] First part.`n`nSecond part.")

$codex = New-QueueDisplay 'Codex' $schema $start
$codex.PublicReasoning = $true
$codex.CodexItemTextIsPublic = $true
$output = & {
    Feed-Event $codex 1 '{"type":"item.completed","item":{"type":"reasoning","id":"short","text":"Check"}}'
    Feed-Event $codex 2 '{"type":"item.completed","item":{"type":"reasoning","id":"long","text":"Check the data."}}'
    Feed-Event $codex 3 '{"type":"response_item","payload":{"type":"reasoning","id":"mirror","summary":[{"type":"summary_text","text":"Check the data."}]}}'
} 6>&1
Assert-Display $output @('[Codex reasoning] Check', '[Codex reasoning] Check the data.')
$output = & {
    Feed-Event $codex 4 '{"type":"response_item","payload":{"type":"reasoning","id":"short","summary":[{"type":"summary_text","text":"Check the data."}]}}'
} 6>&1
Assert-Display $output @('[Codex reasoning]  the data.')

$qwen = New-QueueDisplay 'Qwen' $schema $start
$output = & {
    Feed-Event $qwen 1 '{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"PRIVATE"},{"type":"text","text":"I checked the exit code."}]}}'
    Show-QueueActivity $qwen ($start.AddSeconds(46))
    Show-QueueActivity $qwen ($start.AddSeconds(92))
} 6>&1
Assert-Display $output @('I checked the exit code.', '[Activity] Waiting for an agent update.')
if ($qwen.SawReasoning) { throw 'Qwen unexpectedly exposed reasoning.' }

# The runner's rejected-setting matcher: each diagnostic names exactly the setting
# the CLI rejected, whether the name comes first, value first, or is followed by "for ...".
$runnerAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot 'Invoke-AgentRunner.ps1'), [ref]$null, [ref]$null)
$matcher = $runnerAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-RejectedCodexSummarySetting' }, $true)
. ([scriptblock]::Create($matcher.Extent.Text))
$summarySettings = @('model_reasoning_summary="detailed"', 'hide_agent_reasoning=false', 'show_raw_agent_reasoning=false')
foreach ($case in @(
        @('unsupported setting "show_raw_agent_reasoning" for this model', 'show_raw_agent_reasoning'),
        @('unknown field "hide_agent_reasoning" for this configuration', 'hide_agent_reasoning'),
        @('invalid value "detailed" for "model_reasoning_summary"', 'model_reasoning_summary'),
        @('invalid value "hide_agent_reasoning" for "model_reasoning_summary"', 'model_reasoning_summary'),
        @('invalid value "detailed" for "model_reasoning_summary", expected one of `hide_agent_reasoning`, `show_raw_agent_reasoning`', 'model_reasoning_summary'),
        @('unknown field `hide_agent_reasoning`, expected one of `model_reasoning_summary`, `show_raw_agent_reasoning`', 'hide_agent_reasoning'),
        @('Error: unsupported setting show_raw_agent_reasoning', 'show_raw_agent_reasoning'),
        @('unsupported value "detailed" for model_reasoning_summary', 'model_reasoning_summary'),
        @('unrecognized configuration key `hide_agent_reasoning`', 'hide_agent_reasoning'),
        @('hide_agent_reasoning is not supported', 'hide_agent_reasoning'),
        @('Starting the session; nothing was rejected', ''))) {
    $found = @(Get-RejectedCodexSummarySetting -Diagnostics $case[0] -Settings $summarySettings | ForEach-Object { $_.Split('=')[0] }) -join ','
    if ($found -ne $case[1]) { throw "Matcher: '$($case[0])' gave '$found', expected '$($case[1])'." }
}
$output | ForEach-Object { Write-Host $_ }
Write-Host 'Queue display fixtures passed.'

if (-not $RunnerScratch) { return }
$scratch = [IO.Path]::GetFullPath($RunnerScratch)
$null = New-Item -ItemType Directory -Path $scratch
[IO.File]::WriteAllText((Join-Path $scratch 'codex.cmd'), ('@node "%~dp0codex.js" %*' + "`r`n"))
[IO.File]::WriteAllText((Join-Path $scratch 'codex.js'), @'
const fs = require('fs');
const args = process.argv.slice(2);
const prompt = fs.readFileSync(0, 'utf8');
const emit = (type, fields) => console.log(JSON.stringify({type, ...fields}));
if (prompt.endsWith('preflight-fixture')) {
    const backend = process.env.AGENT_QUEUE_WINDOWS_SANDBOX;
    if (process.env.AGENT_QUEUE_AGENT !== '1' || !args.includes('windows.sandbox="' + backend + '"')) process.exit(2);
    const match = prompt.match(/New-Item -ItemType File -Path '([^']+)'/);
    if (match) {
        fs.writeFileSync(match[1], 'probe');
        fs.unlinkSync(match[1]);
        emit('item.completed', {item: {type: 'command_execution', command: 'create/delete ' + match[1], exit_code: 0, aggregated_output: 'QUEUE_WRITE_ACCESS_OK'}});
    }
    fs.writeFileSync(args[args.indexOf('--output-last-message') + 1], JSON.stringify({status: 'completed', summary: match ? 'preflight' : 'restricted'}));
    process.exit(0);
}
if (prompt === 'auth') {
    console.log('Ordinary startup chatter');
    console.log('Error: authentication required');
    console.log('Error: sign in from a terminal');
    console.log('Error: authentication required');
    process.exit(7);
}
const summary = args.includes('model_reasoning_summary="detailed"');
const rawDisabled = args.includes('show_raw_agent_reasoning=false');
const summaryVisible = args.includes('hide_agent_reasoning=false');
if (prompt === 'value-first') {
    if (!rawDisabled || !summaryVisible) process.exit(92);
    if (summary) {
        console.error('invalid value "detailed" for "model_reasoning_summary", expected one of `hide_agent_reasoning`, `show_raw_agent_reasoning`');
        console.error('invalid value "hide_agent_reasoning" for "model_reasoning_summary"');
        process.exit(4);
    }
    emit('thread.started', {thread_id: 'value-first-fixture'});
    emit('item.completed', {item: {type: 'agent_message', text: 'Both other summary settings survived the retry.'}});
    fs.writeFileSync(args[args.indexOf('--output-last-message') + 1], JSON.stringify({status: 'completed', summary: 'Confirmed result.'}));
    process.exit(0);
}
if (!summary) process.exit(90);
if (summaryVisible) {
    if (!rawDisabled) process.exit(91);
    console.error('unknown field `hide_agent_reasoning`, expected one of `model_reasoning_summary`, `show_raw_agent_reasoning`');
    emit('error', {message: 'First launch diagnostic'});
    process.exit(2);
}
if (rawDisabled) {
    console.log('Error: unsupported setting show_raw_agent_reasoning');
    console.error('Second launch diagnostic');
    process.exit(3);
}
emit('thread.started', {thread_id: 'fixture'});
emit('item.completed', {item: {type: 'reasoning', text: 'PRIVATE_RAW'}});
emit('response_item', {payload: {type: 'reasoning', summary: [{type: 'summary_text', text: 'I checked the retry arguments.'}]}});
emit('item.completed', {item: {type: 'agent_message', text: 'The summary setting survived both retries.'}});
fs.writeFileSync(args[args.indexOf('--output-last-message') + 1], JSON.stringify({status: 'completed', summary: 'Confirmed result.'}));
'@)
$previous = $env:CODEX_CLI_PATH
$previousSandbox = $env:AGENT_QUEUE_WINDOWS_SANDBOX
try {
    $env:CODEX_CLI_PATH = Join-Path $scratch 'codex.cmd'
    foreach ($mode in @('retry', 'value-first', 'auth')) {
        $run = @{
            Runtime = 'codex'; RepoRoot = $scratch; ReadOnly = $true; MaxMinutes = 1
            PromptPath = Join-Path $scratch "$mode.txt"
            SchemaPath = Join-Path $PSScriptRoot 'task-result.schema.json'
            EventsPath = Join-Path $scratch "$mode.events.jsonl"
            StderrPath = Join-Path $scratch "$mode.stderr.log"
            ResultPath = Join-Path $scratch "$mode.result.json"
        }
        [IO.File]::WriteAllText($run.PromptPath, $mode)
        $output = @(& (Join-Path $PSScriptRoot 'Invoke-AgentRunner.ps1') @run 6>&1)
        $lines = @($output[0..($output.Count - 2)] | ForEach-Object { $_.ToString() })
        $events = [IO.File]::ReadAllText($run.EventsPath)
        if ($mode -eq 'auth') {
            if ($output[-1].ExitCode -ne 7 -or (Test-Path -LiteralPath $run.ResultPath) -or
                @($lines | Where-Object { $_ -ceq '[Codex error] authentication required' }).Count -ne 1 -or
                '[Codex error] sign in from a terminal' -cnotin $lines -or $lines -match 'Ordinary startup chatter' -or
                $events -notmatch 'Ordinary startup chatter') { throw 'The plaintext error or raw stdout was mishandled.' }
            continue
        }
        $stderr = [IO.File]::ReadAllText($run.StderrPath)
        $result = Get-Content -LiteralPath $run.ResultPath -Raw | ConvertFrom-Json
        if ($mode -eq 'value-first') {
            if ($output[-1].ExitCode -ne 0 -or $result.summary -cne 'Confirmed result.' -or
                @($lines | Where-Object { $_ -like '[[]Codex] This CLI rejected *' }).Count -ne 1 -or
                '[Codex] This CLI rejected model_reasoning_summary. Removing rejected display settings.' -cnotin $lines -or
                'Both other summary settings survived the retry.' -cnotin $lines -or
                $stderr -notmatch 'invalid value "detailed" for "model_reasoning_summary"') {
                throw "Codex value-first retry failed. Console: $($lines -join ' | ')"
            }
            continue
        }
        if ($output[-1].ExitCode -ne 0 -or $result.summary -cne 'Confirmed result.' -or
            @($lines | Where-Object { $_ -like '[[]Codex] This CLI rejected *' }).Count -ne 2 -or
            '[Codex reasoning] I checked the retry arguments.' -cnotin $lines -or
            'The summary setting survived both retries.' -cnotin $lines -or $lines -match 'PRIVATE_RAW' -or
            $events -notmatch 'First launch diagnostic' -or $events -notmatch 'unsupported setting show_raw_agent_reasoning' -or
            $events -notmatch 'PRIVATE_RAW' -or $stderr -notmatch 'unknown field' -or $stderr -notmatch 'Second launch diagnostic') {
            throw "Codex compatibility retry failed. Console: $($lines -join ' | ')"
        }
    }
    foreach ($mode in @('implement-elevated', 'implement-unelevated', 'readonly', 'noedits')) {
        $env:AGENT_QUEUE_WINDOWS_SANDBOX = if ($mode -eq 'implement-elevated') { 'elevated' } else { 'unelevated' }
        $run = @{
            Runtime = 'codex'; RepoRoot = $scratch; ReadOnly = ($mode -eq 'readonly'); NoEdits = ($mode -eq 'noedits'); MaxMinutes = 1
            PromptPath = Join-Path $scratch "$mode.txt"; SchemaPath = Join-Path $PSScriptRoot 'task-result.schema.json'
            EventsPath = Join-Path $scratch "$mode.events.jsonl"; StderrPath = Join-Path $scratch "$mode.stderr.log"; ResultPath = Join-Path $scratch "$mode.result.json"
        }
        [IO.File]::WriteAllText($run.PromptPath, 'preflight-fixture')
        $out = @(& (Join-Path $PSScriptRoot 'Invoke-AgentRunner.ps1') @run 6>&1)[-1]
        $p = $out.Permissions
        if ($out.ExitCode -ne 0 -or $p.windows_sandbox -ne $env:AGENT_QUEUE_WINDOWS_SANDBOX) { throw "Incorrect worker backend for $mode." }
        if ($mode -like 'implement-*') {
            if (-not $p.preflight_required -or -not $p.verified -or $p.requested_sandbox -ne 'workspace-write') { throw 'Implementation did not verify its worker probe.' }
        }
        elseif ($p.preflight_required -or $p.verified) { throw 'A read-only judgment or NoEdits reviewer received an implementation probe.' }
    }
}
finally {
    $env:CODEX_CLI_PATH = $previous
    $env:AGENT_QUEUE_WINDOWS_SANDBOX = $previousSandbox
}
Write-Host 'Queue runner fixtures passed.'
