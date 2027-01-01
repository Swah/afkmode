'use strict';
// Read-only view of the queue's local state for the dashboard (server.js). It never writes, locks or
// deletes anything under a project's .agent-run, and reads files with Node's default sharing, so the
// writers (slot children, runners, the watcher) are never blocked.
//
// Where things are (README.md, "Dashboard"):
//   <shared>/projects.json                every watcher's state root (Register-QueueStateRoot)
//   <root>/slots/<issue>.json             the issue's current slot record (one run at a time)
//   <root>/slots/<issue>-<run>.log        the run's readable trace, from its first line
//   <root>/task-<issue>-<run>/            the run's packet, provider events, gate and review output
//   <root>/queue-ledger.jsonl             run history (slot-start, slot-end, recoveries, stops)
//   <root>/watcher.json, holds.json       the watcher's state, its idle diagnosis and holds
//   <shared>/cost-v1/*.json               cost receipts; account-state.json and usage-cache.json
// A run is identified by its project (state root), issue and run id, never the issue alone.

const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const RUN_ID = /^\d{8}-\d{6}-[0-9a-f]{6}$/;
const LOG_NAME = /^(\d+)-(\d{8}-\d{6}-[0-9a-f]{6})\.log$/;
const TASK_DIR = /^task-(\d+)-(\d{8}-\d{6}-[0-9a-f]{6})$/;
const MAX_CHUNK = 4 * 1024 * 1024;
const HEAD_BYTES = 256 * 1024;

function readAudit(shared) {
  const report = shared && readJson(path.join(shared, 'audit', 'latest.json'));
  if (!report?.weeks?.[1]?.waste || !Array.isArray(report.comparisons)) return null;
  const { biggest, enough, comparisons, lastVerdict, filed } = report;
  const task = report.tasks?.filter((t) => !t.verdict).at(-1);
  const weeks = report.weeks.map(({ start, end, waste }) => ({
    start, end, seconds: waste[biggest]?.seconds, stretches: waste[biggest]?.stretches,
  }));
  return { biggest, enough, weeks, comparisons, lastVerdict, filed, task };
}

function readJson(file) {
  try {
    if (!statOrNull(file)?.isFile()) return null;
    const text = fs.readFileSync(file, 'utf8');
    return JSON.parse(text.charCodeAt(0) === 0xfeff ? text.slice(1) : text);
  } catch (e) { return null; }
}

function statOrNull(file) {
  try {
    const st = fs.lstatSync(file);
    // Run directories, traces and packets must not redirect reads to other local files.
    return st.isDirectory() || (st.isFile() && st.nlink === 1) ? st : null;
  } catch (e) { return null; }
}

function readHead(file, bytes = HEAD_BYTES) {
  if (!statOrNull(file)?.isFile()) return '';
  let fd = null;
  try {
    fd = fs.openSync(file, 'r');
    const buf = Buffer.alloc(Math.min(bytes, fs.fstatSync(fd).size));
    const n = buf.length ? fs.readSync(fd, buf, 0, buf.length, 0) : 0;
    return buf.subarray(0, n).toString('utf8');
  } catch (e) { return ''; } finally { if (fd !== null) try { fs.closeSync(fd); } catch (e) { } }
}

function pidAlive(pid) {
  pid = Number(pid);
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; }
}

function runStartTime(run) {
  // New-QueueRunId: local yyyyMMdd-HHmmss-<6 hex>.
  const m = /^(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})-/.exec(run);
  if (!m) return null;
  return new Date(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +m[6]).getTime();
}

function toTime(value) {
  if (!value) return null;
  const t = Date.parse(String(value).replace(/(\.\d{3})\d+/, '$1'));
  return Number.isFinite(t) ? t : null;
}

function projectId(root) { return crypto.createHash('sha1').update(root.toLowerCase()).digest('hex').slice(0, 12); }

function originRepository(projectRoot) {
  // owner/name of the origin remote, from the checkout's own git config (no git process).
  const text = (() => { try { return fs.readFileSync(path.join(projectRoot, '.git', 'config'), 'utf8'); } catch (e) { return ''; } })();
  const section = /\[remote "origin"\]([^[]*)/.exec(text);
  const url = section && /^\s*url\s*=\s*(.+?)\s*$/m.exec(section[1]);
  const m = url && /[:/]([^/:\s]+\/[^/\s]+?)(\.git)?\/*$/.exec(url[1]);
  return m ? m[1] : '';
}

// ---- Discovery ---------------------------------------------------------------------------------

function normalizeRoot(dir) {
  if (!dir || typeof dir !== 'string') return '';
  let root = path.resolve(dir);
  if (path.basename(root).toLowerCase() !== '.agent-run') root = path.join(root, '.agent-run');
  return root;
}

function discoverProjects({ sharedState = '', roots = [] } = {}) {
  // The machine registry plus explicit --root folders. Nothing else is searched.
  const found = new Map();
  const add = (dir, repository, seen) => {
    const root = normalizeRoot(dir);
    if (!root || found.has(root.toLowerCase())) return;
    const projectRoot = path.dirname(root);
    const available = !!statOrNull(root)?.isDirectory();
    found.set(root.toLowerCase(), {
      id: projectId(root), root, projectRoot, available, seen: seen || '',
      repository: (typeof repository === 'string' && /^[\w.-]+\/[\w.-]+$/.test(repository)) ? repository : (available ? originRepository(projectRoot) : ''),
    });
  };
  for (const dir of roots) add(dir, '', '');
  const registry = sharedState ? readJson(path.join(sharedState, 'projects.json')) : null;
  if (registry && typeof registry === 'object') {
    for (const entry of Object.values(registry)) {
      if (entry && typeof entry === 'object') add(entry.root, entry.repository, entry.seen);
    }
  }
  return [...found.values()].map((p) => ({ ...p, label: p.repository || path.basename(p.projectRoot) }));
}

// ---- Ledger (read incrementally: only appended bytes are parsed) --------------------------------

const ledgers = new Map();

function readLedger(root) {
  const file = path.join(root, 'queue-ledger.jsonl');
  let state = ledgers.get(root);
  const st = statOrNull(file);
  if (!st?.isFile()) { ledgers.delete(root); return new Map(); }
  if (!state || st.size < state.pos || st.ino !== state.ino) { state = { pos: 0, ino: st.ino, runs: new Map() }; ledgers.set(root, state); }
  if (st.size > state.pos) {
    let fd = null;
    try {
      fd = fs.openSync(file, 'r');
      const buf = Buffer.alloc(st.size - state.pos);
      const n = fs.readSync(fd, buf, 0, buf.length, state.pos);
      const end = buf.lastIndexOf(10, n - 1);
      if (end >= 0) {
        state.pos += end + 1;
        for (const line of buf.subarray(0, end + 1).toString('utf8').split('\n')) applyLedgerLine(state.runs, line);
      }
    } catch (e) { /* the next poll tries again */ } finally { if (fd !== null) try { fs.closeSync(fd); } catch (e) { } }
  }
  return state.runs;
}

function applyLedgerLine(runs, line) {
  if (!line.trim()) return;
  let r;
  try { r = JSON.parse(line); } catch (e) { return; }
  if (!r || !Number.isSafeInteger(Number(r.issue)) || Number(r.issue) <= 0 || typeof r.run !== 'string' || !RUN_ID.test(r.run)) return;
  const key = `${Number(r.issue)}-${r.run}`;
  const entry = runs.get(key) || { issue: Number(r.issue), run: r.run };
  runs.set(key, entry);
  switch (r.kind) {
    case 'slot-start': entry.start = r; break;
    case 'slot-end': entry.end = r; break;
    case 'slot-recovered': case 'abort': entry.interrupted = r; break;
    case 'stop-issue': case 'stop-now': case 'stop-issue-claim': entry.stopped = r; break;
    case 'handover': entry.handover = r; break;
    default: break;
  }
}

// ---- Cost receipts and account capacity (shared state) ----------------------------------------

const costCache = { at: 0, files: new Map() };

function readCosts(dirs) {
  // run id -> receipts. Receipts carry no secrets; only the fields shown are kept.
  if (Date.now() - costCache.at > 10000) {
    costCache.at = Date.now();
    const seen = new Set();
    for (const dir of dirs) {
      let names = [];
      try { names = fs.readdirSync(path.join(dir, 'cost-v1')); } catch (e) { continue; }
      for (const name of names) {
        if (!/^[0-9a-f]{32}\.json$/.test(name)) continue;
        const file = path.join(dir, 'cost-v1', name);
        seen.add(file);
        const st = statOrNull(file);
        const old = costCache.files.get(file);
        if (!st || (old && old.mtime === st.mtimeMs)) continue;
        const raw = readJson(file);
        costCache.files.set(file, { mtime: st.mtimeMs, receipt: raw && raw.version === 1 ? pickReceipt(raw) : null });
      }
    }
    for (const file of [...costCache.files.keys()]) if (!seen.has(file)) costCache.files.delete(file);
  }
  const byRun = new Map();
  for (const { receipt } of costCache.files.values()) {
    if (!receipt || !receipt.run || !receipt.repo) continue;
    if (!byRun.has(receipt.run)) byRun.set(receipt.run, []);
    byRun.get(receipt.run).push(receipt);
  }
  return byRun;
}

function windowDelta(before, after, name) {
  const a = before && before[name], b = after && after[name];
  if (!a || !b || before.busy || after.busy || typeof a.used !== 'number' || typeof b.used !== 'number' ||
      !a.reset || a.reset !== b.reset || b.used < a.used) return null;
  return b.used - a.used;
}

function pickReceipt(raw) {
  const tokens = {};
  for (const k of ['input', 'cached', 'cache_write', 'output', 'reasoning']) {
    const v = raw.tokens && raw.tokens[k];
    if (typeof v === 'number' && Number.isFinite(v)) tokens[k] = v;
  }
  return {
    kind: String(raw.kind || ''), run: String(raw.run || ''), issue: Number(raw.issue), repo: String(raw.repo || ''),
    role: String(raw.role || ''), provider: String(raw.provider || ''), account: String(raw.account || ''), model: String(raw.model || ''), effort: String(raw.effort || ''),
    billing: String(raw.billing || ''), started: raw.started || '', ended: raw.ended || '',
    active: typeof raw.active === 'number' ? raw.active : null, tokens,
    fiveHour: windowDelta(raw.before, raw.after, 'FiveHour'), weekly: windowDelta(raw.before, raw.after, 'Weekly'),
    outcome: String(raw.outcome || ''),
  };
}

function readAccounts(sharedState, now = Date.now()) {
  const out = [];
  if (!sharedState) return out;
  const state = readJson(path.join(sharedState, 'account-state.json')) || {};
  const usage = readJson(path.join(sharedState, 'usage-cache.json')) || {};
  // Written when an account signs out, cleared when it reads again (AgentQueue.SignIn.ps1). One login can
  // serve several account names: the record's key is provider|profile folder.
  const signIn = Object.entries(readJson(path.join(sharedState, 'signin-needed.json')) || {}).filter(([, r]) => r && r.account);
  const pings = readJson(path.join(sharedState, 'last-ping.json')) || {};
  const keys = new Set([...Object.keys(state), ...Object.keys(usage), ...Object.keys(pings), ...signIn.map(([, r]) => String(r.account))]);
  for (const key of [...keys].sort()) {
    if (!/^[\w.-]+:[\w.-]+$/.test(key)) continue;
    const s = state[key] || {};
    const w = (usage[key] && usage[key].windows) || {};
    const observed = usage[key]?.at ?? w.ObservedAt;
    const ms = (seconds) => (typeof seconds === 'number' ? seconds * 1000 : null);
    const win = (x) => (x && typeof x.UsedPercent === 'number') ? { used: x.UsedPercent, resets: ms(x.ResetsAt), minutes: Number(x.WindowDurationMins) || 10080 } : null;
    const banked = (Array.isArray(w.Banked) ? w.Banked : []).filter((b) => b && b.Count > 0 && !(b.ExpiresAt * 1000 <= now && typeof b.ExpiresAt === 'number'))
      .map((b) => ({ count: Number(b.Count), label: String(b.Label || ''), starts: ms(b.StartsAt), expires: ms(b.ExpiresAt), used: typeof b.UsedPercent === 'number' ? b.UsedPercent : null }))
      .sort((a, b) => (a.expires ?? Infinity) - (b.expires ?? Infinity) || 0);
    const until = toTime(s.until);
    const signedOut = signIn.find(([login, r]) => r.account === key || (usage[key]?.home && login === `${key.split(':')[0]}|${usage[key].home}`));
    out.push({
      account: key,
      signInSince: signedOut ? String(signedOut[1].since || 'unknown') : '',
      cooldownUntil: until && until > now ? new Date(until).toISOString() : '',
      cooldownReason: until && until > now ? String(s.reason || '') : '',
      lastUsed: s.lastUsed || '',
      ping: typeof pings[key]?.at === 'number' ? { at: pings[key].at * 1000, status: String(pings[key].status || ''), failed: pings[key].failed === true } : null,
      fiveHour: win(w.FiveHour), weekly: win(w.Weekly), banked,
      usageAt: typeof observed === 'number' && Number.isFinite(new Date(observed * 1000).getTime()) ? new Date(observed * 1000).toISOString() : '',
    });
  }
  return out;
}

// The daily pings that are scheduled on this computer (Set-PingSchedule.ps1): ['05:00'].
function readPingTimes(sharedState) {
  const saved = (sharedState && readJson(path.join(sharedState, 'ping-schedule.json'))) || {};
  return [...new Set(Object.values(saved).map((s) => String(s?.at || '')).filter((at) => /^\d\d:\d\d$/.test(at)))].sort();
}

// ---- Runs --------------------------------------------------------------------------------------

const detailCache = new Map();   // root|issue-run -> { title, runtime, account, model, effort }

function runDetails(root, issue, run, trace, taskDir, traceSize) {
  // Read once per change: a run's packet and trace head are looked at again only when they grew.
  const key = `${root}|${issue}-${run}`;
  const cached = detailCache.get(key) || {};
  const seen = `${traceSize}|${taskDir ? 1 : 0}`;
  if ((cached.title && cached.model) || cached.seen === seen) return cached;
  const d = { ...cached, seen };
  const packet = taskDir ? readHead(path.join(taskDir, 'task.md'), 16384) : '';
  let m = /^# Task #\d+: (.+?)\s*$/m.exec(packet);
  if (m && !d.title) d.title = m[1];
  m = /^- Runtime: (\S+) \/ account (.+?) \/ model (.+?) \/ effort (\S+)/m.exec(packet);
  if (m && !d.model) Object.assign(d, { runtime: m[1], account: m[2], model: m[3], effort: m[4] });
  if ((!d.title || !d.model) && trace) {
    const head = readHead(trace);
    m = /^(?:\[[\d:]+\] )?===== Task #\d+: (.+?) =====\s*$/m.exec(head);
    if (m && !d.title) d.title = m[1];
    m = /^(?:\[[\d:]+\] )?Runtime: (\S+) \| account: (.+?) \| model: (.+?) \| effort: (\S+)/m.exec(head);
    if (m && !d.model) Object.assign(d, { runtime: m[1], account: m[2], model: m[3], effort: m[4] });
  }
  detailCache.set(key, d);
  return d;
}

function readSlotRecords(slotsDir) {
  const records = new Map();
  let names = [];
  if (!statOrNull(slotsDir)?.isDirectory()) return { records, logs: new Map() };
  try { names = fs.readdirSync(slotsDir); } catch (e) { return { records, logs: new Map() }; }
  const logs = new Map();
  for (const name of names) {
    let m = /^(\d+)\.json$/.exec(name);
    if (m && Number(m[1]) > 0) {
      const r = readJson(path.join(slotsDir, name));
      if (r && typeof r === 'object' && r.phase) records.set(Number(m[1]), r);
      continue;
    }
    m = LOG_NAME.exec(name);
    if (m) logs.set(`${Number(m[1])}-${m[2]}`, path.join(slotsDir, name));
  }
  return { records, logs };
}

function classify({ record, ledger, watcherAlive, now }) {
  // -> { state, outcome, reason, notes[] }. States: running, done, blocked, failed, crashed, waited,
  // interrupted, stopped, unknown. Unknown is reported as such, never guessed.
  const notes = [];
  if (record && record.phase !== 'finished' && !ledger?.end) {
    const started = toTime(record.started);
    const alive = pidAlive(record.pid) || pidAlive(record.launcher_pid) ||
      (record.phase === 'reserved' && watcherAlive && started && now - started < 120000);
    if (alive) {
      if (!watcherAlive && record.phase !== 'serial') notes.push('the slot process exists but no watcher is running; it may be a recycled process id');
      return { state: 'running', outcome: '', reason: '', notes };
    }
    if (!ledger || !(ledger.end || ledger.interrupted || ledger.stopped)) {
      notes.push(`stale slot record: phase '${record.phase}' but its process is gone (the next watcher start recovers it)`);
      return { state: 'interrupted', outcome: '', reason: '', notes };
    }
  }
  if (ledger && ledger.end) {
    const outcome = String(ledger.end.outcome || '');
    const state = { done: 'done', blocked: 'blocked', failed: 'failed', crashed: 'crashed', wait: 'waited' }[outcome] || (outcome ? outcome : 'unknown');
    return { state, outcome, reason: String(ledger.end.reason || ''), notes };
  }
  if (ledger && ledger.stopped) return { state: 'stopped', outcome: 'stopped', reason: `${ledger.stopped.kind} (${ledger.stopped.mode || ''})`, notes };
  if (ledger && ledger.interrupted) {
    return { state: 'interrupted', outcome: 'interrupted', reason: String(ledger.interrupted.why || (ledger.interrupted.recovery ? `work kept on ${ledger.interrupted.recovery}` : 'slot recovered after an interruption')), notes };
  }
  if (record && record.phase === 'finished') return { state: String(record.outcome || 'unknown'), outcome: String(record.outcome || ''), reason: String(record.reason || ''), notes };
  notes.push('no end record in the ledger and no live slot: outcome unknown');
  return { state: 'unknown', outcome: '', reason: '', notes };
}

function scanProject(project, { days = 3, now = Date.now(), costs = new Map() } = {}) {
  const root = project.root;
  if (!project.available) throw new Error('Registered queue folder missing or inaccessible');
  const slotsDir = path.join(root, 'slots');
  const { records, logs } = readSlotRecords(slotsDir);
  const serial = readJson(path.join(root, 'active-task.json'));
  if (serial?.issue_number && !records.has(Number(serial.issue_number))) {
    records.set(Number(serial.issue_number), { ...serial, phase: 'serial' });
  }
  const taskDirs = new Map();
  try {
    for (const ent of fs.readdirSync(root, { withFileTypes: true })) {
      const m = ent.isDirectory() && TASK_DIR.exec(ent.name);
      if (m) taskDirs.set(`${Number(m[1])}-${m[2]}`, path.join(root, ent.name));
    }
  } catch (e) { /* listed as missing below */ }
  const ledger = readLedger(root);
  const watcherFile = readJson(path.join(root, 'watcher.json'));
  const watcherAlive = !!(watcherFile && pidAlive(watcherFile.pid));
  const watcherUpdated = watcherFile ? toTime(watcherFile.updated) : null;

  const keys = new Set([...logs.keys(), ...taskDirs.keys(), ...ledger.keys()]);
  for (const [issue, r] of records) if (typeof r.run_id === 'string' && RUN_ID.test(r.run_id)) keys.add(`${issue}-${r.run_id}`);
  const cutoff = days > 0 ? now - days * 86400000 : -Infinity;
  const attempts = new Map();
  for (const key of keys) { const issue = Number(key.split('-')[0]); attempts.set(issue, (attempts.get(issue) || 0) + 1); }

  const runs = [];
  for (const key of keys) {
    const dash = key.indexOf('-');
    const issue = Number(key.slice(0, dash)), run = key.slice(dash + 1);
    const record = records.has(issue) && records.get(issue).run_id === run ? records.get(issue) : null;
    const startGuess = runStartTime(run);
    const live = record && record.phase !== 'finished';
    if (!live && startGuess !== null && startGuess < cutoff) continue;
    const matching = (costs.get(run) || []).filter((x) => x.issue === issue && x.repo.toLowerCase() === project.repository.toLowerCase());
    const receipts = matching.filter((x) => x.kind === 'attempt');
    const worker = receipts.find((x) => x.role === 'implement');
    const task = matching.find((x) => x.kind === 'task' && x.ended && x.outcome);
    let l = ledger.get(key) || null;
    // Legacy serial runs don't write slot-end. Their completed task receipt records the outcome.
    if (task && !record && !l?.end && !l?.interrupted && !l?.stopped) {
      l = { ...l, end: { at: task.ended, outcome: task.outcome } };
    }
    const candidate = logs.has(key) ? statOrNull(logs.get(key)) : null;
    const traceStat = candidate?.isFile() ? candidate : null;
    const trace = traceStat ? logs.get(key) : '';
    const taskDir = taskDirs.get(key) || '';
    const c = classify({ record, ledger: l, watcherAlive, now });
    const d = runDetails(root, issue, run, trace, taskDir, traceStat ? traceStat.size : -1);
    const round = taskDir && path.join(taskDir, record?.round > 1 ? `round-${Number(record.round)}` : '');
    const modified = (name) => (round && statOrNull(path.join(round, name))?.mtimeMs) || 0;
    const lastActivity = Math.max(traceStat?.mtimeMs || 0, modified('events.jsonl'), modified('status.json'),
      toTime(record?.updated) || 0, toTime(l?.end?.at) || 0) || null;
    const started = (record && toTime(record.started)) || startGuess;
    let ended = null;
    if (c.state !== 'running') {
      ended = (l && l.end && toTime(l.end.at)) || (l && l.interrupted && toTime(l.interrupted.at)) || (l && l.stopped && toTime(l.stopped.at)) ||
        (record && record.phase === 'finished' && toTime(record.updated)) || null;
    }
    const notes = [...c.notes];
    if (!trace) notes.push('readable slot trace unavailable on disk');
    // The slot creates its task folder once the claim is won, after it chose an account and checked out its worktree.
    const beforeClaim = c.state === 'running' && ['reserved', 'account'].includes(record.phase);
    if (!taskDir && !beforeClaim) notes.push('task folder unavailable on disk');
    const title = record?.title || l?.end?.title || l?.interrupted?.title || d.title || '';
    if (!title) notes.push('title not recorded locally');
    if (c.state === 'running' && watcherFile && watcherUpdated && now - watcherUpdated > 180000) notes.push('the watcher has not updated watcher.json for over 3 minutes');
    runs.push({
      key: `${project.id}/${issue}/${run}`, issue, run,
      attempt: 0, attempts: attempts.get(issue) || 1,
      title,
      state: c.state, outcome: c.outcome, reason: c.reason,
      phase: live ? String(record.phase || '') : '', step: live ? String(record.step || '') : '', stepDetail: live ? String(record.step_detail || '') : '',
      runtime: d.runtime || worker?.provider || record?.provider || (l?.start?.agent !== 'auto' && l?.start?.agent) || '',
      account: (record && (record.phase === 'review' ? record.reviewer_account : record.account)) || l?.start?.account || d.account || worker?.account || '',
      // The issue's own account pin (`account:`), when it had one; account above is what the run actually used.
      requestedAccount: ((v) => (v && v !== 'auto' ? String(v) : ''))(record?.requested_account || l?.start?.requested_account),
      model: d.model || worker?.model || '', effort: d.effort || worker?.effort || '', difficulty: record?.difficulty || '',
      started: started ? new Date(started).toISOString() : '', ended: ended ? new Date(ended).toISOString() : '',
      lastActivity: lastActivity ? new Date(lastActivity).toISOString() : '',
      activeMinutes: record && typeof record.agent_minutes === 'number' ? record.agent_minutes : null,
      hasTrace: !!trace, traceBytes: traceStat ? traceStat.size : 0, hasTaskDir: !!taskDir,
      cost: receipts.length ? summarizeCost(receipts) : null,
      notes,
    });
  }
  // Attempt numbers per issue, oldest first, over every run on disk (not only the shown window).
  const byIssue = new Map();
  for (const key of keys) { const [i, ...rest] = key.split('-'); if (!byIssue.has(i)) byIssue.set(i, []); byIssue.get(i).push(rest.join('-')); }
  for (const list of byIssue.values()) list.sort();
  for (const r of runs) r.attempt = byIssue.get(String(r.issue)).indexOf(r.run) + 1;
  // A run that ended before its claim recorded no title: another attempt of the issue names it.
  for (const r of runs) {
    if (r.title) continue;
    const sibling = runs.find((x) => x.issue === r.issue && x.title);
    if (!sibling) continue;
    r.title = sibling.title;
    r.notes = r.notes.filter((n) => n !== 'title not recorded locally').concat('title taken from another attempt of this issue');
  }
  runs.sort((a, b) => {
    const ra = a.state === 'running', rb = b.state === 'running';
    if (ra !== rb) return ra ? -1 : 1;
    if (a.run !== b.run) return a.run < b.run ? 1 : -1;
    return a.issue - b.issue;
  });

  const holds = readJson(path.join(root, 'holds.json')) || {};
  const idle = watcherFile && watcherFile.idle && typeof watcherFile.idle === 'object' ? watcherFile.idle : null;
  return {
    id: project.id, label: project.label, repository: project.repository, root: project.root,
    watcher: watcherFile ? {
      alive: watcherAlive, state: String(watcherFile.state || ''), parallel: watcherFile.parallel || null,
      started: watcherFile.started || '', updated: watcherFile.updated || '',
      stale: watcherAlive && watcherUpdated !== null && now - watcherUpdated > 180000,
    } : null,
    paused: !!statOrNull(path.join(root, 'PAUSE')), stopRequested: !!statOrNull(path.join(root, 'STOP_AFTER_CURRENT')),
    queue: idle ? {
      at: idle.at || '', ready: idle.ready, eligible: idle.eligible, notAdmissible: Number(idle.not_admissible) || 0, note: String(idle.note || ''),
      issues: Array.isArray(idle.issues) ? idle.issues.map((x) => ({ issue: Number(x.n), title: String(x.title || ''), admissible: x.admissible !== false, why: [].concat(x.why || []).map(String) })) : [],
      cooldowns: Array.isArray(idle.cooldowns) ? idle.cooldowns.map(String) : [],
    } : null,
    waits: watcherFile && watcherFile.deferred && typeof watcherFile.deferred === 'object'
      ? Object.entries(watcherFile.deferred).filter(([, w]) => toTime(w?.until) > now).map(([n, w]) => ({ issue: Number(n), until: String(w.until), reason: String(w.reason || '') })) : [],
    holds: Object.entries(holds).map(([n, h]) => ({ issue: Number(n), repair: h && h.repair ? Number(h.repair) : null, reason: String((h && h.reason) || '') })),
    runs,
  };
}

function summarizeCost(receipts) {
  const tokens = {};
  let active = 0, activeKnown = false, fiveHour = 0, weekly = 0, fiveKnown = false, weekKnown = false;
  for (const r of receipts) {
    if (r.kind !== 'attempt') continue;
    for (const [k, v] of Object.entries(r.tokens)) tokens[k] = (tokens[k] || 0) + v;
    if (r.active !== null) { active += r.active; activeKnown = true; }
    if (r.fiveHour !== null) { fiveHour += r.fiveHour; fiveKnown = true; }
    if (r.weekly !== null) { weekly += r.weekly; weekKnown = true; }
  }
  return {
    attempts: receipts.filter((r) => r.kind === 'attempt').map((r) => ({ role: r.role, account: r.account, model: r.model, effort: r.effort, billing: r.billing, ended: !!r.ended })),
    tokens, activeSeconds: activeKnown ? active : null, fiveHourPercent: fiveKnown ? fiveHour : null, weeklyPercent: weekKnown ? weekly : null,
  };
}

// ---- One run's files and their content ----------------------------------------------------------

function findRun(project, issue, run) {
  if (!Number.isInteger(issue) || issue <= 0 || !RUN_ID.test(run) || !statOrNull(project.root)?.isDirectory()) return null;
  const trace = path.join(project.root, 'slots', `${issue}-${run}.log`);
  const taskDir = path.join(project.root, `task-${issue}-${run}`);
  const traceStat = statOrNull(path.dirname(trace))?.isDirectory() && statOrNull(trace), taskStat = statOrNull(taskDir);
  return { trace: traceStat && traceStat.isFile() ? trace : '', taskDir: taskStat && taskStat.isDirectory() ? taskDir : '' };
}

function describeFile(rel) {
  const base = rel.split('/').pop();
  if (base === 'events.jsonl') return 'provider events (raw)';
  if (base === 'stderr.log') return 'agent stderr';
  if (/^publication-/i.test(rel)) return 'publication';
  if (/^gate-\d+\.(out|err)$/.test(base)) return 'gate output';
  if (/review/i.test(rel)) return 'review';
  if (base === 'processes.log') return 'processes';
  if (base === 'task.md' || base === 'prompt.md') return 'task packet';
  return '';
}

function listRunFiles(project, issue, run, requestedId = null) {
  // Only queue output under this exact run. Never follow links or expose arbitrary task artifacts.
  const found = findRun(project, issue, run);
  if (!found) return null;
  const files = [];
  if (found.trace && !requestedId) {
    const st = statOrNull(found.trace);
    files.push({ id: 'trace', name: `slots/${issue}-${run}.log`, kind: 'readable trace', size: st ? st.size : 0, mtime: st ? st.mtime.toISOString() : '', path: found.trace });
  }
  if (found.taskDir) {
    const walk = (dir, rel) => {
      let entries = [];
      try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch (e) { return; }
      for (const ent of entries) {
        const full = path.join(dir, ent.name), relName = rel ? `${rel}/${ent.name}` : ent.name;
        if (ent.isSymbolicLink()) continue;
        // Chunk reads only need the requested branch. Match entries from disk so a
        // client-supplied path is never used to open a file or follow a junction.
        if (ent.isDirectory()) {
          if (!requestedId || requestedId.startsWith(`task/${relName}/`)) walk(full, relName);
          continue;
        }
        if (requestedId && requestedId !== `task/${relName}`) continue;
        if (!ent.isFile() || !/^(?:.+\.(?:out|err|log|jsonl)|(?:task|prompt)\.md|(?:[\w-]+-result|result|permissions|review-wait|status)\.json)$/i.test(ent.name)) continue;
        const st = statOrNull(full);
        if (!st?.isFile()) continue;
        files.push({ id: `task/${relName}`, name: `task-${issue}-${run}/${relName}`, kind: describeFile(relName), size: st ? st.size : 0, mtime: st ? st.mtime.toISOString() : '', path: full });
      }
    };
    walk(found.taskDir, '');
  }
  const rank = (f) => (f.id === 'trace' ? 0 : f.kind === 'provider events (raw)' ? 1 : f.kind === 'agent stderr' ? 2 : f.kind ? 3 : 4);
  files.sort((a, b) => rank(a) - rank(b) || a.id.localeCompare(b.id));
  return { ...found, files };
}

function resolveRunFile(project, issue, run, fileId) {
  // Only a file listRunFiles returned, and only inside the project's state root.
  if (typeof fileId !== 'string' || (fileId !== 'trace' && !fileId.startsWith('task/'))) return null;
  // Reading the trace should not require a directory walk per chunk.
  const listing = fileId === 'trace' ? findRun(project, issue, run) : listRunFiles(project, issue, run, fileId);
  if (!listing) return null;
  const file = fileId === 'trace' ? listing.trace && { id: 'trace', path: listing.trace } : listing.files.find((f) => f.id === fileId);
  if (!file) return null;
  try {
    const real = fs.realpathSync(file.path), base = fs.realpathSync(project.root);
    if (!real.toLowerCase().startsWith(base.toLowerCase() + path.sep)) return null;
  } catch (e) { return null; }
  return file;
}

function utf8SafeEnd(buf, len) {
  // Never end a chunk inside a multi-byte UTF-8 sequence (a writer may be mid-character).
  let i = len - 1;
  while (i >= 0 && len - i <= 4 && (buf[i] & 0xc0) === 0x80) i--;
  if (i < 0 || len - i > 4) return len;
  const b = buf[i];
  const need = b >= 0xf0 ? 4 : b >= 0xe0 ? 3 : b >= 0xc0 ? 2 : 1;
  return len - i < need ? i : len;
}

function readChunk(file, from, max, previousVersion) {
  // Bytes [from, from+max) of the file as text, ended on a character boundary. `next` is where the
  // following read starts; the client keeps an unfinished last line until its newline arrives.
  from = Math.max(0, Math.floor(Number(from) || 0));
  max = Math.min(MAX_CHUNK, Math.max(1024, Math.floor(Number(max) || 1024 * 1024)));
  let fd = null;
  try {
    fd = fs.openSync(file, 'r');
    const { size, ino, mtimeMs } = fs.fstatSync(fd);
    // Trace and provider logs append. JSON snapshots (notably status.json) are rewritten in place.
    const version = file.endsWith('.json') ? `${ino}-${mtimeMs}` : String(ino);
    if (from > size || (from && previousVersion && previousVersion !== version)) return { size, from, next: 0, text: '', reset: true };
    const want = Math.min(max, size - from);
    const buf = Buffer.alloc(want);
    let n = 0;
    while (n < want) { const got = fs.readSync(fd, buf, n, want - n, from + n); if (got <= 0) break; n += got; }
    const end = utf8SafeEnd(buf, n);
    let start = 0;
    if (from === 0 && end >= 3 && buf[0] === 0xef && buf[1] === 0xbb && buf[2] === 0xbf) start = 3;
    return { size, version, from, next: from + end, text: buf.subarray(start, end).toString('utf8'), reset: false };
  } finally { if (fd !== null) try { fs.closeSync(fd); } catch (e) { } }
}

function watcherAlive(project) {
  const watcher = readJson(path.join(project.root, 'watcher.json'));
  return !!(watcher && pidAlive(watcher.pid));
}

function lastQueueActivity(project) {
  // The ledger grows when a run starts or ends.
  return statOrNull(path.join(project.root, 'queue-ledger.jsonl'))?.mtimeMs || 0;
}

function readLines(file, from, each, max = 16 * 1024 * 1024) {
  // Whole lines from byte `from`; returns where the next read starts (an unfinished last line stays).
  let fd = null;
  try {
    fd = fs.openSync(file, 'r');
    const buf = Buffer.alloc(Math.max(0, Math.min(max, fs.fstatSync(fd).size - from)));
    const n = buf.length ? fs.readSync(fd, buf, 0, buf.length, from) : 0;
    const end = buf.subarray(0, n).lastIndexOf(10);
    if (end < 0) return n === max ? from + n : from;   // one line longer than max: skipped
    for (const line of buf.subarray(0, end).toString('utf8').split('\n')) if (line) each(line);
    return from + end + 1;
  } catch (e) { return from; } finally { if (fd !== null) try { fs.closeSync(fd); } catch (e) { } }
}

function eventFiles(project, issue, run) {
  // The implementer's provider events, first round first.
  const listing = listRunFiles(project, issue, run);
  const round = (id) => Number((/^task\/round-(\d+)\//.exec(id) || [])[1] || 1);
  return (listing ? listing.files : []).filter((f) => /^task\/(?:round-\d+\/)?events\.jsonl$/.test(f.id))
    .sort((a, b) => round(a.id) - round(b.id)).map((f) => ({ path: f.path, size: f.size, mtime: Date.parse(f.mtime) }));
}

module.exports = { watcherAlive, lastQueueActivity, readLines, eventFiles, discoverProjects, scanProject, readCosts, readAccounts, readAudit, readPingTimes, listRunFiles, resolveRunFile, readChunk, RUN_ID };
