'use strict';
// Puts the Claude or Antigravity thread that runs this on an issue's card, on the queue dashboard's board:
//   node attach.js <issue> [--port <n>]
// Run it inside the project's checkout. Starts the dashboard when it is not running. The board then follows
// the thread by itself: Working during a turn or while its subagents or a declared wait (wait.js) run, Waiting for you after it (queue/README.md, "The board").

const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');
const { nameThread } = require('./name.js');
const { currentProject, currentThread } = require('./project.js');

function stop(message) { process.stderr.write(`${message}\n`); process.exit(1); }

async function main() {
  const args = process.argv.slice(2);
  const issue = Number(args[0]);
  if (!Number.isSafeInteger(issue) || issue <= 0) stop('Usage: node attach.js <issue> [--port <n>]');
  const { antigravity, session } = currentThread();
  if (!session) stop('Only a Claude Code or Antigravity thread can attach itself: neither CLAUDE_CODE_SESSION_ID nor ANTIGRAVITY_CONVERSATION_ID is set.');

  const { repository, sharedState, port: boardPort } = currentProject();
  const port = args[1] === '--port' ? Number(args[2]) : boardPort;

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
