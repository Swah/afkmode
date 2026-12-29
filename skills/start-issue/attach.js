'use strict';
// Puts the Claude or Antigravity thread that runs this on an issue's card, on the queue dashboard's board:
//   node attach.js <issue> [--port <n>]
// Run it inside the project's checkout. Starts the dashboard when it is not running. The board then follows
// the thread by itself: Working during a turn or while its subagents run, Waiting for you after it (queue/README.md, "The board").

const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');
const { nameThread } = require('./name.js');

function stop(message) { process.stderr.write(`${message}\n`); process.exit(1); }
const read = (file, args) => execFileSync(file, args, { encoding: 'utf8', windowsHide: true }).trim();

async function main() {
  const args = process.argv.slice(2);
  const issue = Number(args[0]);
  if (!Number.isSafeInteger(issue) || issue <= 0) stop('Usage: node attach.js <issue> [--port <n>]');
  // Antigravity first: started from a Claude thread, its commands carry both ids.
  const antigravity = process.env.ANTIGRAVITY_CONVERSATION_ID;
  const session = antigravity || process.env.CLAUDE_CODE_SESSION_ID;
  if (!session) stop('Only a Claude Code or Antigravity thread can attach itself: neither CLAUDE_CODE_SESSION_ID nor ANTIGRAVITY_CONVERSATION_ID is set.');

  const root = read('git', ['rev-parse', '--show-toplevel']);
  const repository = (/github\.com[:/]([\w.-]+\/[\w.-]+?)(?:\.git)?$/.exec(read('git', ['remote', 'get-url', 'origin'])) || [])[1];
  if (!repository) stop('This checkout has no GitHub origin.');
  const queue = JSON.parse(read('afkmode', ['config', '--json', '--section', 'queue', '--project', root])) || {};
  const expand = (dir) => dir.replace(/%([^%]+)%/g, (all, name) => process.env[name] ?? all);
  const sharedState = process.env.AGENT_QUEUE_SHARED_STATE || (queue.SharedState ? expand(queue.SharedState) : path.join(process.env.LOCALAPPDATA, 'AgentQueue'));
  // One board serves every project on this computer, so where it last ran comes before this project's own setting.
  let last = 0;
  try { last = Number(fs.readFileSync(path.join(sharedState, 'dashboard', 'port'), 'utf8')); } catch (e) { /* never ran */ }
  const port = args[1] === '--port' ? Number(args[2]) : last || queue.Dashboard?.Port || 8765;

  // Does nothing when a current dashboard already runs. Its output is not read: the server would hold the pipe open.
  const env = { ...process.env };
  for (const name of Object.keys(env)) if (name.toLowerCase() === 'psmodulepath') delete env[name];   // PowerShell 7's breaks 5.1
  try {
    execFileSync('powershell.exe', ['-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(__dirname, '../../queue/tools/queue/Start-QueueDashboard.ps1'),
      '-Port', String(port), '-SharedState', sharedState, '-Quiet'], { env, stdio: 'ignore', windowsHide: true });
  } catch (e) { stop(`The dashboard did not start. See ${path.join(sharedState, 'dashboard', 'server.log')}.`); }

  const base = `http://127.0.0.1:${port}`;
  const { projects } = await (await fetch(`${base}/api/projects`)).json();
  const project = projects.find((p) => p.repository.toLowerCase() === repository.toLowerCase());
  if (!project) stop(`${repository} has no board: its queue has never run on this computer.`);
  // The key lets its holder act as the owner: never print it.
  const key = fs.readFileSync(path.join(sharedState, 'dashboard', 'action-key'), 'utf8').trim();
  const answer = await fetch(`${base}/api/act/attach?p=${project.id}`, {
    method: 'POST', headers: { 'content-type': 'application/json', 'x-board-key': key },
    body: JSON.stringify(antigravity ? { issue, app: 'antigravity', session } : { issue, session, desktop: process.env.CLAUDE_CODE_HOST_SESSION_ID || '' }),
  });
  if (!answer.ok) stop(`The board refused: ${(await answer.json()).error}`);
  process.stdout.write(`#${issue} is on the board as this thread's work: ${base}/?repo=${encodeURIComponent(project.label)}\n`);
  await nameThread(issue).catch((e) => process.stderr.write(`The thread was not renamed: ${e.message}\n`));
}

main().catch((e) => stop(e.message));
