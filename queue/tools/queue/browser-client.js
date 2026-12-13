#!/usr/bin/env node
'use strict';
// Worker side of the host's headless browser broker (protocol afkmode.browser/1, docs/browser-broker.md).
// Runs inside the worker's sandbox and only touches files: it writes one request into the run's requests
// folder (in the worktree) and waits for the broker's answer in AGENT_QUEUE_BROWSER_RESPONSES: the host-only
// responses folder, or, in worktree delivery (a sandbox that cannot read outside the worktree, such as
// Antigravity's), <worktree>/.agent-run/browser/responses. It starts no browser, opens no socket and needs
// no rights beyond the worktree.
//
//   node "%AGENT_QUEUE_BROWSER_CLIENT%" start [--page index.html?x=1] [--width 1280] [--height 720] [--touch]
//   node "%AGENT_QUEUE_BROWSER_CLIENT%" status
//   node "%AGENT_QUEUE_BROWSER_CLIENT%" screenshot --name title-screen [--evidence]
//   node "%AGENT_QUEUE_BROWSER_CLIENT%" pointer --action click --x 100 --y 200   (click|double_click|down|up|move|drag|wheel)
//   node "%AGENT_QUEUE_BROWSER_CLIENT%" key --key ArrowLeft [--action press|down|up] [--hold-ms 300]
//   node "%AGENT_QUEUE_BROWSER_CLIENT%" text --text "hello"
//   node "%AGENT_QUEUE_BROWSER_CLIENT%" touch --action tap --x 100 --y 200     (tap|start|move|end|swipe)
//   node "%AGENT_QUEUE_BROWSER_CLIENT%" resize --width 800 --height 600
//   node "%AGENT_QUEUE_BROWSER_CLIENT%" wait --ms 1000
//   node "%AGENT_QUEUE_BROWSER_CLIENT%" close
//   node "%AGENT_QUEUE_BROWSER_CLIENT%" export   (the host runs the project's configured export, if any)
//   node "%AGENT_QUEUE_BROWSER_CLIENT%" raw '<json args>' --op <op>   (the same operations, arguments as JSON)
//
// Prints the broker's JSON answer. Exit code 0 when the operation succeeded, 1 when the broker refused or
// failed it, 2 when the broker is not available (no answer, or not enabled for this run).

const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const PROTOCOL = 'afkmode.browser/1';

function out(obj, code) {
  process.stdout.write(JSON.stringify(obj, null, 1) + '\n');
  process.exit(code);
}

const env = {
  requests: process.env.AGENT_QUEUE_BROWSER_REQUESTS || '',
  responses: process.env.AGENT_QUEUE_BROWSER_RESPONSES || '',
  run: process.env.AGENT_QUEUE_BROWSER_RUN || '',
  session: process.env.AGENT_QUEUE_BROWSER_SESSION || '',
  exportMinutes: Number(process.env.AGENT_QUEUE_BROWSER_EXPORT_MINUTES || 0),
};
if (!env.requests || !env.responses || !env.run || !env.session) {
  // Worktree delivery puts this client in <worktree>/.agent-run/browser with the same values in
  // channel.json, for a runtime whose terminal does not pass the variables through.
  try {
    const channel = JSON.parse(fs.readFileSync(path.join(__dirname, 'channel.json'), 'utf8'));
    for (const k of ['requests', 'responses', 'run', 'session']) if (!env[k] && typeof channel[k] === 'string') env[k] = channel[k];
    if (!env.exportMinutes && typeof channel.export_minutes === 'number') env.exportMinutes = channel.export_minutes;
  } catch (_) { /* no channel file: not enabled */ }
}
if (!env.requests || !env.responses || !env.run || !env.session) {
  out({ ok: false, error: { code: 'not_enabled', message: 'The headless browser broker is not enabled for this run (AGENT_QUEUE_BROWSER_* is not set). The project opts in with queue.BrowserBroker; see docs/browser-broker.md.' } }, 2);
}

const argv = process.argv.slice(2);
let op = argv.shift() || 'status';
const args = {};
const flags = {};
const NUMERIC = new Set(['width', 'height', 'x', 'y', 'to_x', 'to_y', 'steps', 'delta_x', 'delta_y', 'hold_ms', 'ms']);
let rawArgs = null;
if (op === 'raw') { rawArgs = argv.shift(); }
for (let i = 0; i < argv.length; i += 1) {
  const a = argv[i];
  if (!a.startsWith('--')) out({ ok: false, error: { code: 'usage', message: `unexpected argument: ${a}` } }, 1);
  const name = a.slice(2).replace(/-/g, '_');
  if (name === 'touch' && op === 'start') { args.touch = true; continue; }
  if (name === 'evidence') { flags.evidence = true; continue; }
  if (name === 'timeout') { flags.timeout = Number(argv[++i]); continue; }
  if (name === 'op') { op = argv[++i]; continue; }
  const value = argv[++i];
  if (value === undefined) out({ ok: false, error: { code: 'usage', message: `--${name} needs a value` } }, 1);
  if (name === 'modifiers') args.modifiers = value.split(',').filter(Boolean);
  else args[name] = NUMERIC.has(name) ? Number(value) : value;
}
if (rawArgs !== null) {
  try { Object.assign(args, JSON.parse(rawArgs)); } catch (e) { out({ ok: false, error: { code: 'usage', message: `raw arguments must be JSON: ${e.message}` } }, 1); }
}

const id = `${Date.now().toString(36)}-${crypto.randomBytes(6).toString('hex')}`;
const request = { protocol: PROTOCOL, id, run: env.run, session: env.session, issued: Date.now(), op, args };
fs.mkdirSync(env.requests, { recursive: true });
const tmp = path.join(env.requests, `${id}.tmp`);
fs.writeFileSync(tmp, JSON.stringify(request));
fs.renameSync(tmp, path.join(env.requests, `${id}.json`));

// An export answers by itself within its host limit (the broker stops it then), so the client waits a little longer.
const defaultSeconds = op === 'start' ? 120 : (op === 'export' ? Math.max(env.exportMinutes, 1) * 60 + 60 : 60);
const timeoutMs = (Number.isFinite(flags.timeout) && flags.timeout > 0 ? flags.timeout : defaultSeconds) * 1000;
const responsePath = path.join(env.responses, `${id}.json`);
const began = Date.now();
(function poll() {
  let text = null;
  try { text = fs.readFileSync(responsePath, 'utf8'); } catch (_) { text = null; }
  if (text !== null) {
    let response;
    try { response = JSON.parse(text); } catch (_) { return setTimeout(poll, 50); }
    if (response.ok && op === 'screenshot' && flags.evidence && process.env.AGENT_QUEUE_EVIDENCE_DIR && response.result && response.result.path) {
      // A copy for the owner, made by the worker itself into its own evidence folder.
      const dest = path.join(process.env.AGENT_QUEUE_EVIDENCE_DIR, `${args.name}.png`);
      try { fs.copyFileSync(response.result.path, dest); response.result.evidence = dest; } catch (e) { response.result.evidence_error = e.message; }
    }
    return out(response, response.ok ? 0 : 1);
  }
  if (Date.now() - began > timeoutMs) {
    return out({ ok: false, id, error: { code: 'no_answer', message: `No answer from the browser broker within ${timeoutMs / 1000} s. It may have stopped (the run ended, the host is gone) or be busy with a slow page.` } }, 2);
  }
  return setTimeout(poll, 100);
}());
