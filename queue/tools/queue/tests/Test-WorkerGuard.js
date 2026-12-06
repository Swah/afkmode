'use strict';
// Offline cases for the worker guard's denied paths and a project that refuses every engine launch
// (a project's RefusedCommands). Run by
// Test-AgentQueue.ps1; prints one line per mismatch and exits 1 on any.
const path = require('path');
const { spawnSync } = require('child_process');

// A project's RefusedCommands: no game engine or launcher at all.
const REFUSED = String.raw`(?i)(?:^|[\s'"` + '`' + String.raw`\\/&(])(?:godot[\w.-]*|launch\s+[\w ]+\.cmd)(?=[\s'"` + '`' + String.raw`]|$)`;
process.env.AGENT_QUEUE_REFUSED_COMMANDS = REFUSED;
const { decide, REASON, PATH_REASON } = require('../godot-launch-policy.js');

const denied = ['C:\\Users\\example\\ProjRepo\\config','C:\\Users\\example\\private-notes', 'C:\\Users\\example\\Proj'];
const cases = [
  // Game engines and launchers are never run by a worker, headless or not.
  [{ tool_name: 'Bash', tool_input: { command: 'godot --headless --path .' } }, 'godot'],
  [{ tool_name: 'PowerShell', tool_input: { command: 'tools\\godot.ps1 --editor' } }, 'godot'],
  [{ tool_name: 'Bash', tool_input: { command: 'echo hi; Godot_v4.1-stable_win64.exe --headless' } }, 'godot'],
  [{ tool_name: 'Bash', tool_input: { command: '"C:\\example\\Godot\\godot.exe" --import' } }, 'godot'],
  [{ tool_name: 'mcp__shell__exec_command', tool_input: { cmd: 'cmd /c "Launch Example.cmd"' } }, 'godot'],
  // Searching text that mentions the engine is fine; so is file data.
  [{ tool_name: 'Bash', tool_input: { command: 'rg godot ../other-project/docs' } }, ''],
  [{ tool_name: 'PowerShell', tool_input: { command: 'Get-Content project.toml' } }, ''],
  [{ tool_name: 'apply_patch', tool_input: { command: 'godot --editor' } }, ''],
  // Local-only and private paths, in any separator or JSON escaping.
  [{ tool_name: 'Read', tool_input: { file_path: 'C:\\Users\\example\\ProjRepo\\config\\machine.yml' } }, 'path'],
  [{ tool_name: 'Read', tool_input: { file_path: 'C:/Users/example/private-notes/AGENTS.md' } }, 'path'],
  [{ tool_name: 'Grep', tool_input: { pattern: 'x', path: 'c:\\users\\example\\proj' } }, 'path'],
  [{ tool_name: 'PowerShell', tool_input: { command: 'type C:\\Users\\example\\Proj\\wallet\\x.txt' } }, 'path'],
  // A look-alike first does not hide the denied folder later in the same call.
  [{ tool_name: 'Bash', tool_input: { command: 'cat C:/Users/example/ProjRepo/AGENTS.md C:/Users/example/Proj/x' } }, 'path'],
  // Similar names are not the denied folders.
  [{ tool_name: 'Read', tool_input: { file_path: 'C:\\Users\\example\\ProjRepo\\AGENTS.md' } }, ''],
  [{ tool_name: 'Read', tool_input: { file_path: 'C:\\Users\\example\\ProjRepo\\config-notes.md' } }, ''],
  [{ tool_name: 'Read', tool_input: { file_path: 'C:\\Users\\example\\ProjRepo\\.agent-scratch\\worktrees\\16\\workflows\\x.md' } }, ''],
];

let bad = 0;
for (const [event, want] of cases) {
  const reason = decide(event, denied);
  const got = reason === REASON ? 'godot' : reason === PATH_REASON ? 'path' : reason ? 'other' : '';
  if (got !== want) { bad++; console.log(`guard mismatch: want ${want || 'allow'}, got ${got || 'allow'}: ${JSON.stringify(event)}`); }
}

// The hook process: a denial is a PreToolUse deny decision; a missing denied list fails closed.
const hook = path.join(__dirname, '..', 'godot-launch-hook.js');
const run = (input, env) => spawnSync(process.execPath, [hook], { input, env: { ...process.env, ...env }, encoding: 'utf8', windowsHide: true });
const list = { AGENT_QUEUE_DENIED_PATHS: JSON.stringify(denied) };
const deny = run(JSON.stringify({ tool_name: 'Read', tool_input: { file_path: 'C:\\Users\\example\\Proj\\x' } }), list);
if (deny.status !== 0 || !/"permissionDecision":"deny"/.test(deny.stdout)) { bad++; console.log(`hook did not deny: ${deny.status} ${deny.stdout} ${deny.stderr}`); }
const allow = run(JSON.stringify({ tool_name: 'Read', tool_input: { file_path: 'AGENTS.md' } }), list);
if (allow.status !== 0 || allow.stdout.trim() !== '') { bad++; console.log(`hook did not allow: ${allow.status} ${allow.stdout}`); }
const env = { ...process.env }; delete env.AGENT_QUEUE_DENIED_PATHS;
const closed = spawnSync(process.execPath, [hook], { input: '{}', env, encoding: 'utf8', windowsHide: true });
if (closed.status !== 2) { bad++; console.log(`hook without a denied list did not fail closed: ${closed.status}`); }

console.log(bad ? `worker guard: ${bad} failure(s)` : `worker guard: ${cases.length + 3} cases passed`);
process.exit(bad ? 1 : 0);
