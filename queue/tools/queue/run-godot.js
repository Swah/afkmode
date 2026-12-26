#!/usr/bin/env node
'use strict';
// Runs one unattended Godot script or scene for a queue worker, and always ends.
//   node run-godot.js [--timeout=SECONDS] <project launcher or engine> --headless ... --script res://check.gd
// A script that hits an error before quit() leaves Godot idling forever, and the worker waits for its own tool
// timeout. This stops Godot (only the process tree started here) when a script error is followed by
// QUIET_SECONDS without output, or at the timeout. Output passes through unchanged. Exit code: Godot's own, or
// 124 when stopped here.
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn, spawnSync } = require('child_process');
const { unsafeGodotArgs, REASON } = require('./godot-launch-policy.js');

const DEFAULT_SECONDS = 90;
const QUIET_SECONDS = 10;
const SCRIPT_ERROR = /SCRIPT ERROR:|ERROR: Failed to load script/;
const windows = process.platform === 'win32';

const args = process.argv.slice(2);
let seconds = DEFAULT_SECONDS;
const option = /^--timeout(?:=(.*))?$/.exec(args[0] || '');
if (option) {
  args.shift();
  seconds = Number(option[1] === undefined ? args.shift() : option[1]);
}
if (!args.length || !(seconds > 0)) {
  console.error('Usage: node run-godot.js [--timeout=SECONDS] <project launcher or engine> --headless ... --script res://check.gd');
  process.exit(2);
}
if (unsafeGodotArgs(args.slice(1))) {
  console.error(REASON);
  process.exit(2);
}

let [program, ...rest] = args;
if (/\.ps1$/i.test(program)) {
  // Windows PowerShell, not pwsh: a sandboxed worker may not be able to start the Store build of pwsh.
  rest = ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', program, ...rest];
  program = windows ? 'powershell.exe' : 'pwsh';
}

// Output goes through files, not pipes: Codex's Windows sandbox refuses Node's pipes (spawn EPERM).
function openOutput() {
  for (const parent of [os.tmpdir(), process.cwd()]) {
    try { return fs.mkdtempSync(path.join(parent, 'run-godot-')); } catch { /* not writable in this sandbox */ }
  }
  console.error('run-godot: no writable temporary folder');
  process.exit(2);
}

const folder = openOutput();
const outputs = [['out', process.stdout], ['err', process.stderr]].map(([name, target]) => {
  const file = path.join(folder, name);
  return { file, target, write: fs.openSync(file, 'a'), read: fs.openSync(file, 'r'), tail: '' };
});
const child = spawn(program, rest, { stdio: ['ignore', ...outputs.map(o => o.write)], windowsHide: true, detached: !windows });
const started = Date.now();
let lastOutput = started;
let failed = false;
let stopped = '';

// Copies what is new to our own output. A synchronous write keeps it complete when we exit.
function copyOutput() {
  const buffer = Buffer.alloc(65536);
  for (const output of outputs) {
    for (let size; (size = fs.readSync(output.read, buffer, 0, buffer.length, null)) > 0;) {
      lastOutput = Date.now();
      output.tail = (output.tail + buffer.toString('latin1', 0, size)).slice(-size - 200);
      failed = failed || SCRIPT_ERROR.test(output.tail);
      for (let at = 0; at < size;) {
        try { at += fs.writeSync(output.target.fd, buffer, at, size - at); }
        catch (error) { if (error.code !== 'EAGAIN') return; }
      }
    }
  }
}

function finish(code) {
  copyOutput();
  for (const output of outputs) { fs.closeSync(output.read); fs.closeSync(output.write); }
  try { fs.rmSync(folder, { recursive: true, maxRetries: 5, retryDelay: 100 }); } catch { /* a leftover in the temporary folder */ }
  if (stopped) fs.writeSync(2, `\nrun-godot: stopped Godot: ${stopped}\n`);
  process.exit(stopped ? 124 : code);
}

function stop(reason) {
  stopped = reason;
  if (windows) {
    const quietly = { stdio: 'ignore', windowsHide: true, timeout: 20000 };
    const killed = spawnSync('taskkill', ['/PID', String(child.pid), '/T', '/F'], quietly);
    // Codex's sandbox refuses taskkill.
    if (killed.status !== 0) spawnSync('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(__dirname, 'Stop-ChildTree.ps1'), '-RootId', String(child.pid)], quietly);
  } else try { process.kill(-child.pid, 'SIGKILL'); } catch { /* already gone */ }
  child.kill();
  setTimeout(finish, 2000, 124); // never wait for a process that survives
}

setInterval(() => {
  if (stopped) return;
  copyOutput();
  const now = Date.now();
  if (failed && now - lastOutput >= QUIET_SECONDS * 1000) stop(`a script error, then ${QUIET_SECONDS} s without output. Fix the first error above; it probably never reached quit().`);
  else if (now - started >= seconds * 1000) stop(`still running after ${seconds} s. If it needs longer, pass --timeout=SECONDS.`);
}, 200);
child.on('error', error => { console.error(`run-godot: cannot start ${program}: ${error.message}`); finish(2); });
child.on('exit', code => finish(code === null ? 1 : code));
