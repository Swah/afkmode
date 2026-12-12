'use strict';
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const { join } = require('node:path');
// The project's own refusal of a launcher and its guidance come from the environment (Project settings).
process.env.AGENT_QUEUE_REFUSED_COMMANDS = String.raw`(?i)launch\s+[^"]+\.cmd`;
process.env.AGENT_QUEUE_LAUNCH_GUIDANCE = 'Use the project wrapper for unattended checks.';
const { unsafeLaunch, REASON } = require('./godot-launch-policy.js');
assert(REASON.endsWith('Use the project wrapper for unattended checks.'), 'the refusal carries the configured guidance');
const plain = spawnSync(process.execPath, ['-e', "const {REASON}=require('./godot-launch-policy.js');process.stdout.write(REASON)"], { cwd: __dirname, encoding: 'utf8', env: { ...process.env, AGENT_QUEUE_LAUNCH_GUIDANCE: '' } });
assert(/--headless --audio-driver Dummy/.test(plain.stdout) && !/\.ps1/.test(plain.stdout), 'without guidance the refusal text is generic');
const none = spawnSync(process.execPath, ['-e', "const {unsafeLaunch}=require('./godot-launch-policy.js');process.stdout.write(String(unsafeLaunch('cmd /c \"Launch Example.cmd\"')))"], { cwd: __dirname, encoding: 'utf8', env: { ...process.env, AGENT_QUEUE_REFUSED_COMMANDS: '' } });
assert.equal(none.stdout, 'false', 'with no RefusedCommands no launcher name is refused by the engine');

for (const command of [
  'tools/editor/godot/Godot_v4.1-stable_win64_console.exe --path . res://scenes/main.tscn',
  'powershell -File tools/godot.ps1 res://tests/smoke.gd',
  'godot --minimized res://scenes/main.tscn',
  'godot --headless --display-driver windows',
  'godot --headless --display-driver=windows',
  'godot -- --headless',
  'godot "--" "--headless"',
  'godot --headless; godot res://scenes/main.tscn',
  'powershell -Command "godot --headless; godot res://scenes/main.tscn"',
  'Get-Content CLAUDE.md; godot res://scenes/main.tscn',
  'godot --headless | godot res://scenes/main.tscn',
  'godot --HEADLESS res://scenes/main.tscn',
  'cmd /c "Launch Example.cmd"',
  'Get-Content CLAUDE.md; cmd /c "Launch Example.cmd"',
]) assert(unsafeLaunch(command), `must refuse: ${command}`);

for (const command of [
  'tools/editor/godot/Godot_v4.1-stable_win64_console.exe --path . --headless --editor --import',
  'godot --headless --export-release "Web" build/web/index.html',
  'powershell -File tools/godot.ps1 --headless --audio-driver Dummy --script res://tests/smoke.gd',
  'godot --headless res://scenes/main.tscn -- --lang=en',
  'Get-Content tools/godot.ps1',
  'rg godot tools',
  "rg -n 'CreateNoWindow|Start-Process|headless' tools/godot.ps1",
  'Get-Content "tools/godot.ps1"',
]) assert(!unsafeLaunch(command), `must permit: ${command}`);

for (const tool of ['Bash', 'PowerShell', 'exec_command', 'run_shell_command', 'exec']) {
  const input = tool === 'exec' ? { code: 'await tools.exec_command({cmd:"godot res://scenes/main.tscn"})' }
    : { command: 'godot res://scenes/main.tscn' };
  const result = spawnSync(process.execPath, [join(__dirname, 'godot-launch-hook.js')], {
    input: JSON.stringify({ hook_event_name: 'PreToolUse', tool_name: tool, tool_input: input }),
    encoding: 'utf8', windowsHide: true, env: { ...process.env, AGENT_QUEUE_DENIED_PATHS: '[]' },
  });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(JSON.parse(result.stdout).hookSpecificOutput.permissionDecision, 'deny');
}
// Antigravity (agy hook protocol): an unsafe launch, the host's git and GitHub commands (its session deny
// rules match literally on Windows) and an unreadable call are refused with its deny decision; read-only git passes.
const agyCall = (command, bypass = false) => JSON.stringify({
  hookEventName: 'PreToolUse', toolCall: { name: 'run_command', args: { CommandLine: command, BypassSandbox: bypass } },
});
for (const [input, refused] of [[agyCall('godot res://scenes/main.tscn'), true], [agyCall('git commit -am probe'), true],
  [agyCall('git -C . push origin HEAD'), true], [agyCall('powershell -Command "gh pr create --fill"'), true], ['invalid JSON', true],
  [agyCall('git status', true), true],
  [agyCall('git status --short; git diff --stat; git log -1 --grep commit'), false]]) {
  const agy = spawnSync(process.execPath, [join(__dirname, 'godot-launch-hook.js'), '--antigravity'], {
    input, encoding: 'utf8', windowsHide: true, env: { ...process.env, AGENT_QUEUE_DENIED_PATHS: '[]' },
  });
  assert.equal(refused ? JSON.parse(agy.stdout).decision : agy.stdout, refused ? 'deny' : '', `${input} ${agy.stderr}`);
}
const broken = spawnSync(process.execPath, [join(__dirname, 'godot-launch-hook.js')], {
  input: 'invalid JSON', encoding: 'utf8', windowsHide: true, env: { ...process.env, AGENT_QUEUE_DENIED_PATHS: '[]' },
});
assert.equal(broken.status, 2);
const edit = spawnSync(process.execPath, [join(__dirname, 'godot-launch-hook.js')], {
  input: JSON.stringify({ tool_name: 'apply_patch', tool_input: { command: 'godot res://scenes/main.tscn' } }),
  encoding: 'utf8', windowsHide: true, env: { ...process.env, AGENT_QUEUE_DENIED_PATHS: '[]' },
});
assert.equal(edit.status, 0);
assert.equal(edit.stdout, '');
console.log('PASS: native launch refusals, safe headless/browser routes, agent hook payloads and malformed-input failure');
