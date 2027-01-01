'use strict';
// The night shift on the board (../AgentQueue.NightShift.ps1, README.md "Night shift"): reads a project's
// night-shift.json, and records what the owner decides. The board never acts on a decision itself: it writes one
// file per decision, signed with the action key, and the project's watcher carries it out at its next poll.
// The signature is what makes a file the owner's: a worker on this machine can write files, not read the key.

const fs = require('fs');
const path = require('path');
const { createHmac, randomBytes, timingSafeEqual } = require('crypto');

const TITLES = { 'docs-drift': 'Fix docs that no longer match the code', 'simplify-recent': 'Simplify code changed recently', 'forgotten-work': 'List forgotten work', objective: 'Work on the objective' };
const TASK_ACTIONS = ['accept', 'changes', 'refuse'];
const JOB_ACTIONS = ['approve', 'pause', 'resume', 'skip', 'restore'];
const ACTIONS = [...TASK_ACTIONS, ...JOB_ACTIONS].map((a) => `night-${a}`);
const MESSAGE_LIMIT = 4000;

const sign = (key, payload) => createHmac('sha256', key).update(payload, 'utf8').digest('hex');

function verify(key, envelope) {
  if (!key || typeof envelope?.payload !== 'string' || !/^[0-9a-f]{64}$/.test(envelope.mac)) return false;
  return timingSafeEqual(Buffer.from(sign(key, envelope.payload)), Buffer.from(envelope.mac));
}

const folder = (root) => path.join(root, 'night-shift-decisions');
const readJson = (file) => { try { return JSON.parse(fs.readFileSync(file, 'utf8').replace(/^\ufeff/, '')); } catch (e) { return null; } };
const list = (v) => (Array.isArray(v) ? v : v === null || v === undefined ? [] : [v]);   // PowerShell writes no list for one entry in some places
const text = (v) => (typeof v === 'string' ? v : '');

// Decisions the watcher has not picked up yet, oldest first.
function pending(root) {
  let files = [];
  try { files = fs.readdirSync(folder(root)).filter((f) => f.endsWith('.json')).sort(); } catch (e) { /* none yet */ }
  return files.map((f) => { try { return JSON.parse(readJson(path.join(folder(root), f)).payload); } catch (e) { return null; } }).filter(Boolean);
}

// What the board shows, or null while the night shift never ran here or is off without a problem.
function read(root) {
  const s = readJson(path.join(root, 'night-shift.json'));
  if (!s || (!s.enabled && !s.problem)) return null;
  const decisions = pending(root);
  const jobs = list(s.listed).filter((name) => Object.hasOwn(TITLES, name) && s.jobs?.[name]).map((name) => {
    const r = s.jobs[name], waits = decisions.filter((d) => d.job === name);
    const items = name !== 'objective' ? [] : list(s.items).map(text).map((item) => {
      const known = Object.values(r.items || {}).find((i) => i.text === item);
      const tasks = list(r.tasks).filter((t) => t.item === item);
      const task = tasks.find((t) => t.state === 'filed') || tasks.find((t) => t.state === 'held') || tasks[0];
      const state = known && known.state !== 'open' ? known.state : !task ? 'open' : task.state === 'filed' ? 'working' : 'waiting';
      const decision = waits.findLast((d) => d.item === item);
      return { text: item, state, reason: text(known?.reason), issue: Number(task?.issue || known?.issue) || 0, pending: text(decision?.action) };
    });
    const next = items.find((i) => i.state === 'open');
    if (next) next.state = 'next';
    return {
      name, title: TITLES[name], stage: text(r.stage), clean: Number(r.clean) || 0, approved: !!r.approved, paused: !!r.paused, waitForOwner: !!r.wait_for_owner, suggestOnly: name === 'forgotten-work',
      reason: text(r.reason), nextDue: text(r.next_due), lastRun: text(r.last_run), running: !!text(r.running), items,
      pending: text(waits.findLast((d) => !d.item)?.action),
      results: list(r.results).slice(0, 8).map((x) => ({ at: text(x.at), outcome: text(x.outcome), summary: text(x.summary), issue: Number(x.issue) || 0 })),
      suggestions: r.suggestions ? { at: text(r.suggestions.at), summary: text(r.suggestions.summary), items: list(r.suggestions.items).map((i) => ({ title: text(i.title), detail: text(i.detail), files: list(i.files).map(text) })) } : null,
      tasks: list(r.tasks).map((t) => {
        const decision = decisions.findLast((d) => d.issue === t.issue);
        return {
          issue: Number(t.issue), job: name, state: text(t.state), objective: text(t.objective), item: text(t.item), accepted: !!text(t.accept), asked: !!t.asked, notice: text(t.notice),
          title: text(t.title), about: text(t.about), changes: list(t.changes).map(text), files: list(t.files).map(text), sha: text(t.sha), base: text(t.base), branch: text(t.branch), at: text(t.held_at),
          pending: text(decision?.action), notes: list(t.notes).map((n) => text(n.text)),
        };
      }),
    };
  });
  // Every issue a job filed, so that a finished card keeps its badge.
  const filed = new Set(jobs.flatMap((j) => [...j.tasks.map((t) => t.issue), ...j.results.map((r) => r.issue)]).filter(Boolean));
  return { enabled: !!s.enabled, problem: text(s.problem), updated: text(s.updated), objective: text(s.objective), jobs, filed: [...filed], waiting: waiting(s) };
}

const waiting = (s) => Object.values(s?.jobs || {}).flatMap((r) => list(r.tasks)).filter((t) => t.state === 'held').length;
// For the project's tab: how many finished changes wait for the owner.
const waitingIn = (root) => { const s = readJson(path.join(root, 'night-shift.json')); return s?.enabled ? waiting(s) : 0; };

// Writes the decision. Returns a text that says why it was refused, or ''.
function decide(project, key, action, input) {
  const now = read(project.root);
  if (!now || !now.enabled) return 'The night shift is off.';
  const name = action.slice('night-'.length);
  const decision = { action: name, repository: project.repository, at: Date.now() };
  const message = text(input.text).trim();
  if (message.length > MESSAGE_LIMIT) return `Write at most ${MESSAGE_LIMIT} characters.`;
  if (TASK_ACTIONS.includes(name)) {
    const task = now.jobs.flatMap((j) => j.tasks).find((t) => t.issue === input.issue && t.state === 'held');
    if (!task) return 'This change no longer waits for you.';
    if (task.pending) return 'Your decision was already received.';
    // The commit the page showed, not the newest one: the watcher refuses when they differ.
    if (!/^[0-9a-f]{40}$/.test(text(input.sha))) return 'Open the change first.';
    if (name === 'changes' && !message) return 'Say what to change.';
    Object.assign(decision, { issue: task.issue, job: task.job, sha: input.sha, text: name === 'accept' ? '' : message });
  } else {
    const job = now.jobs.find((j) => j.name === input.job);
    if (!job) return 'This job is not in the settings.';
    if (name === 'approve' && job.suggestOnly) return 'This job only makes suggestions.';
    if (['skip', 'restore'].includes(name) && !job.items.some((i) => i.text === input.item)) return 'This item is not in the settings.';
    Object.assign(decision, { job: job.name, item: ['skip', 'restore'].includes(name) ? input.item : '' });
  }
  const payload = JSON.stringify(decision), dir = folder(project.root);
  const file = path.join(dir, `${decision.at}-${randomBytes(4).toString('hex')}.json`);
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(`${file}.tmp`, JSON.stringify({ payload, mac: sign(key, payload) }));
  fs.renameSync(`${file}.tmp`, file);   // the watcher never sees half of it
  return '';
}

module.exports = { ACTIONS, read, waitingIn, decide, sign, verify };

// For the watcher: node nightshift.js --verify <shared state>, one Base64 envelope on stdin. Prints "signed" or "refused".
if (require.main === module && process.argv[2] === '--verify') {
  const { actionKey } = require('./server.js');
  let envelope = null;
  try { envelope = JSON.parse(Buffer.from(fs.readFileSync(0, 'utf8').replace(/[^A-Za-z0-9+/=]/g, ''), 'base64').toString('utf8')); } catch (e) { /* refused */ }
  process.stdout.write(verify(actionKey(process.argv[3]), envelope) ? 'signed' : 'refused');
}
