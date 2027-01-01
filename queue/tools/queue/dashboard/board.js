'use strict';
// The board: one project's GitHub issues in five lanes, joined with the queue's local runs (model.js) and
// the app threads started from the board or attached to it (threads.js). README.md, "Dashboard".
//
//   backlog   open, not queued: nobody works on it, or the owner put a waiting card aside
//   queued    agent:ready: the watcher takes it when a slot and an account are free
//   working   a queue run is alive, or an app thread is in the middle of a turn, has agents in the background
//             or declared a wait for queue issues
//   waiting   the owner has to do something: a thread ended its turn, or the queue parked the issue
//   done      closed in the last DONE_DAYS days

const fs = require('fs');
const path = require('path');
const { createHash } = require('crypto');
const model = require('./model.js');
const github = require('./github.js');
const threads = require('./threads.js');
const night = require('./nightshift.js');

// Slot steps in the owner's words; any other step shows as it is.
const STEPS = { agent: 'Implementing', claimed: 'Starting', gates: 'Running checks', gating: 'Running checks', review: 'In review', commit: 'Committing', publish: 'Publishing', judgment: 'Deciding what to do next', preserve: 'Saving the work' };
const DONE_DAYS = 7, OPEN_MS = 20000, CLOSED_MS = 120000;
const PARKED = {
  'agent:blocked': 'The queue needs your decision.',
  'agent:needs-human-validation': 'Finished: test it, then merge or close it.',
  'agent:source-failed': 'Checks failed. The work is kept.',
  'agent:infra-blocked': 'Stopped by a machine or tooling problem. The work is kept.',
};

class Refused extends Error { constructor(message, status = 409) { super(message); this.status = status; } }

function createBoard({ sharedState }) {
  const store = threads.createStore(sharedState);
  const cache = new Map();   // project id -> { open, closed, openAt, closedAt, error, busy }

  // ---- Images: the page asks by id, and an id exists only for an image an issue or comment links ----

  const IMAGE = /!\[[^\]]*\]\(\s*<?(https:\/\/[^)\s>]+)>?[^)]*\)|<img\b[^>]*?\bsrc=["'](https:\/\/[^"']+)["'][^>]*>/gi;
  const imageUrls = new Map();   // id -> { project, url }
  const imageData = new Map();   // id -> { at, size, load }, oldest use first
  const IMAGE_MEMORY = 96 * 1024 * 1024;

  function imagesIn(project, s, text) {
    const out = {};   // url -> id
    if (s) for (const m of String(text || '').matchAll(IMAGE)) {
      const url = m[1] || m[2];
      if (out[url] || !github.imageAllowed(s, url)) continue;
      const id = createHash('sha256').update(`${project.id} ${url}`).digest('hex').slice(0, 32);
      imageUrls.set(id, { project: project.id, url });
      out[url] = id;
    }
    return out;
  }

  // The screenshots a run left in this issue's evidence folder, newest first: [{ id, name }].
  function evidenceImages(project, issue) {
    const dir = path.join(project.root, 'evidence', String(issue));
    let real = '', files = [];
    try { real = fs.realpathSync(dir); files = fs.readdirSync(dir, { recursive: true, withFileTypes: true }); } catch (e) { return []; }
    return files.filter((f) => f.isFile() && /\.(png|jpe?g|webp|gif)$/i.test(f.name)).map((f) => {
      try {
        const file = fs.realpathSync(path.join(f.parentPath || f.path, f.name));   // never a link that leads out of the folder
        return file.startsWith(real + path.sep) ? { file, name: path.relative(real, file), at: fs.statSync(file).mtimeMs } : null;
      } catch (e) { return null; }
    }).filter(Boolean).sort((a, b) => b.at - a.at).slice(0, 24).map((f) => {
      const id = createHash('sha256').update(`${project.id} ${f.file} ${f.at}`).digest('hex').slice(0, 32);
      imageUrls.set(id, { project: project.id, file: f.file });
      return { id, name: f.name };
    });
  }

  function image(project, id) {
    const known = imageUrls.get(id);
    if (!known || known.project !== project.id) return Promise.reject(new Refused('no such image', 404));
    let entry = imageData.get(id);
    if (!entry || (entry.failed && Date.now() - entry.at > 5 * 60000)) {
      entry = { at: Date.now(), size: 0, failed: false };
      entry.load = (known.file ? Promise.resolve().then(() => github.localImage(known.file)) : github.settings(project).then((s) => github.image(s, known.url))).then((r) => { entry.size = r.data.length; return r; }, (e) => { entry.failed = true; throw new Refused(e.message, 404); });
    }
    imageData.delete(id); imageData.set(id, entry);
    let total = 0;
    for (const e of imageData.values()) total += e.size;
    for (const [key, e] of imageData) { if (total <= IMAGE_MEMORY || key === id) break; total -= e.size; imageData.delete(key); }
    return entry.load;
  }

  // For the repository tabs: active when its queue is on or an app thread is in the middle of a turn.
  function activity(project) {
    const queueOn = model.watcherAlive(project);
    const mine = store.forProject(project.id).map((t) => threads.inspect(store, t, project.projectRoot));
    return { queueOn, active: queueOn || mine.some((t) => t.state === 'working'), last: Math.max(model.lastQueueActivity(project), 0, ...mine.map((t) => Date.parse(t.lastActivity) || 0)) };
  }

  function refresh(project, force = false) {
    const c = cache.get(project.id) || { open: null, closed: [], openAt: 0, closedAt: 0, error: '', busy: null };
    cache.set(project.id, c);
    if (c.busy) return force ? c.busy.then(() => refresh(project, true)) : c.busy;
    const now = Date.now();
    if (!force && now - c.openAt < OPEN_MS) return Promise.resolve(c);
    c.busy = (async () => {
      try {
        c.settings = await github.settings(project);
        const wantClosed = force || now - c.closedAt > CLOSED_MS;
        const [open, closed] = await Promise.all([github.openIssues(c.settings), wantClosed ? github.closedIssues(c.settings, DONE_DAYS) : c.closed]);
        Object.assign(c, { open, closed, error: '', closedAt: wantClosed ? now : c.closedAt });
      } catch (e) { c.error = e.message; }
      c.openAt = Date.now(); c.busy = null;
      return c;
    })();
    return c.busy;
  }

  function threadCard(project, thread) {
    const t = threads.inspect(store, thread, project.projectRoot);
    // The newest message, not the file's time: opening a thread in its app can touch the file.
    const lastMessage = t.messages.findLast((m) => m.at)?.at || thread.started;
    return { lastMessage, app: thread.app, model: t.model || '', effort: t.effort || '', state: t.state, note: t.note, started: thread.started, lastActivity: t.lastActivity, canOpen: !!threads.openLink(thread) };
  }

  // Who works, or last worked, on it. A run records its reviewer's account, but not the reviewer's model.
  function worker(source, thread, runs) {
    if (thread && source === thread.app) return thread.model ? { agent: thread.app, model: thread.model, effort: thread.effort } : null;
    const run = source === 'queue' && (runs.find((r) => r.state === 'running') || runs.find((r) => r.model));
    if (!run) return null;
    const agent = (account) => String(account || '').split(':')[0];
    if (run.state === 'running' && run.phase === 'review') return agent(run.account) ? { agent: agent(run.account), model: '', effort: '', reviewing: true } : null;
    const now = run.state === 'running' && run.cost?.attempts.findLast((a) => !a.ended && a.model);
    if (now) return { agent: agent(now.account) || run.runtime, model: now.model, effort: now.effort };
    return run.runtime || run.model ? { agent: run.runtime, model: run.model, effort: run.effort } : null;
  }

  const tags = (issue) => (issue.labels || []).map((l) => ({ name: l.name, color: /^[0-9a-f]{6}$/i.test(l.color || '') ? l.color : '' }));

  const dependencies = (body) => {
    const block = (/```ya?ml\s*\r?\n([\s\S]*?)\r?\n```/.exec(body || '') || [])[1] || '';
    return ((/^depends_on:[ \t]*(.*)$/m.exec(block) || [])[1] || '').match(/\d+/g)?.map(Number) || [];
  };
  const priority = (body) => Number((/^priority:[ \t]*(\d+)/m.exec(body || '') || [])[1] ?? 50);

  function card(project, scan, c, issue, openNumbers) {
    const s = c.settings;
    const labels = github.names(issue);
    const runs = scan.runs.filter((r) => r.issue === issue.number && r.state !== 'waited');
    const live = runs.find((r) => r.state === 'running');
    const last = live || runs[0];
    const record = store.forIssue(project.id, issue.number);
    const thread = record && threadCard(project, record);
    if (record) threads.nameCodex(store, record, issue.title);
    const author = issue.author?.login || '';
    const out = {
      issue: issue.number, title: s && issue.title.startsWith(s.titlePrefix) ? issue.title.slice(s.titlePrefix.length).trim() : issue.title,
      labels: tags(issue), images: Object.values(imagesIn(project, s, issue.body)), author, trusted: !s || s.trusted.includes(author.toLowerCase()),
      queued: labels.includes('agent:ready'), source: '', lane: 'backlog', note: '', since: issue.updatedAt, order: 0, thread,
      run: last ? { run: last.run, runtime: last.runtime, model: last.model, phase: last.phase, step: last.step, stepDetail: last.stepDetail, started: last.started, lastActivity: last.lastActivity, state: last.state } : null,
    };
    const parked = Object.keys(PARKED).find((l) => labels.includes(l));
    const app = thread ? thread.app : '';
    const sent = thread && thread.state !== 'unsent' ? app : '';   // a draft that was never sent did none of the work
    if (issue.closedAt) Object.assign(out, { lane: 'done', source: sent || (runs.length || labels.includes('agent:done') ? 'queue' : ''), since: issue.closedAt, note: issue.stateReason === 'NOT_PLANNED' ? 'Closed as not planned.' : '' });
    else if (live) Object.assign(out, { lane: 'working', source: 'queue', since: live.started, note: [STEPS[live.step || live.phase] || live.step || live.phase, live.stepDetail].filter(Boolean).join(': ') });
    else if (labels.includes('agent:running')) Object.assign(out, { lane: 'working', source: 'queue', note: 'Claimed, but no run is alive on this computer.' });
    else if (out.queued) {
      const wait = scan.waits.find((w) => w.issue === issue.number), hold = scan.holds.find((h) => h.issue === issue.number);
      const idle = scan.queue?.issues.find((q) => q.issue === issue.number);
      const deps = dependencies(issue.body).filter((n) => openNumbers.has(n));
      Object.assign(out, {
        lane: 'queued', source: 'queue', order: priority(issue.body),
        note: deps.length ? `Waits for ${deps.map((n) => `#${n}`).join(', ')}.` : hold ? `Held${hold.repair ? ` by repair #${hold.repair}` : ''}${hold.reason ? `: ${hold.reason}` : ''}`
          : wait ? `Tries again at ${new Date(wait.until).toTimeString().slice(0, 5)}${wait.reason ? `: ${wait.reason}` : ''}` : idle && !idle.admissible ? `The queue cannot take it: ${idle.why.join('; ')}` : '',
      });
    }
    else if (thread) Object.assign(out, { lane: thread.state === 'working' ? 'working' : 'waiting', source: app, note: thread.note, since: thread.lastActivity });
    else if (parked) Object.assign(out, { lane: 'waiting', source: 'queue', note: last?.reason && parked !== 'agent:needs-human-validation' ? last.reason : PARKED[parked], since: last?.lastActivity || issue.updatedAt });
    else if (issue.title.startsWith('[decision]')) Object.assign(out, { lane: 'waiting', source: 'queue', note: 'The queue needs your decision.' });
    const shift = scan.nightShift;
    const nightTask = shift?.jobs.flatMap((j) => j.tasks).find((t) => t.issue === issue.number);
    if (nightTask || shift?.filed.includes(issue.number)) {
      out.night = nightTask || { issue: issue.number, state: 'ended' };
      const received = `Decision received. ${scan.watcher?.alive ? 'The queue carries it out at its next poll.' : 'No queue is running for this project: it carries it out once you start it.'}`;
      if (out.lane === 'waiting' && nightTask?.state === 'held') out.note = nightTask.pending ? received : nightTask.notice || `${nightTask.title ? `${nightTask.title.replace(/[.\s]+$/, '')}. Accept` : 'Finished: accept'} it, ask for changes or refuse it.`;
      else if (out.lane === 'queued' && nightTask?.accepted) out.note = 'You accepted it. The queue publishes it next.';
      else if (out.lane === 'queued' && nightTask?.asked) out.note = `An agent continues with your message.${out.note ? ` ${out.note}` : ''}`;
      else if (out.lane === 'working' && nightTask?.notice) out.note = [nightTask.notice, out.note].filter(Boolean).join(' ');
    }
    // Put aside until its thread or the queue does something new.
    const aside = out.lane === 'waiting' && Date.parse(store.aside(project.id, issue.number));
    if (aside && !(Date.parse(thread?.lastMessage) > aside) && !(Date.parse(last?.started) > aside)) {
      Object.assign(out, { lane: 'backlog', aside: true, note: 'Put aside. It comes back when its thread or the queue continues.', since: new Date(aside).toISOString() });
    }
    out.worker = out.lane === 'queued' ? null : worker(out.source, thread, runs);
    return out;
  }

  // Without GitHub the queue's own records still say what runs and what ended.
  function localIssues(scan) {
    const byIssue = new Map();
    for (const r of scan.runs) if (r.state !== 'waited' && !byIssue.has(r.issue)) byIssue.set(r.issue, r);
    return [...byIssue.values()].map((r) => ({
      number: r.issue, title: r.title || '(title not recorded)', author: null, body: '', updatedAt: r.lastActivity || r.started,
      labels: r.state === 'running' || r.state === 'done' ? [] : [{ name: 'agent:blocked' }], closedAt: r.state === 'done' ? r.ended || r.started : null,
    }));
  }

  async function state(project, scan0) {
    const scan = { ...scan0, nightShift: night.read(project.root) };
    const c0 = cache.get(project.id);
    const pending = refresh(project);
    const c = c0 && (c0.open || c0.error) ? c0 : await pending;   // the first look waits, later ones show what is known
    // Closed issues come from GitHub's search, which can lag: one closed from here stays known meanwhile.
    const recent = [...(c.recent || new Map()).values()].filter((r) => Date.now() - Date.parse(r.closedAt) < 10 * 60000 && !((c.open || []).find((i) => i.number === r.number)?.updatedAt > r.closedAt));
    const issues = c.open ? [...recent, ...c.open, ...c.closed] : localIssues(scan);
    const openNumbers = new Set((c.open || []).map((i) => i.number));
    const seen = new Set();
    const cards = issues.filter((i) => !seen.has(i.number) && seen.add(i.number)).map((i) => card(project, scan, c, i, openNumbers));
    return { id: project.id, label: project.label, repository: project.repository, githubError: c.error, prefix: c.settings?.titlePrefix || '',
      watcher: scan.watcher, paused: scan.paused, stopRequested: scan.stopRequested, runs: scan.runs, cards, nightShift: scan.nightShift };
  }

  // ---- One task's details ----------------------------------------------------------------------

  const details = new Map();    // project/issue -> { at, issue }: GitHub is asked at most every 10 s
  const runReads = new Map();   // events file -> { pos, state }

  function runMessages(project, issue, run) {
    const dir = path.join(project.root, `task-${issue}-${run}`);
    const started = Date.parse(run.replace(/^(\d{4})(\d\d)(\d\d)-(\d\d)(\d\d)(\d\d)-.*$/, '$1-$2-$3T$4:$5:$6'));
    const out = [];
    for (const file of model.eventFiles(project, issue, run)) {
      let r = runReads.get(file.path);
      if (!r || file.size < r.pos) { r = { pos: 0, state: threads.newState('claude') }; runReads.set(file.path, r); }
      while (r.pos < file.size) {
        const chunk = model.readLines(file.path, r.pos, (line) => applyEvent(r.state, line));
        if (chunk === r.pos) break;
        r.pos = chunk;
      }
      const messages = r.state.messages.filter((m) => m.who !== 'you');
      // Codex events of older runs carry no time. Spread them over the run so that comments land in about the right place.
      const from = out.length ? out.at(-1).sort : started, to = file.mtime;
      messages.forEach((m, i) => out.push({ ...m, sort: Date.parse(m.at) || from + ((to - from) * (i + 1)) / (messages.length + 1) }));
    }
    return out;
  }

  function applyEvent(st, line) {
    let j; try { j = JSON.parse(line); } catch (e) { return; }
    if (j.type === 'item.completed' && j.item) {
      if (j.item.type === 'agent_message') {
        // The last message is the structured result; its summary is the readable part.
        let text = j.item.text;
        if (/^\s*\{/.test(text)) try { const v = JSON.parse(text); text = v.summary || text; } catch (e) { /* plain text */ }
        threads.say(st, 'agent', text, j.timestamp);
      } else if (j.item.type === 'command_execution') threads.say(st, 'step', threads.toolLine('command', { command: j.item.command }), j.timestamp);
      else if (j.item.type === 'file_change') threads.say(st, 'step', `edit: ${[].concat(j.item.changes || []).map((x) => x.path).join(', ')}`, j.timestamp);
    } else threads.applyClaude(st, j);
  }

  function deliveries(project, run) {
    const file = path.join(project.root, 'live-refinements', `${run}.json`);
    try {
      const j = JSON.parse(fs.readFileSync(file, 'utf8').replace(/^\ufeff/, ''));
      return { open: j.channel === 'open', by: new Map([].concat(j.refinements || []).filter(Boolean).map((r) => [r.key, r.state === 'delivered' ? 'delivered' : 'pending'])) };
    } catch (e) { return { open: false, by: new Map() }; }
  }

  async function detail(project, scan0, number) {
    const scan = { ...scan0, nightShift: night.read(project.root) };
    const s = await github.settings(project);
    const key = `${project.id}/${number}`;
    let known = details.get(key);
    if (!known || Date.now() - known.at > 10000) { known = { at: Date.now(), issue: await github.issue(s, number) }; details.set(key, known); }
    const issue = known.issue;
    const runs = scan.runs.filter((r) => r.issue === number);
    const latest = runs.find((r) => r.state !== 'waited');
    const record = store.forIssue(project.id, number);
    const seen = new Map();
    for (const r of [...runs].reverse()) for (const [k, v] of deliveries(project, r.run).by) seen.set(k, v);
    const chat = issue.comments.map((c) => {
      const login = c.author?.login || '';
      const host = c.body.includes(s.marker);
      return { who: host ? 'queue' : s.trusted.includes(login.toLowerCase()) ? 'you' : 'other', author: login, at: c.createdAt, sort: Date.parse(c.createdAt), text: c.body.replace(/<!--[\s\S]*?-->/g, '').trim(), delivery: seen.get(c.id) || '', url: c.url || '' };
    });
    if (latest) chat.push(...runMessages(project, number, latest.run).map((m) => ({ ...m, author: latest.runtime || 'agent' })));
    if (record) {
      const t = threads.inspect(store, record, project.projectRoot);
      let previous = Date.parse(record.started);
      chat.push(...t.messages.map((m) => ({ ...m, author: threads.APPS[record.app], app: record.app, sort: (previous = Date.parse(m.at) || previous) })));
    }
    chat.sort((a, b) => a.sort - b.sort);
    const now = { ...issue, closedAt: issue.state === 'CLOSED' ? issue.closedAt : null, updatedAt: issue.createdAt };
    const c = cache.get(project.id) || {};
    const held = scan.nightShift?.jobs.some((j) => j.tasks.some((t) => t.issue === number && t.sha));
    return {
      evidence: held ? evidenceImages(project, number) : [],
      card: card(project, scan, { ...c, settings: s }, now, new Set((c.open || []).map((i) => i.number))),
      issue: { number, title: issue.title, body: issue.body, url: issue.url, state: issue.state, author: issue.author?.login || '', labels: tags(issue), createdAt: issue.createdAt },
      images: imagesIn(project, s, [issue.body, ...issue.comments.map((c) => c.body)].join('\n')),
      runs, chat: chat.slice(-500).map(({ sort, ...m }) => m),
    };
  }

  // ---- Actions (POST, with the board's key) ------------------------------------------------------

  async function act(project, scan, action, input) {
    const number = input.issue;
    const s = await github.settings(project);
    const live = scan.runs.some((r) => r.issue === number && r.state === 'running');
    const record = store.forIssue(project.id, number);
    let result = {};
    if (action === 'message') {
      const text = String(input.text || '').trim();
      if (!text || text.length > 60000) throw new Refused('Write a message first (60,000 characters at most).', 400);
      await github.comment(s, number, text);
    } else if (action === 'open') {
      const link = record && threads.openLink(record);
      if (!link) throw new Refused('No thread to open yet.');
      await threads.openUrl(link);
      return result;
    } else if (action === 'forget') store.remove(project.id, number);
    else if (action === 'aside') {
      // Only on this board: the thread stays linked and GitHub is not changed.
      if (input.on !== false && (live || (record && threads.inspect(store, record, project.projectRoot).state === 'working'))) throw new Refused('An agent is working on it.');
      store.setAside(project.id, number, input.on !== false);
      return result;
    }
    else {
      const issue = await github.issue(s, number);
      const labels = github.names(issue);
      if (action === 'unqueue') {
        if (live || labels.includes('agent:running')) throw new Refused('The queue is already working on it.');
        await github.labels(s, number, { remove: labels.includes('agent:ready') ? ['agent:ready'] : [] });
      } else if (action === 'reopen') {
        if (issue.state !== 'CLOSED') throw new Refused('This issue is already open.');
        await github.reopen(s, number);
        cache.get(project.id)?.recent?.delete(number);
        // agent:done would say it is finished. Undoing a close puts a queued task back in the queue.
        const requeue = input.requeue === true && s.trusted.includes((issue.author?.login || '').toLowerCase());
        await github.labels(s, number, { add: requeue ? ['agent:ready'] : [], remove: labels.includes('agent:done') ? ['agent:done'] : [] });
      } else {
        if (issue.state !== 'OPEN') throw new Refused('This issue is closed.');
        if (live || labels.includes('agent:running')) throw new Refused('The queue is already working on it.');
        if (action === 'close') {
          if (record && threads.inspect(store, record, project.projectRoot).state === 'working') throw new Refused('An app thread is working on it. Stop it first.');
          // Out of the queue first, so the watcher cannot claim it in between.
          const queued = labels.includes('agent:ready');
          if (queued) {
            await github.labels(s, number, { remove: ['agent:ready'] });
            if (github.names(await github.issue(s, number)).includes('agent:running')) throw new Refused('The queue has just started on it.');
          }
          await github.close(s, number);
          const now = await github.issue(s, number);
          const c = cache.get(project.id) || { open: null, closed: [], openAt: 0, closedAt: 0, error: '', busy: null };
          cache.set(project.id, c);
          if (now.closedAt) (c.recent ||= new Map()).set(number, { ...now, updatedAt: now.closedAt });
          result = { queued };
        } else if (action === 'queue') {
          if (!s.trusted.includes((issue.author?.login || '').toLowerCase())) throw new Refused('The queue only takes issues written by a trusted author.');
          if (!['low', 'high', 'complex'].includes(input.difficulty)) throw new Refused('Choose a difficulty.', 400);
          if (record && threads.inspect(store, record, project.projectRoot).state === 'working') throw new Refused('An app thread is working on it. Stop it first.');
          await github.queue(s, issue, input.difficulty);
          store.remove(project.id, number);
        } else if (action === 'start' || action === 'attach') {
          // attach: a thread that is already open puts itself on the card, so there is nothing to send.
          const own = input.app === 'antigravity' ? 'antigravity' : 'claude';
          const session = action !== 'attach' ? null : own === 'antigravity' ? threads.antigravitySession(input) : threads.claudeSession(input);
          if (action === 'attach' && !session) throw new Refused(`This ${threads.APPS[own]} thread was not found on this computer.`, 400);
          if (action === 'start' && !Object.hasOwn(threads.APPS, input.app)) throw new Refused('Choose Claude, Codex or Antigravity.', 400);
          if (session && record?.session === session.session) return result;
          if (record && threads.inspect(store, record, project.projectRoot).state === 'working') throw new Refused('A thread is already working on it.');
          // Out of the queue first, so the watcher and the thread never work on the same issue.
          if (labels.includes('agent:ready')) {
            await github.labels(s, number, { remove: ['agent:ready'] });
            if (github.names(await github.issue(s, number)).includes('agent:running')) throw new Refused('The queue has just started on it.');
          }
          const thread = store.add(project.id, number, session ? own : input.app);
          if (session) store.update(thread, session);
          const parked = Object.keys(PARKED).some((l) => labels.includes(l));
          const text = threads.prompt(thread, { repository: s.repository, trusted: s.trusted, author: issue.author?.login || '', title: issue.title,
            state: parked ? `The task queue tried this first and stopped. Its comments say why; kept work, if any, is on origin under agent-recovery/${number}/.` : '' });
          try { if (!session) await threads.openUrl(threads.newThreadLink(thread, project.projectRoot, text)); }
          catch (e) { store.remove(project.id, number); throw e; }
          result = { app: threads.APPS[thread.app] };
        } else throw new Refused('unknown action', 404);
      }
    }
    if (action !== 'message') store.setAside(project.id, number, false);
    details.delete(`${project.id}/${number}`);
    await refresh(project, true);
    return result;
  }

  return { state, detail, act, image, activity };
}

module.exports = { createBoard, Refused, ACTIONS: ['message', 'open', 'forget', 'aside', 'unqueue', 'queue', 'start', 'attach', 'close', 'reopen'] };
