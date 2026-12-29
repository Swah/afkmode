'use strict';
// The run list (/runs). Every value from the server (titles, reasons, log lines) is untrusted text and
// is only ever placed with textContent or as an attribute value; nothing here builds HTML from data.

(() => {
  const { $, el, getJson, when, span, ago, issueUrl, pad, createLogViewer } = Dash;
  const POLL_MS = 2000;

  // ---- Overview ------------------------------------------------------------------------------

  let data = null, lastOk = 0, selectedKey = '';
  const viewer = createLogViewer({
    onOpen(key) {
      selectedKey = key;
      $('main').classList.add('split'); $('viewer').hidden = false;
      history.replaceState(null, '', `#run=${encodeURIComponent(key)}`);
      render();
    },
    onFile(key, file) { history.replaceState(null, '', `#run=${encodeURIComponent(key)}&file=${encodeURIComponent(file)}`); },
    onClose() {
      selectedKey = '';
      $('viewer').hidden = true; $('main').classList.remove('split');
      history.replaceState(null, '', location.pathname);
      render();
    },
  });
  const PROBLEM = new Set(['failed', 'crashed', 'blocked', 'interrupted', 'stopped', 'unknown']);

  function filters() {
    return { repo: $('f-repo').value, status: $('f-status').value, waits: $('f-waits').checked, text: $('f-text').value.trim().toLowerCase(), days: Number($('f-days').value) };
  }

  function runVisible(r, f) {
    if (!f.waits && r.state === 'waited') return false;
    if (f.status === 'running' && r.state !== 'running') return false;
    if (f.status === 'done' && r.state !== 'done') return false;
    if (f.status === 'problem' && !PROBLEM.has(r.state)) return false;
    if (f.text) {
      const hay = `#${r.issue} ${r.issue} ${r.title} ${r.run} ${r.account} ${r.model}`.toLowerCase();
      if (!hay.includes(f.text)) return false;
    }
    return true;
  }

  function costText(c) {
    if (!c) return '';
    const parts = [];
    const t = c.tokens || {};
    if (t.input !== undefined) parts.push(`${t.input.toLocaleString()} in`);
    if (t.output !== undefined) parts.push(`${t.output.toLocaleString()} out`);
    if (c.fiveHourPercent !== null) parts.push(`5h +${c.fiveHourPercent}%`);
    if (c.weeklyPercent !== null) parts.push(`week +${c.weeklyPercent}%`);
    return parts.join(', ') || `${c.attempts.length} receipt(s), no totals yet`;
  }

  function renderProject(p, f) {
    const runs = p.runs.filter((r) => runVisible(r, f));
    const head = el('div', { class: 'head' },
      el('h2', { text: p.label }),
      p.repository ? el('a', { href: `https://github.com/${p.repository.split('/').map(encodeURIComponent).join('/')}/issues`, target: '_blank', rel: 'noopener noreferrer', class: 'small', text: 'issues' }) : null,
      el('span', { class: 'small muted', text: p.root }));
    const info = [];
    const w = p.watcher;
    if (!w) info.push(el('div', { text: 'Watcher status unavailable.' }));
    else {
      const bits = [w.alive ? `running${w.state ? ` (${w.state})` : ''}` : `not running (last update ${when(w.updated)})`];
      if (w.parallel) bits.push(`${w.parallel} slots`);
      if (w.stale) bits.push('watcher.json not updated for over 3 minutes: data may be stale');
      if (p.paused) bits.push('PAUSED');
      if (p.stopRequested) bits.push('stop after current requested');
      info.push(el('div', { text: `Watcher: ${bits.join(' · ')}` }));
    }
    if (p.error) info.push(el('div', { class: 'note', text: p.error }));
    if (p.queue) {
      info.push(el('div', { text: `Queue as of ${when(p.queue.at)}: ${p.queue.ready} ready, ${p.queue.eligible} eligible${p.queue.notAdmissible ? `, ${p.queue.notAdmissible} not admissible (owner action)` : ''}${p.queue.note ? ` (${p.queue.note})` : ''}` }));
      if (p.queue.issues.length) info.push(el('ul', null, p.queue.issues.map((q) => el('li', null,
        el('a', { href: issueUrl(p.repository, q.issue), target: '_blank', rel: 'noopener noreferrer', text: `#${q.issue}` }),
        ` ${q.title} · ${q.admissible ? '' : 'NOT ADMISSIBLE · '}${q.why.join('; ')}`))));
      if (p.queue.cooldowns.length) info.push(el('div', { class: 'muted', text: `Cooling down: ${p.queue.cooldowns.join('; ')}` }));
    } else if (w && w.alive) info.push(el('div', { class: 'muted', text: 'Queued tasks: not available (the watcher records ready issues only while it is idle).' }));
    for (const x of [...p.waits, ...p.holds]) {
      info.push(el('div', null, x.until ? 'Waiting ' : 'Held ',
        el('a', { href: issueUrl(p.repository, x.issue), target: '_blank', rel: 'noopener noreferrer', text: `#${x.issue}` }),
        x.until ? ` until ${when(x.until)}` : '', x.repair ? ` on repair #${x.repair}` : '', x.reason ? ` (${x.reason})` : ''));
    }

    const rows = runs.map((r) => {
      const url = issueUrl(p.repository, r.issue);
      const end = r.state === 'running' ? Date.now() : (r.ended ? new Date(r.ended).getTime() : null);
      const elapsed = r.started && end ? span(end - new Date(r.started).getTime()) : '';
      const what = r.state === 'running' ? [r.phase, r.step && r.step !== r.phase ? r.step : '', r.stepDetail].filter(Boolean).join(': ') : (r.reason || r.outcome);
      const tr = el('tr', { class: `run${r.key === selectedKey ? ' selected' : ''}`, onclick: (ev) => { if (ev.target.closest('a')) return; viewer.openRun(p, r); } },
        el('td', null, el('span', { class: `badge ${r.state}`, text: r.state })),
        el('td', { class: 'num' }, url ? el('a', { href: url, target: '_blank', rel: 'noopener noreferrer', text: `#${r.issue}` }) : `#${r.issue}`,
          r.attempts > 1 ? el('div', { class: 'small muted', text: `attempt ${r.attempt}/${r.attempts}` }) : null),
        el('td', { class: 'title' }, el('button', { class: 'run-title', text: r.title || '(title not recorded)' }),
          el('div', { class: 'small muted', text: r.run }),
          r.notes.map((n) => el('div', { class: 'note', text: `⚠ ${n}` }))),
        el('td', { class: 'small', text: what || '' }),
        el('td', { class: 'small', text: [r.runtime, r.model, r.effort].filter(Boolean).join(' · ') || '—' }, el('div', { class: 'muted', text: r.account }),
          r.requestedAccount ? el('div', { class: 'muted', text: r.requestedAccount === r.account ? 'pinned by the issue' : `pinned: ${r.requestedAccount}` }) : null),
        el('td', { class: 'small num', text: when(r.started) }, el('div', { class: 'muted', text: elapsed })),
        el('td', { class: 'small num', text: r.lastActivity ? ago(r.lastActivity) : '—' }),
        el('td', { class: 'small', text: costText(r.cost) || '—' }));
      return tr;
    });
    const table = rows.length
      ? el('table', { class: 'runs' }, el('thead', null, el('tr', null, ['Status', 'Issue', 'Title', 'Phase / outcome', 'Runtime', 'Started', 'Activity', 'Cost'].map((h) => el('th', { text: h })))), el('tbody', null, rows))
      : el('div', { class: 'empty', text: p.runs.length ? 'No run matches the filters.' : 'No run in this period.' });
    return el('div', { class: 'card' }, head, info.length ? el('div', { class: 'info' }, info) : null, table);
  }

  function renderAccounts(accounts) {
    if (!accounts || !accounts.length) return el('div', { class: 'card info empty', text: 'Account usage and cooldowns unavailable locally.' });
    const pct = (w) => (w ? `${w.used}%${w.resets ? (w.resets < Date.now() ? ' (expired)' : ` (resets ${when(w.resets)})`) : ''}` : '—');
    return el('div', { class: 'card accounts' },
      el('div', { class: 'head' }, el('h2', { text: 'Accounts' }), el('span', { class: 'small muted', text: 'last local readings; the dashboard never queries providers' })),
      el('table', null,
        el('thead', null, el('tr', null, ['Account', '5-hour used', 'Weekly used', 'Read', 'Cooldown'].map((h) => el('th', { text: h })))),
        el('tbody', null, accounts.map((a) => el('tr', null,
          el('td', { text: a.account }), el('td', { text: pct(a.fiveHour) }), el('td', { text: pct(a.weekly) }),
          el('td', { text: a.usageAt ? ago(a.usageAt) : 'never' }),
          el('td', { text: a.signInSince ? 'sign in needed: run PING_ALL_ACCOUNTS.cmd' : a.cooldownUntil ? `until ${when(a.cooldownUntil)}: ${a.cooldownReason}` : '' }))))));
  }

  function render() {
    if (!data) return;
    const f = filters();
    const repoSelect = $('f-repo');
    const want = ['', ...data.projects.map((p) => p.id)].join('|');
    if (repoSelect.dataset.ids !== want) {
      const keep = repoSelect.value;
      repoSelect.replaceChildren(el('option', { value: '', text: 'All' }), ...data.projects.map((p) => el('option', { value: p.id, text: p.label })));
      repoSelect.value = data.projects.some((p) => p.id === keep) ? keep : '';
      repoSelect.dataset.ids = want;
    }
    const projects = data.projects.filter((p) => !f.repo || p.id === f.repo);
    const active = (p) => p.runs.some((r) => r.state === 'running');
    projects.sort((a, b) => Number(active(b)) - Number(active(a)));
    const parts = [];
    if (!data.sharedState || !data.sharedState.registry) parts.push(el('div', { class: 'card info note', text: 'No project registry (projects.json) in the shared queue state: only projects passed with --root are shown.' }));
    if (!projects.length) parts.push(el('div', { class: 'empty', text: 'No queue project is registered yet. A project appears once its watcher has started.' }));
    for (const p of projects) parts.push(renderProject(p, f));
    if (!f.repo) parts.push(renderAccounts(data.accounts));
    const box = $('overview'), top = box.scrollTop;
    box.replaceChildren(...parts.filter(Boolean));
    box.scrollTop = top;
  }

  async function poll() {
    try {
      data = await getJson(`/api/state?days=${filters().days}`);
      lastOk = Date.now();
      $('conn').textContent = `live · updated ${when(data.generated)}:${pad(new Date(data.generated).getSeconds())}`;
      $('conn').className = 'conn';
      render();
      viewer.refresh((project, key) => data.projects.find((p) => p.id === project)?.runs.find((r) => r.key === key));
    } catch (e) {
      $('conn').textContent = lastOk ? `dashboard server unreachable since ${when(new Date(lastOk).toISOString())}: the data shown is from then (${e.message})` : `dashboard server unreachable (${e.message})`;
      $('conn').className = 'conn down';
    }
  }
  for (const id of ['f-repo', 'f-status', 'f-waits', 'f-text']) $(id).addEventListener('input', render);
  $('f-days').addEventListener('change', poll);

  // A deep link (#run=<project>/<issue>/<run>&file=<id>) reopens a run after a reload or restart.
  async function start() {
    await poll();
    const hash = new URLSearchParams(location.hash.slice(1));
    const key = hash.get('run');
    const m = key && /^([0-9a-f]{12})\/(\d+)\/(\d{8}-\d{6}-[0-9a-f]{6})$/.exec(key);
    if (m && data) {
      const project = data.projects.find((p) => p.id === m[1]);
      if (project) {
        const known = project.runs.find((r) => r.key === key);
        await viewer.openRun(project, known || { key, issue: Number(m[2]), run: m[3], state: 'unknown', title: '', attempts: 1 }, hash.get('file') || undefined);
      }
    }
    setInterval(poll, POLL_MS);
  }
  start();
})();
