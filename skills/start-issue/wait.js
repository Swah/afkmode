'use strict';
// Waits until the queue is done with one of these issues, or needs something for it:
//   node wait.js <issue> [<issue> ...] [--hours <n>]
// Run it in the background, inside the project's checkout, then end the turn. It ends, printing one line per issue,
// when one of them is closed or parked, or after the time limit (2 hours). While it runs, the board keeps
// this thread's card in Working (queue/README.md, "The board").
//
// The board knows through a small file it touches: <shared>/dashboard/waits/<session>-<pid>.json. The file stays
// when the wait ends, however it ends: the board stops believing it WAIT_FRESH_MS after the last touch, which gives
// the thread time to resume first.

const fs = require('fs');
const path = require('path');
const { execFile } = require('child_process');
const { currentProject, currentThread } = require('./project.js');
const { WAIT_FRESH_MS, waitsDir } = require('../../queue/tools/queue/dashboard/threads.js');
const { BLOCKED } = require('../../queue/tools/queue/dashboard/github.js');

const CHECK_MS = 2 * 60000, MAX_ISSUES = 50, MAX_HOURS = 12;

function stop(message) { process.stderr.write(`${message}\n`); process.exit(1); }

// What GitHub says of each issue: Map number -> { state, labels }, without the numbers that are no issue.
function look(issues) {
  const query = `query($owner:String!,$name:String!){repository(owner:$owner,name:$name){${issues.map((n) => `i${n}:issue(number:${n}){state labels(first:100){nodes{name}}}`).join(' ')}}}`;
  return new Promise((resolve, reject) => {
    // gh fills in {owner} and {repo} from the checkout.
    execFile('gh', ['api', 'graphql', '-F', 'owner={owner}', '-F', 'name={repo}', '-f', `query=${query}`], { encoding: 'utf8', windowsHide: true, timeout: 60000 }, (error, stdout, stderr) => {
      // An unknown number is an error to gh, but the answer still holds the others.
      let answer = null; try { answer = JSON.parse(stdout); } catch (e) { /* no answer */ }
      const found = answer?.data?.repository;
      if (!found || (answer.errors || []).some((e) => e.type !== 'NOT_FOUND')) return reject(new Error(String(answer?.errors?.[0]?.message || stderr || error?.message || 'no answer').trim().split('\n')[0]));
      resolve(new Map(issues.filter((n) => found[`i${n}`]).map((n) => [n, { state: found[`i${n}`].state, labels: found[`i${n}`].labels.nodes.map((l) => l.name) }])));
    });
  });
}

const parked = (issue) => issue.labels.find((l) => BLOCKED.includes(l));
const ended = (issue) => issue.state === 'CLOSED' || !!parked(issue);
const line = (n, issue) => `#${n} ${!issue ? 'unknown: GitHub could not be read' : issue.state === 'CLOSED' ? 'closed' : parked(issue) || `open${issue.labels.length ? ` (${issue.labels.join(', ')})` : ''}`}`;

// Tells the board, for as long as this process lives. Returns false when the thread is unknown or nothing can be written.
function tellBoard(issues, until) {
  const { session } = currentThread();
  if (!session) return false;
  const dir = waitsDir(currentProject().sharedState), file = path.join(dir, `${session}-${process.pid}.json`);
  const write = () => fs.writeFileSync(file, JSON.stringify({ session, issues, started: new Date().toISOString(), until: new Date(until).toISOString() }));
  fs.mkdirSync(dir, { recursive: true });
  for (const name of fs.readdirSync(dir)) {   // what ended waits left
    const old = path.join(dir, name);
    try { if (Date.now() - fs.statSync(old).mtimeMs > 3600000) fs.unlinkSync(old); } catch (e) { /* another wait removed it */ }
  }
  write();
  setInterval(() => { try { fs.utimesSync(file, new Date(), new Date()); } catch (e) { try { write(); } catch (e2) { /* next time */ } } }, WAIT_FRESH_MS / 4);
  return true;
}

async function main() {
  const args = process.argv.slice(2), at = args.indexOf('--hours');
  const hours = at < 0 ? 2 : Number(args.splice(at, 2)[1]);
  const issues = [...new Set(args.map((a) => Number(a.replace(/^#/, ''))))];
  if (!issues.length || issues.length > MAX_ISSUES || !issues.every((n) => Number.isSafeInteger(n) && n > 0) || !(hours > 0 && hours <= MAX_HOURS)) stop(`Usage: node wait.js <issue> [<issue> ...] [--hours <n>]   (at most ${MAX_ISSUES} issues and ${MAX_HOURS} hours)`);
  const until = Date.now() + hours * 3600000;

  // A wait that outlives its Claude process has nobody left to wake up.
  const claude = !currentThread().antigravity && Number(process.env.CLAUDE_PID);
  if (claude) setInterval(() => { try { process.kill(claude, 0); } catch (e) { if (e.code === 'ESRCH') process.exit(1); } }, WAIT_FRESH_MS / 4);

  let known = new Map(), error = '', told = false;
  for (;;) {
    try {
      const now = await look(issues);
      const missing = issues.filter((n) => !now.has(n));
      if (missing.length) stop(`No such issue here: ${missing.map((n) => `#${n}`).join(', ')}`);
      known = now; error = '';
      if ([...known.values()].some(ended)) break;
    } catch (e) { error = e.message; }
    const left = until - Date.now();
    if (left <= 0) {
      process.stdout.write(`Time limit reached (${hours} h): none of them closed or was parked.${error ? ` The last check failed: ${error}` : ''}\n`);
      break;
    }
    if (!told) {   // after the first check: a command that ends at once was never a wait
      told = true;
      try { if (!tellBoard(issues, until)) process.stderr.write('The board will not show this wait: no Claude Code or Antigravity thread runs it.\n'); }
      catch (e) { process.stderr.write(`The board will not show this wait: ${e.message}\n`); }
    }
    await new Promise((resolve) => setTimeout(resolve, Math.min(CHECK_MS, left)));
  }
  process.stdout.write(`${issues.map((n) => line(n, known.get(n))).join('\n')}\n`);
  process.exit(0);
}

main().catch((e) => stop(e.message));
