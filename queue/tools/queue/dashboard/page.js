'use strict';
// The board of one repository (/?repo=owner/name). Every value from the server (titles, comments, agent
// text) is untrusted and is only ever placed with textContent or as an attribute value.

(() => {
  const { $, el, getJson, when, stamp, span, ago, issueUrl, createLogViewer } = Dash;
  const LANES = [
    ['backlog', 'Backlog', 'Not queued. Start it when you like.'],
    ['queued', 'Queued', 'The queue takes these by itself.'],
    ['working', 'Working', 'An agent is on it now.'],
    ['waiting', 'Waiting for you', 'Answer, test or decide.'],
    ['done', 'Done', 'Closed in the last 7 days.'],
  ];
  const BY = { queue: 'Queue', claude: 'Claude app', codex: 'Codex app', antigravity: 'Antigravity app' };
  const APP = { claude: 'Claude', codex: 'Codex', antigravity: 'Antigravity' };
  const DONE_SHOWN = 15;

  // The key that allows actions arrives once in the link's fragment (never sent to a server) and stays in
  // this origin's storage.
  const hash = () => new URLSearchParams(location.hash.slice(1));
  if (hash().get('key')) { localStorage.setItem('board-key', hash().get('key')); history.replaceState(null, '', location.pathname + location.search); }
  const key = localStorage.getItem('board-key') || '';
  if (hash().get('run')) location.replace(`/runs${location.hash}`);

  let projects = [], project = null, data = null, lastOk = 0, allDone = false;
  let open = 0, detail = null, tab = 'chat', busy = false, chatSeen = '', detailTurn = 0;
  const expanded = new Set(), drafts = new Map();
  const viewer = createLogViewer();
  // The night shift's panel, and its finished change at the top of a card's details (night.js).
  const night = createNight({ key, project: () => project, alive: () => !!data?.watcher?.alive, send: (...a) => send(...a), toast: (...a) => toast(...a), show: (issue) => show(issue), imageLink: (id) => imageLink(id),
    refresh: () => Promise.all([poll(), loadDetail()]) });

  // ---- Board -----------------------------------------------------------------------------------

  // Active repositories first, by name so that they stay in place; then the others, last used first.
  async function loadProjects() {
    const { projects: list, accounts, ping, audit } = await getJson('/api/projects');
    renderAudit(audit);
    renderUsage(accounts, ping);
    if (accountJob === 'refresh' && !ping.running) {
      toast(ping.unread.length ? `Could not read ${ping.unread.map((p) => p.account || 'the accounts').join(', ')}: ${ping.unread[0].problem}` : 'Usage refreshed.', ping.unread.length > 0);
    }
    if (accountJob === 'ping' && !ping.running) {
      const failed = accounts.filter((a) => a.ping?.failed).length;
      toast(failed ? `Ping done. ${failed} ${failed === 1 ? 'account' : 'accounts'} failed: see Usage.` : 'Ping done.', failed > 0);
    }
    accountJob = ping.running;
    // Show the result soon after it is there, instead of at the next regular look.
    if (accountJob) { clearTimeout(jobTimer); jobTimer = setTimeout(() => loadProjects().catch(() => { }), 1500); }
    projects = list.sort((a, b) => Number(b.active) - Number(a.active) || (a.active ? 0 : b.last - a.last) || a.label.localeCompare(b.label));
  }

  let auditSeen = '';
  function renderAudit(report) {
    $('audit-button').hidden = !report;
    if (!report || report.weeks[1].end === auditSeen) return;
    const { weeks: [previous, current], biggest, task, filed, lastVerdict: grade, comparisons } = report;
    const date = (iso) => new Date(iso).toLocaleDateString(undefined, { month: 'short', day: 'numeric' });
    const link = (t) => el('a', { href: issueUrl(t.repository, t.number), target: '_blank', rel: 'noopener noreferrer', text: `#${t.number}` });
    const line = (title, ...body) => el('div', { class: 'audit-line' }, el('span', { class: 'muted', text: title }), el('div', null, ...body));
    const time = (seconds) => span(seconds * 1000);
    const comparison = (g) => {
      const columns = ['Model', 'Tasks', 'Median active', 'First run', 'Quota / publish'];
      const rows = g.models.map((m) => el('tr', null,
        [m.model, m.n, time(m.active), `${m.first}%`, m.quota == null ? '—' : `${m.quota.toFixed(2)}%`]
          .map((text) => el('td', { text }))));
      return el('section', { class: 'audit-group' },
        el('strong', { text: `${g.project} · ${g.difficulty}` }),
        el('p', null, 'Recommend ', el('strong', { text: g.recommendation }), g.quotaWeighted ? ' for speed and quota.' : ' for speed. Quota data incomplete.'),
        el('table', null, el('thead', null, el('tr', null, columns.map((text) => el('th', { text })))), el('tbody', null, rows)));
    };
    const stretches = current.stretches ? ` · ${current.stretches} wait stretch${current.stretches === 1 ? '' : 'es'} this week` : '';
    $('audit').replaceChildren(
      el('div', { class: 'audit-heading' }, el('h2', { text: 'Weekly audit' }), el('span', { class: 'muted', text: `${date(current.start)} – ${date(current.end)}` }),
        el('button', { type: 'button', 'aria-label': 'Close audit', text: '✕', onclick: () => $('audit').hidePopover() })),
      line('Biggest loss', biggest ? [el('strong', { text: time(current.seconds) }), ` · ${biggest}`,
        el('div', { class: 'muted', text: `${time(previous.seconds)} last week${stretches}` })]
        : report.enough ? 'No loss measured' : 'Not enough data'),
      line(filed ? 'Task filed' : 'Audit task', task ? [link(task), ` · ${task.type}`, filed ? '' : ' · awaiting verdict'] : 'None this week'),
      line('Last fix', grade ? [link(grade), ` · ${grade.type} · `, el('strong', { text: grade.verdict }),
        el('div', { class: 'muted', text: `${time(grade.baseline)} → ${time(grade.after)}` })] : 'No verdict yet'),
      el('h3', { text: 'Model comparison' }),
      el('p', { class: 'muted', text: 'Models received different tasks. All history, at least 20 finished tasks per model.' }),
      comparisons.length ? comparisons.map(comparison)
        : el('p', { text: 'Not enough data to compare models.' }),
      comparisons.length ? el('p', { class: 'muted', text: 'First run shows the share published on the first run. Quota is weekly usage per publication where measured.' }) : null);
    auditSeen = current.end;
  }

  // The Usage button: the queue's last reading of each account. A window that has reset since is unknown.
  const NEARLY_OUT = 90;
  const exact = (ms) => new Date(ms).toLocaleString(undefined, { weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });
  function left(ms) {
    const minutes = Math.max(1, Math.round(ms / 60000)), hours = Math.round(minutes / 60);
    return minutes < 60 ? `${minutes} min` : hours < 48 ? `${hours} h` : `${Math.round(hours / 24)} days`;
  }
  // Where the pace since the week began leads, as { kind, percent, title }: 'under' when the week, or a banked reset
  // that expires sooner, will be reached with much left, 'over' when the week runs out early (at `out`), '' in
  // between. The pace is known after a day, or sooner when less time than that is left. A banked reset that
  // refills the week makes running out early welcome.
  const DAY = 86400000, UNDER = 80, OVER = 120;
  function forecast(a, now) {
    const w = a.weekly, read = Date.parse(a.usageAt);
    if (!w || !read) return { kind: '', title: 'No weekly reading' };
    if (!w.resets) return { kind: '', title: 'No reset date reported' };
    if (w.resets < now) return { kind: '', title: 'Reset since the last reading' };
    const start = w.resets - w.minutes * 60000, elapsed = read - start;
    const at = (used, end) => (elapsed > 0 && elapsed >= Math.min(DAY, end - read) ? used / elapsed * (end - start) : null);
    const banked = a.banked.find((b) => b.expires && b.expires < w.resets);
    const before = banked ? at(banked.used ?? w.used, banked.expires) : null;
    if (before !== null && before < UNDER) {
      const percent = Math.round(before);
      return banked.used === null ? { kind: 'under', percent, banked, title: `${100 - percent}% unused when banked reset expires` }
        : { kind: 'under', banked, title: `Banked reset's own limit: ${100 - percent}% unused when it expires` };
    }
    if (w.used >= 100) return { kind: 'over', title: 'Used up' };
    const reached = at(w.used, w.resets);
    if (reached === null) return { kind: '', title: 'Too early to tell' };
    const percent = Math.round(reached);
    if (reached < UNDER) return { kind: 'under', percent, title: `${100 - percent}% will go unused` };
    const out = read + (100 - w.used) / w.used * elapsed;
    const refill = a.banked.some((b) => b.used === null && !(b.starts > out) && !(b.expires && b.expires < out));
    if (reached > OVER && !refill) return { kind: 'over', percent, out, title: `Runs out ${left(w.resets - out)} early` };
    return { kind: '', title: `On pace for ${percent}%` };
  }
  // The details of the row under the mouse, or focused: the finding, then time left before each date.
  let cardFor = '';   // the account shown: the window is rebuilt every minute
  const card = el('div', { id: 'usage-card', popover: 'manual', role: 'tooltip' });
  function hideCard() { cardFor = ''; if (card.matches(':popover-open')) card.hidePopover(); }
  function showCard(row, a) {
    const now = Date.now(), f = forecast(a, now);
    const line = (name, at, note) => [el('span', { class: 'muted', text: name }), el('b', { text: at > now ? left(at - now) : '' }), el('span', { class: 'muted', text: at ? exact(at) : 'No expiry date reported' }), note ? el('div', { class: 'note muted', text: note }) : null];
    const resets = (name, w) => (w?.resets > now ? line(name, w.resets) : []);
    const banked = a.banked.flatMap((b) => line(b.count > 1 ? `${b.count} banked resets` : 'Banked reset', b.expires, [b.label, b.starts > now ? `Usable in ${left(b.starts - now)}, ${exact(b.starts)}` : ''].filter(Boolean).join('. ')));
    const week = [...(f.out > now ? line('Runs out in', f.out) : []), ...resets('Resets in', a.weekly)];
    const read = Date.parse(a.usageAt);
    card.className = f.kind;
    card.replaceChildren(el('div', { class: 'title', text: f.title }),
      el('div', { class: 'lines' }, f.banked ? [...banked, ...week] : [...week, ...banked], resets('5-hour reset', a.fiveHour)),
      ...(read && now - read < 3600000 ? [] : [el('div', { class: 'muted', text: read ? `Read ${ago(a.usageAt)}` : 'Never read' })]));
    cardFor = a.account;
    if (!card.matches(':popover-open')) card.showPopover();
    // Under the row, or above it near the bottom of the window.
    const r = row.getBoundingClientRect(), below = r.bottom - 4;
    card.style.setProperty('left', `${r.left + 12}px`);
    card.style.setProperty('width', `${r.width - 24}px`);
    card.style.setProperty('top', `${below + card.offsetHeight <= innerHeight - 4 ? below : Math.max(4, r.top + 4 - card.offsetHeight)}px`);
  }
  $('usage').addEventListener('toggle', (e) => { if (e.target === $('usage') && e.newState === 'closed') hideCard(); });
  $('usage').addEventListener('scroll', hideCard);
  let usageSeen = '', accountJob = '', jobTimer = 0;
  // Ping all: one very short message per account, which starts its 5-hour and weekly windows.
  // Refresh usage: only reads each account's usage; no message is sent.
  async function runAccountJob(job, button, busyText) {
    button.disabled = true; button.textContent = busyText;
    try { await send(job === 'ping' ? 'ping' : 'refresh-usage', {}); accountJob = job; } catch (e) { toast(e.message, true); }
    usageSeen = '';
    loadProjects().then(render, () => { });
  }
  function renderUsage(accounts, ping) {
    const now = Date.now(), alerts = [];
    // Rebuilt only for a new reading or a new minute: a rebuilt row drops the focus and moves its details.
    const seen = JSON.stringify([accounts, ping, Math.floor(now / 60000)]);
    if (seen === usageSeen) return;
    usageSeen = seen;
    const cell = (w, f) => {
      if (!w) return el('td', { class: 'muted', text: '—' });
      if (w.resets && w.resets < now) return el('td', { class: 'muted', text: 'reset since' });
      const bar = el('i'), ahead = f?.kind && f.percent ? el('i', { class: 'ahead' }) : null;
      bar.style.setProperty('width', `${Math.max(0, Math.min(100, w.used))}%`);
      if (ahead) ahead.style.setProperty('width', `${Math.max(0, Math.min(100, f.percent) - w.used)}%`);
      return el('td', { class: w.used >= NEARLY_OUT ? 'low' : '' }, `${Math.round(w.used)}%`, ahead ? el('span', { class: 'pace', text: ` → ${f.percent}%` }) : null, el('div', { class: 'bar' }, bar, ahead));
    };
    const bankedTag = (a, f) => {
      const count = a.banked.reduce((n, b) => n + b.count, 0);
      if (!count) return null;
      const next = a.banked[0].expires;
      return el('div', { class: f.banked ? 'pace' : 'muted', text: `↻ ${next ? left(next - now) : 'no expiry'}${count > 1 ? ` (1 of ${count})` : ''}` });
    };
    const last = Math.max(0, ...accounts.map((a) => a.ping?.at || 0));
    const rows = accounts.map((a) => {
      const [agent, ...name] = a.account.split(':');
      const label = `${capital(agent)} ${name.join(':')}`;
      const out = [['5-hour', a.fiveHour], ['weekly', a.weekly]].find(([, w]) => w && w.used >= NEARLY_OUT && !(w.resets && w.resets < now));
      const problem = a.signInSince ? 'Sign in needed: run PING_ALL_ACCOUNTS.cmd' : a.cooldownUntil ? `Paused for ${left(Date.parse(a.cooldownUntil) - now)}, until ${when(a.cooldownUntil)}${a.cooldownReason ? `: ${a.cooldownReason}` : ''}` : '';
      if (problem || out) alerts.push(`${label}: ${problem || `${Math.round(out[1].used)}% of the ${out[0]} limit used`}`);
      const f = forecast(a, now);
      return el('tr', { class: f.kind, tabindex: '0', 'data-account': a.account, 'aria-describedby': 'usage-card', onmouseenter: (e) => showCard(e.currentTarget, a), onmouseleave: hideCard, onfocus: (e) => showCard(e.currentTarget, a), onblur: hideCard }, el('td', null, label, problem ? el('div', { class: 'low', text: problem }) : null,
        a.ping?.failed ? el('div', { class: 'low', text: `Ping failed ${ago(new Date(a.ping.at).toISOString())}: ${a.ping.status.toLowerCase()}` }) : null,
        bankedTag(a, f)), cell(a.fiveHour), cell(a.weekly, f));
    });
    const shown = cardFor, focused = $('usage').contains(document.activeElement) ? document.activeElement.dataset.account : '';
    hideCard();
    $('usage').replaceChildren(rows.length ? el('table', null, el('thead', null, el('tr', null, ['Account', '5 hours', 'Week'].map((h) => el('th', { text: h })))), el('tbody', null, rows)) : 'No account reading yet.',
      el('div', { class: 'ping' },
        el('button', { type: 'button', disabled: !key || !!ping.running, title: key ? 'Read the current usage of every account now. Sends no message and starts no window.' : 'Open the board with START_AGENT_QUEUE.cmd /dashboard to use its actions.', text: ping.running === 'refresh' ? 'Refreshing…' : 'Refresh usage', onclick: (e) => runAccountJob('refresh', e.target, 'Refreshing…') }),
        el('button', { type: 'button', disabled: !key || !!ping.running, title: key ? 'Send every account a very short message, so that its 5-hour and weekly windows start now' : 'Open the board with START_AGENT_QUEUE.cmd /dashboard to use its actions.', text: ping.running === 'ping' ? 'Pinging…' : 'Ping all', onclick: (e) => runAccountJob('ping', e.target, 'Pinging…') }),
        el('span', { class: 'muted', text: [last ? `Last ping ${ago(new Date(last).toISOString())}.` : '', ping.daily.length ? `Every day at ${ping.daily.join(' and ')}.` : ''].filter(Boolean).join(' ') })),
      el('p', { class: 'muted' }, 'Used at the last reading → reached at this pace. ', el('span', { class: 'under-key', text: 'Amber' }), ': part of the week will go unused. ', el('span', { class: 'low', text: 'Red' }), ': runs out early. ↻ Banked reset.'), card);
    const row = (account) => account && rows.find((r) => r.dataset.account === account);
    if (row(focused)) row(focused).focus();
    if (row(shown) && $('usage').matches(':popover-open')) showCard(row(shown), accounts.find((a) => a.account === shown));
    $('usage-button').textContent = alerts.length ? '⚠ Usage' : 'Usage';
    $('usage-button').className = alerts.length ? 'alert' : '';
    $('usage-button').title = alerts.join('\n') || 'Usage of every account';
  }

  // A GitHub label in its own colour, with black or white text as GitHub picks it.
  function tag(label) {
    const node = el('span', { class: 'tag', text: label.name });
    if (label.color) {
      const [r, g, b] = [0, 2, 4].map((i) => parseInt(label.color.slice(i, i + 2), 16));
      node.style.setProperty('background', `#${label.color}`);
      node.style.setProperty('color', (r * 299 + g * 587 + b * 114) / 1000 > 140 ? '#000' : '#fff');
    }
    return node;
  }
  // The lane and the chip already say these.
  const SAID = new Set(['agent:ready', 'agent:running', 'agent:done']);
  const imageLink = (id) => `/api/image?p=${project.id}&id=${id}`;

  function chip(card) {
    const by = card.source && card.lane !== 'queued' ? card.source : '';
    return card.lane === 'queued' ? el('span', { class: 'chip by-queue', text: 'Queued' })
      : by ? el('span', { class: `chip by-${by}`, text: BY[by] }) : el('span', { class: 'chip', text: 'Not queued' });
  }

  // claude-opus-5-6 -> Opus 5.6, gpt-6.3-astra -> GPT-6.3 Astra. A name of another shape is shown as it is.
  const capital = (s) => s.charAt(0).toUpperCase() + s.slice(1);
  function modelName(id) {
    const m = /^claude-([a-z]+)-(\d+)(?:-(\d{1,2}))?(?:-\d{8})?$/.exec(id);
    if (m) return `${capital(m[1])} ${m[2]}${m[3] ? `.${m[3]}` : ''}`;
    const g = /^(gpt|gemini)-([\d.]+)((?:-[a-z]+)*)$/.exec(id);
    return g ? `${g[1] === 'gpt' ? 'GPT-' : 'Gemini '}${g[2]}${g[3].split('-').map(capital).join(' ')}` : id;
  }
  function who(worker) {
    if (!worker) return '';
    if (worker.reviewing) return `${capital(worker.agent)} reviewing`;
    const model = modelName(worker.model || '');
    const name = worker.agent && model.toLowerCase().startsWith(worker.agent) ? model : [capital(worker.agent || ''), model].filter(Boolean).join(' ');
    return [name, worker.effort === 'none' ? '' : worker.effort].filter(Boolean).join(' · ');
  }

  function time(card) {
    if (!card.since) return '';
    if (card.lane === 'working') return span(Date.now() - Date.parse(card.source === 'queue' ? card.since : card.thread?.started || card.since));
    return card.lane === 'done' ? when(card.since) : card.lane === 'waiting' ? ago(card.since) : '';
  }

  function renderCard(card) {
    return el('button', { type: 'button', 'data-lane': card.lane, 'data-aside': card.aside ? 'true' : null, draggable: key && card.lane !== 'done' ? 'true' : null, class: `item${card.source ? ` owned by-${card.source}` : ''}${card.issue === open ? ' on' : ''}`, 'data-issue': card.issue, onclick: () => show(card.issue) },
      el('div', { class: 'm' }, `#${card.issue}`, card.lane === 'done' && !card.source ? null : chip(card), card.night ? el('span', { class: 'chip night', text: 'Night shift' }) : null, el('span', { class: 'grow' }), time(card)),
      el('div', { class: 't', text: card.title }),
      card.worker ? el('div', { class: 'who', text: who(card.worker), title: card.worker.model || null }) : null,
      card.note ? el('div', { class: 'n', text: card.note }) : null,
      !card.trusted ? el('div', { class: 'n', text: `Written by @${card.author}` }) : null,
      card.labels.some((l) => !SAID.has(l.name)) ? el('div', { class: 'tags' }, card.labels.filter((l) => !SAID.has(l.name)).map(tag)) : null,
      card.images.length ? el('div', { class: 'shot' }, el('img', { src: imageLink(card.images[0]), alt: 'Image from the issue', loading: 'lazy', onerror: (e) => e.target.parentNode.remove() }),
        card.images.length > 1 ? el('span', { text: `+${card.images.length - 1}` }) : null) : null);
  }

  let seen = '', dragging = 0;
  const closing = new Set();   // shown in Done while GitHub is being told
  function render() {
    if (dragging) return;   // a rebuilt card would end the drag
    // Rebuilt only when something shown has changed, so images and focus stay put.
    const now = JSON.stringify([projects.map((p) => [p.id, p.active, p.nightWaiting]), data && [data.cards, data.nightShift, data.watcher?.alive, data.watcher?.parallel, data.paused, data.stopRequested, data.githubError], $('filter').value, open, allDone, [...closing], Math.floor(Date.now() / 60000)]);
    if (now === seen) return;
    seen = now;
    $('repos').replaceChildren(...projects.map((p) => el('a', { href: `/?repo=${encodeURIComponent(p.label)}`, class: `${p.id === project.id ? 'on' : ''}${p.active ? ' active' : ''}`, 'aria-current': p.id === project.id ? 'page' : null, title: `${p.label}: ${p.active ? (p.queueOn ? 'queue on' : 'a thread is working') : 'not active'}`}, p.label.split('/').pop(), p.nightWaiting ? el('span', { class: 'count', title: `${p.nightWaiting} night shift ${p.nightWaiting === 1 ? 'change waits' : 'changes wait'} for you`, text: p.nightWaiting }) : null)));
    if (!data) return;
    night.renderPanel(data.nightShift);
    const w = data.watcher;
    $('watcher').textContent = !w || !w.alive ? 'Queue stopped' : data.paused ? 'Queue paused' : data.stopRequested ? 'Queue stops after the current tasks' : `Queue on${w.parallel ? `, ${w.parallel} slots` : ''}`;
    const problem = !key ? 'Read-only. To start threads and send messages, open the board once with START_AGENT_QUEUE.cmd /dashboard.'
      : data.githubError ? `GitHub cannot be read, so this may be out of date: ${data.githubError}` : '';
    $('banner').hidden = !problem; $('banner').textContent = problem;
    const text = $('filter').value.trim().toLowerCase();
    const cards = data.cards.map((c) => (closing.has(c.issue) ? { ...c, lane: 'done', note: 'Closing…', since: new Date().toISOString() } : c)).filter((c) => !text || `#${c.issue} ${c.title} ${who(c.worker)} ${c.labels.map((l) => l.name).join(' ')}`.toLowerCase().includes(text));
    const by = (c) => Date.parse(c.since) || 0;
    const scroll = [...document.querySelectorAll('.items')].map((x) => x.scrollTop);
    const focus = document.activeElement?.dataset?.issue;
    $('lanes').replaceChildren(...LANES.map(([id, name, hint]) => {
      const mine = cards.filter((c) => c.lane === id).sort(id === 'queued' ? (a, b) => a.order - b.order || a.issue - b.issue : (a, b) => by(b) - by(a));
      const shown = id === 'done' && !allDone ? mine.slice(0, DONE_SHOWN) : mine;
      return el('section', { class: `lane ${id}${mine.length ? ' some' : ''}`, 'aria-label': name }, el('h2', null, name, el('span', { text: mine.length })), el('p', { text: id === 'done' && key ? `${hint} Drop a card here to close its issue.` : id === 'backlog' && key ? `${hint} Drop a waiting card here to put it aside.` : hint }),
        el('div', { class: 'items' }, shown.map(renderCard), shown.length < mine.length ? el('button', { type: 'button', class: 'more', text: `Show ${mine.length - shown.length} more`, onclick: () => { allDone = true; render(); } }) : null));
    }));
    document.querySelectorAll('.items').forEach((x, i) => { x.scrollTop = scroll[i] || 0; });
    if (focus) document.querySelector(`.item[data-issue="${focus}"]`)?.focus({ preventScroll: true });
    const waiting = data.cards.filter((c) => c.lane === 'waiting').length;
    document.title = `${waiting ? `(${waiting}) ` : ''}${project.label.split('/').pop()} board`;
  }

  async function poll() {
    if (!project) return;
    try {
      data = await getJson(`/api/board?p=${project.id}`);
      lastOk = Date.now();
      $('conn').textContent = ''; $('conn').className = 'conn';
      render();
      viewer.refresh((_, k) => data.runs.find((r) => r.key === k));
    } catch (e) {
      $('conn').textContent = lastOk ? `Not updated since ${when(new Date(lastOk).toISOString())}: ${e.message}` : e.message;
      $('conn').className = 'conn down';
    }
  }

  // ---- Dragging: on Done to close, from Waiting to Backlog to put aside, and back ----

  let targets = [];   // the lanes that take the dragged card
  const dropLane = (e) => (dragging && e.target.closest ? targets.find((id) => e.target.closest(`.lane.${id}`)) || '' : '');
  const markLanes = (over) => { for (const [id] of LANES) { const l = document.querySelector(`.lane.${id}`); l?.classList.toggle('target', targets.includes(id)); l?.classList.toggle('over', over === id); } };
  $('lanes').addEventListener('dragstart', (e) => {
    const item = e.target.closest('.item[draggable]');
    if (!item) return;
    dragging = Number(item.dataset.issue);
    targets = ['done', ...(item.dataset.lane === 'waiting' ? ['backlog'] : item.dataset.aside ? ['waiting'] : [])];
    e.dataTransfer.setData('text/plain', `#${dragging}`);
    e.dataTransfer.effectAllowed = 'move';
    setTimeout(() => { if (dragging) { document.body.classList.add('dragging'); markLanes(''); } });   // changing the page inside dragstart can cancel the drag
  });
  $('lanes').addEventListener('dragover', (e) => {
    const lane = dropLane(e);
    if (lane) { e.preventDefault(); e.dataTransfer.dropEffect = 'move'; }
    markLanes(lane);
  });
  $('lanes').addEventListener('drop', (e) => {
    const lane = dropLane(e);
    if (!lane) return;
    e.preventDefault();
    const issue = dragging;
    endDrag();
    if (lane === 'done') closeIssue(issue); else putAside(issue, lane === 'backlog');
  });
  function endDrag() {
    dragging = 0; targets = [];
    document.body.classList.remove('dragging');
    markLanes('');
    render();
  }
  document.addEventListener('dragend', endDrag);

  async function putAside(issue, on) {
    try {
      await send('aside', { issue, on });
      if (on) toast(`#${issue} is back in the backlog.`, false, () => putAside(issue, false)); else toast(`#${issue} waits for you again.`);
    } catch (e) { toast(`#${issue} was not moved: ${e.message}`, true); }
    await Promise.all([poll(), loadDetail()]);
  }

  async function closeIssue(issue) {
    if (closing.has(issue)) return;
    closing.add(issue); render();
    try {
      const { queued } = await send('close', { issue });
      toast(`Closed #${issue} on GitHub.`, false, async () => {
        try { await send('reopen', { issue, requeue: queued }); toast(`Reopened #${issue}.`); } catch (e) { toast(e.message, true); }
        await Promise.all([poll(), loadDetail()]);
      });
      await poll();
    } catch (e) { toast(`#${issue} was not closed: ${e.message}`, true); }
    closing.delete(issue); render();
    await loadDetail();
  }

  // ---- Task panel --------------------------------------------------------------------------------

  async function show(issue) {
    if (open) drafts.set(open, $('text').value);
    open = issue; detail = null; chatSeen = ''; detailTurn++;
    if (viewer.key) viewer.closeViewer();
    history.replaceState(null, '', `#issue=${issue}`);
    $('text').value = drafts.get(issue) || '';
    $('chat').replaceChildren(el('div', { class: 'empty', text: 'Loading…' }));
    $('change').replaceChildren(); $('details').replaceChildren();
    $('panel').hidden = false;
    renderHead(data?.cards.find((c) => c.issue === issue));
    // A change that waits for a decision is shown first.
    setTab(data?.cards.find((c) => c.issue === issue)?.night?.state === 'held' ? 'details' : tab); render();
    await loadDetail();
  }

  function close() {
    if (!open) return;
    drafts.set(open, $('text').value);
    const last = open;
    open = 0; detail = null; detailTurn++;
    if (viewer.key) viewer.closeViewer();
    $('panel').hidden = true;
    history.replaceState(null, '', location.pathname + location.search);
    render();
    document.querySelector(`.item[data-issue="${last}"]`)?.focus();
  }

  async function loadDetail() {
    if (!open) return;
    const turn = detailTurn;
    try {
      const d = await getJson(`/api/issue?p=${project.id}&i=${open}`);
      if (turn !== detailTurn) return;
      detail = d;
      renderHead(d.card); renderChat(); night.renderChange(d.card.night, d.evidence); renderDetails(); renderRuns();
    } catch (e) {
      if (turn === detailTurn && !detail) $('chat').replaceChildren(el('div', { class: 'empty', text: `Could not load this task: ${e.message}` }));
    }
  }

  const button = (text, action, extra = {}, cls = '') => el('button', { type: 'button', class: cls, text, disabled: !key || busy ? '' : null, onclick: () => act(action, typeof extra === 'function' ? extra() : extra) });
  const starts = (primary) => Object.keys(APP).map((app) => button(`Start in ${APP[app]}`, 'start', { app }, primary && app === 'claude' ? 'primary' : ''));

  let headSeen = '';
  function renderHead(card) {
    if (!card) { $('p-title').textContent = `#${open}`; $('p-chips').replaceChildren(); $('p-actions').replaceChildren(); return; }
    $('p-title').textContent = card.title;
    $('p-chips').replaceChildren(`#${card.issue} `, chip(card), ...(card.night ? [' ', el('span', { class: 'chip night', text: 'Night shift' })] : []), ` ${LANES.find(([id]) => id === card.lane)[1]}`);
    $('p-note').textContent = card.note;
    $('p-github').href = issueUrl(project.repository, card.issue) || '#';
    const t = card.thread, decision = card.title.startsWith('[decision]');
    // The difficulty choice must survive the page's own refreshes.
    const seen = JSON.stringify([card.issue, card.lane, card.aside, card.source, t?.state, t?.canOpen, busy, card.trusted, card.night?.state]);
    if (seen !== headSeen || !$('p-actions').children.length) {
      headSeen = seen;
      const actions = [];
      const held = card.night?.state === 'held' && !card.thread;   // decided in Details
      const onApp = t && card.source === t.app && (card.aside || ['working', 'waiting'].includes(card.lane));
      if (held) { if (tab !== 'details') actions.push(el('button', { type: 'button', class: 'primary', text: 'Decide', onclick: () => setTab('details') })); }
      else if (onApp) {
        if (t.canOpen) actions.push(button(t.app === 'antigravity' ? 'Show Antigravity' : `Open in ${APP[t.app]}`, 'open', {}, 'primary'));   // no link leads to one conversation there
        else if (t.state === 'unsent') actions.push(button(`Open ${APP[t.app]} again`, 'start', { app: t.app }, 'primary'));
        actions.push(button('Take off the board', 'forget'));
      } else if (card.lane === 'queued') actions.push(button('Take out of the queue', 'unqueue'), ...starts(false));
      else if (card.lane === 'backlog' || card.lane === 'waiting') {
        actions.push(...starts(true));
        if (!decision && card.trusted) {
          const pick = el('select', { id: 'difficulty', 'aria-label': 'Difficulty for the queue' }, [['high', 'High'], ['low', 'Low'], ['complex', 'Complex']].map(([v, text]) => el('option', { value: v, text: `${text} difficulty` })));
          if (card.lane === 'backlog') actions.push(button('Add to the queue', 'queue', () => ({ difficulty: pick.value })), pick);
          else actions.push(button('Return to the queue', 'queue', { difficulty: 'high' }));
        }
      }
      if (card.lane === 'waiting' || card.aside) actions.push(el('button', { type: 'button', text: card.aside ? 'Move to Waiting for you' : 'Move to Backlog', disabled: !key || busy ? '' : null, onclick: () => putAside(card.issue, !card.aside) }));
      if (card.lane === 'done') actions.push(button('Reopen issue', 'reopen'));
      else if (card.lane !== 'working' && !held) actions.push(el('button', { type: 'button', text: 'Close issue', disabled: !key || busy ? '' : null, onclick: () => closeIssue(card.issue) }));
      $('p-actions').replaceChildren(...actions);
    }
    $('hint').textContent = decision ? 'Adds a comment. The queue acts on the decision label you set on GitHub.'
      : card.lane === 'working' && card.source === 'queue' ? 'Reaches the agent at its next step, in about 20 seconds.'
        : card.lane === 'working' ? `Added to the issue. ${APP[card.source]} reads it between steps.`
          : (card.lane === 'waiting' || card.aside) && t && card.source === t.app ? `This thread has stopped and will not see a comment. Reply in ${APP[t.app]}.`
            : card.night?.state === 'held' ? 'Only adds a comment. Decide under Details.' : card.lane === 'waiting' ? 'Added to the issue. Then return it to the queue.'
              : card.lane === 'done' ? 'Added to the closed issue. No agent reads it.' : 'Added to the issue. The agent reads it when it starts.';
    $('text').placeholder = card.lane === 'working' ? 'Add instructions for the agent' : 'Add a comment';
    $('text').disabled = !key; $('send').disabled = !key || busy;
  }

  // Text with its images shown in place and its web links made clickable.
  const IMAGE = /(!\[[^\]]*\]\(\s*<?https:\/\/[^)\s>]+>?[^)]*\)|<img\b[^>]*?\bsrc=["']https:\/\/[^"']+["'][^>]*>)/gi;
  function rich(text) {
    return text.split(IMAGE).flatMap((part, i) => {
      const url = i % 2 ? /https:\/\/[^)\s>"']+/.exec(part)[0] : '';
      const id = url && detail.images[url];
      if (!id) return linked(part);
      const link = el('a', { class: 'image', href: imageLink(id), target: '_blank', rel: 'noopener noreferrer', title: 'Open full size' });
      link.append(el('img', { src: imageLink(id), alt: (/^!\[([^\]]*)/.exec(part) || [])[1] || 'Image from the issue', onload: stick, onerror: () => link.replaceWith(...linked(url)) }));
      return [link];
    });
  }
  // An image that arrives late must not push the newest message out of view.
  let chatAtEnd = true;
  const stick = () => { if (chatAtEnd) $('chat').scrollTop = $('chat').scrollHeight; };
  $('chat').addEventListener('scroll', () => { const c = $('chat'); chatAtEnd = c.scrollTop + c.clientHeight >= c.scrollHeight - 40; });
  const linked = (text) => text.split(/(https?:\/\/[^\s<>()"'`]+)/).map((part, i) => (i % 2 ? el('a', { href: part, target: '_blank', rel: 'noopener noreferrer', text: part }) : part));

  function renderChat() {
    const signature = JSON.stringify([detail.chat.length, detail.chat.at(-1), detail.chat.map((m) => m.delivery || '').join()]);
    if (signature === chatSeen) return;
    const box = $('chat'), atEnd = !chatSeen || box.scrollTop + box.clientHeight >= box.scrollHeight - 40, top = box.scrollTop;
    chatSeen = signature;
    const out = [];
    for (let i = 0; i < detail.chat.length; i++) {
      const m = detail.chat[i];
      if (m.who === 'step') {
        const steps = [m];
        while (detail.chat[i + 1]?.who === 'step') steps.push(detail.chat[++i]);
        const id = `${open}/${m.at}/${m.text}`;
        const box = el('details', { class: 'steps', open: expanded.has(id) ? '' : null, ontoggle: (e) => (e.target.open ? expanded.add(id) : expanded.delete(id)) },
          el('summary', null, stamp(steps.at(-1).at), `${steps.length} step${steps.length > 1 ? 's' : ''}: ${steps.at(-1).text}`), steps.map((s) => el('div', null, stamp(s.at), el('span', { text: s.text }))));
        out.push(box);
        continue;
      }
      const name = m.who === 'you' ? 'You' : m.who === 'queue' ? 'Queue' : m.who === 'other' ? `@${m.author}` : m.author;
      const id = `${open}/${m.at}/${m.text.slice(0, 80)}`;
      const long = m.text.length > 700 && !expanded.has(id) && (m.who === 'queue' || m.app || m.who === 'other') && m.who !== 'agent';
      const node = el('div', { class: `msg ${m.who}${long ? ' clip' : ''}` },
        el('div', { class: 'who' }, name, m.at ? el('span', { text: when(m.at), title: new Date(m.at).toLocaleString() }) : null, m.delivery ? el('span', { text: m.delivery === 'delivered' ? 'read by the agent' : 'waiting for the agent' }) : null),
        el('div', { class: 'text' }, rich(m.text)));
      if (long) node.append(el('button', { type: 'button', text: 'Show all', onclick: (e) => { expanded.add(id); node.classList.remove('clip'); e.target.remove(); } }));
      out.push(node);
    }
    box.replaceChildren(...(out.length ? out : [el('div', { class: 'empty', text: 'No messages yet.' })]));
    chatAtEnd = atEnd;
    box.scrollTop = atEnd ? box.scrollHeight : top;
  }

  let detailsSeen = '';
  function renderDetails() {
    const { issue, runs } = detail;
    const signature = JSON.stringify([issue, runs.map((r) => ({ ...r, lastActivity: '', traceBytes: 0 })), detail.card.note, Math.floor(Date.now() / 60000)]);
    if (signature === detailsSeen && $('details').children.length) return;
    detailsSeen = signature;
    const tokens = (c) => (c?.tokens?.output !== undefined ? `${c.tokens.output.toLocaleString()} tokens out` : '');
    $('details').replaceChildren(
      el('div', { class: 'muted', text: `Opened by @${issue.author} ${when(issue.createdAt)}` }), issue.labels.length ? el('div', { class: 'tags' }, issue.labels.map(tag)) : '',
      runs.length ? el('h3', { text: 'Queue attempts' }) : '',
      runs.length ? el('table', null, el('tbody', null, runs.map((r) => el('tr', null,
        el('td', null, el('span', { class: `badge ${r.state}`, text: r.state })),
        el('td', { text: when(r.started) }), el('td', { text: r.started ? span((r.ended ? Date.parse(r.ended) : Date.now()) - Date.parse(r.started)) : '' }),
        el('td', { text: [r.runtime, r.model, r.effort].filter(Boolean).join(' · ') }, el('div', { class: 'muted', text: r.account })),
        el('td', { text: r.state === 'running' ? detail.card.note : r.reason }), el('td', { text: tokens(r.cost) }),
        el('td', null, el('button', { type: 'button', text: 'Logs', onclick: () => { setTab('logs'); openRun(r.run); } })))))) : '',
      el('h3', { text: 'Issue' }), el('div', { class: 'text' }, rich(issue.body || '(empty)')));
  }

  function renderRuns() {
    const runs = detail.runs.filter((r) => r.hasTrace || r.hasTaskDir);
    $('logs').hidden = !runs.length; $('no-logs').hidden = !!runs.length;
    $('no-logs').textContent = detail.card.thread ? "Queue runs keep log files. This thread's messages and steps are in Chat." : 'No queue run of this task has logs on this computer.';
    const ids = runs.map((r) => r.run).join();
    const sel = $('run');
    if (sel.dataset.ids !== ids) {
      sel.dataset.ids = ids;
      const keep = sel.value;
      sel.replaceChildren(...runs.map((r) => el('option', { value: r.run, text: `${when(r.started)}, ${r.state}` })));
      if (runs.some((r) => r.run === keep)) sel.value = keep;
    }
    if (tab === 'logs' && runs.length && !viewer.key) openRun(sel.value);
  }

  function openRun(run) {
    const r = detail?.runs.find((x) => x.run === run);
    if (!r) return;
    $('run').value = run;
    viewer.openRun(project, r);
  }

  function setTab(name) {
    tab = name;
    for (const b of document.querySelectorAll('[data-tab]')) b.setAttribute('aria-selected', String(b.dataset.tab === name));
    for (const t of ['chat', 'details', 'logs']) $(`t-${t}`).hidden = t !== name;
    headSeen = '';
    if (detail) renderHead(detail.card);
    if (name === 'logs' && detail) { renderRuns(); viewer.redraw(); }
    if (name === 'chat') $('chat').scrollTop = $('chat').scrollHeight;
  }

  // ---- Actions -----------------------------------------------------------------------------------

  let toastTimer;
  function toast(text, bad, undo) {
    $('toast').replaceChildren(text, undo ? el('button', { type: 'button', text: 'Undo', onclick: () => { $('toast').hidden = true; undo(); } }) : ''); $('toast').className = bad ? 'bad' : ''; $('toast').hidden = false;
    clearTimeout(toastTimer); toastTimer = setTimeout(() => { $('toast').hidden = true; }, undo ? 12000 : bad ? 9000 : 6000);
  }

  async function send(action, input) {
    const res = await fetch(`/api/act/${action}?p=${project.id}`, { method: 'POST', cache: 'no-store', headers: { 'Content-Type': 'application/json', 'X-Board-Key': key }, body: JSON.stringify(input) });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.error || `HTTP ${res.status}`);
    return body;
  }

  async function act(action, extra) {
    if (busy) return;
    busy = true;
    const issue = open, turn = detailTurn;
    if (detail) renderHead(detail.card);
    try {
      const body = await send(action, { issue, ...extra });
      if (action === 'message') { drafts.delete(issue); if (turn === detailTurn) { $('text').value = ''; chatSeen = ''; } }
      if (action === 'start') toast(`${body.app} is opening with the task filled in. Press Send there to start.`);
    } catch (e) { toast(e.message, true); }
    busy = false;
    await Promise.all([poll(), loadDetail()]);
  }

  $('composer').addEventListener('submit', (e) => { e.preventDefault(); if ($('text').value.trim()) act('message', { text: $('text').value }); });
  $('text').addEventListener('keydown', (e) => { if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) { e.preventDefault(); $('composer').requestSubmit(); } });
  $('filter').addEventListener('input', render);
  $('p-close').addEventListener('click', close);
  $('run').addEventListener('change', (e) => openRun(e.target.value));
  for (const b of document.querySelectorAll('[data-tab]')) b.addEventListener('click', () => setTab(b.dataset.tab));
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape' && !$('usage').matches(':popover-open') && !$('night').matches(':popover-open')) close(); });

  async function start() {
    try { await loadProjects(); }
    catch (e) { $('conn').textContent = e.message; $('conn').className = 'conn down'; setTimeout(start, 3000); return; }
    const want = new URLSearchParams(location.search).get('repo') || localStorage.getItem('board-repo');
    project = projects.find((p) => p.label === want) || projects[0];
    if (!project) { $('banner').hidden = false; $('banner').textContent = 'No project yet. One appears here once its queue has started.'; return; }
    localStorage.setItem('board-repo', project.label);
    if (project.repository) { $('new-issue').hidden = false; $('new-issue').href = `https://github.com/${project.repository}/issues/new`; }
    render();
    await poll();
    const issue = Number(hash().get('issue'));
    if (issue) show(issue);
    setInterval(() => { if (!document.hidden) poll(); }, 3000);
    setInterval(() => { if (!document.hidden) loadProjects().then(render, () => { }); }, 10000);
    setInterval(() => { if (!document.hidden && !busy) loadDetail(); }, 4000);
    document.addEventListener('visibilitychange', () => { if (!document.hidden) { poll(); loadDetail(); } });
  }
  start();
})();
