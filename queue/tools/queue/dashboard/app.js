'use strict';
// The dashboard page. Every value from the server (titles, reasons, log lines) is untrusted text and
// is only ever placed with textContent or as an attribute value; nothing here builds HTML from data.

(() => {
  const $ = (id) => document.getElementById(id);
  const POLL_MS = 2000, LOG_POLL_MS = 1500, CHUNK = 1024 * 1024;

  function el(tag, props, ...children) {
    const node = document.createElement(tag);
    if (props) for (const [k, v] of Object.entries(props)) {
      if (v === undefined || v === null || v === false) continue;
      if (k === 'class') node.className = v;
      else if (k === 'text') node.textContent = v;
      else if (k.startsWith('on')) node.addEventListener(k.slice(2), v);
      else node.setAttribute(k, v);
    }
    for (const c of children.flat()) if (c !== null && c !== undefined && c !== false) node.append(c instanceof Node ? c : String(c));
    return node;
  }

  async function getJson(url) {
    const res = await fetch(url, { cache: 'no-store', credentials: 'same-origin' });
    const body = await res.json().catch(() => ({}));
    if (!res.ok) throw new Error(body.error || `HTTP ${res.status}`);
    return body;
  }

  const pad = (n) => String(n).padStart(2, '0');
  function when(iso) {
    if (!iso) return '';
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return '';
    const today = new Date();
    const time = `${pad(d.getHours())}:${pad(d.getMinutes())}`;
    return d.toDateString() === today.toDateString() ? time : `${d.toLocaleDateString(undefined, { month: 'short', day: 'numeric' })} ${time}`;
  }
  function span(ms) {
    if (ms === null || ms === undefined || !Number.isFinite(ms) || ms < 0) return '';
    const m = Math.floor(ms / 60000), h = Math.floor(m / 60);
    if (h >= 24) return `${Math.floor(h / 24)}d ${h % 24}h`;
    return h ? `${h}h ${pad(m % 60)}m` : m ? `${m}m` : `${Math.floor(ms / 1000)}s`;
  }
  const ago = (iso) => (iso ? `${span(Date.now() - new Date(iso).getTime())} ago` : '');
  function bytes(n) {
    if (!Number.isFinite(n)) return '';
    return n < 1024 ? `${n} B` : n < 1048576 ? `${(n / 1024).toFixed(1)} KB` : `${(n / 1048576).toFixed(1)} MB`;
  }
  const issueUrl = (repo, n) => (repo && /^[\w.-]+\/[\w.-]+$/.test(repo) ? `https://github.com/${repo.split('/').map(encodeURIComponent).join('/')}/issues/${Number(n)}` : null);

  // ---- Overview ------------------------------------------------------------------------------

  let data = null, lastOk = 0, selectedKey = '';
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
      const tr = el('tr', { class: `run${r.key === selectedKey ? ' selected' : ''}`, onclick: (ev) => { if (ev.target.closest('a')) return; openRun(p, r); } },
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
          el('td', { text: a.cooldownUntil ? `until ${when(a.cooldownUntil)}: ${a.cooldownReason}` : '' }))))));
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
      if (view) {
        const run = data.projects.find((p) => p.id === view.project.id)?.runs.find((r) => r.key === view.key);
        if (run) updateRun(run);
        else if (view.live) {
          view.live = false;
          $('v-sub').textContent = `Run ${view.key} · outside the current results, status unavailable`;
        }
        refreshFiles(token);
      }
    } catch (e) {
      $('conn').textContent = lastOk ? `dashboard server unreachable since ${when(new Date(lastOk).toISOString())}: the data shown is from then (${e.message})` : `dashboard server unreachable (${e.message})`;
      $('conn').className = 'conn down';
    }
  }
  for (const id of ['f-repo', 'f-status', 'f-waits', 'f-text']) $(id).addEventListener('input', render);
  $('f-days').addEventListener('change', poll);

  // ---- Log viewer --------------------------------------------------------------------------------

  const LH = 18, MAX_PX = 15000000;
  const logBox = $('v-log'), spacer = $('v-spacer'), win = $('v-window');
  let view = null;   // the open run and file
  let token = 0;

  function lineCount() { return view ? view.lines.length + (view.carry ? 1 : 0) : 0; }
  function lineAt(i) { return i < view.lines.length ? view.lines[i] : view.carry; }

  function geometry() {
    const total = lineCount() * LH;
    const height = Math.min(total, MAX_PX);
    const ratio = height > logBox.clientHeight && total > height ? (total - logBox.clientHeight) / (height - logBox.clientHeight) : 1;
    return { total, height, ratio };
  }

  function renderLog() {
    if (!view) return;
    const g = geometry();
    spacer.style.height = `${g.height}px`;
    const virtualTop = logBox.scrollTop * g.ratio;
    const first = Math.max(0, Math.floor(virtualTop / LH) - 5);
    const count = Math.ceil(logBox.clientHeight / LH) + 10;
    const n = lineCount();
    const rows = [];
    const query = view.query;
    for (let i = first; i < Math.min(n, first + count); i++) {
      const text = lineAt(i);
      const tx = el('span', { class: 'tx' });
      if (query) {
        const lower = text.toLowerCase();
        let at = 0, hit;
        // A multi-megabyte JSON line can contain millions of matches. Keep the text intact.
        let highlights = 0;
        while (highlights++ < 500 && (hit = lower.indexOf(query, at)) !== -1) {
          tx.append(text.slice(at, hit), el('mark', { text: text.slice(hit, hit + query.length) }));
          at = hit + query.length;
        }
        tx.append(text.slice(at));
      } else tx.textContent = text;
      const partial = i >= view.lines.length;
      rows.push(el('div', { class: `ln${partial ? ' partial' : ''}${i === view.current ? ' current' : ''}` }, el('span', { class: 'no', text: String(i + 1) }), tx));
    }
    win.style.transform = `translateY(${logBox.scrollTop - (virtualTop - first * LH)}px)`;
    win.replaceChildren(...rows);
  }

  function setScroll(top) {
    const max = Math.max(0, logBox.scrollHeight - logBox.clientHeight);
    const want = Math.max(0, Math.min(max, top));
    if (Math.abs(logBox.scrollTop - want) >= 1) logBox.scrollTop = want;
  }
  function scrollToLine(i, center) {
    renderLog();
    const g = geometry();
    setScroll(Math.max(0, i * LH - (center ? logBox.clientHeight / 2 : 0)) / g.ratio);
    renderLog();
  }
  function scrollToEnd() {
    renderLog();   // the spacer first, so the end is the real end
    setScroll(logBox.scrollHeight);
    renderLog();
    if (view) view.unseen = 0;
    updateNew();
  }
  function atEnd() { return logBox.scrollTop + logBox.clientHeight >= logBox.scrollHeight - 1; }

  logBox.addEventListener('scroll', () => {
    if (!view) return;
    if (!atEnd() && $('v-follow').checked) $('v-follow').checked = false;
    if (atEnd()) { view.unseen = 0; updateNew(); }
    requestAnimationFrame(renderLog);
  });

  function updateNew() {
    const b = $('v-new');
    if (view && view.unseen > 0 && !$('v-follow').checked) { b.hidden = false; b.textContent = `${view.unseen} new line(s) below`; }
    else b.hidden = true;
  }

  function setStatus() {
    if (!view) return;
    const s = $('v-status');
    const loaded = view.next >= view.size;
    const parts = [`${bytes(view.next)} of ${bytes(view.size)} loaded`, `${lineCount().toLocaleString()} lines from line 1`];
    if (!loaded) parts.push(view.waiting ? 'incomplete UTF-8 character at end of file · Raw preserves every byte' : 'loading…');
    if (view.live) parts.push('live: new output appends here');
    if (view.missing) parts.push(view.missing);
    if (view.notice) parts.push(view.notice);
    s.textContent = parts.join(' · ');
    s.className = `v-status${view.notice || view.missing ? ' warn' : ''}`;
    $('v-copy').disabled = !loaded || !view.file || !view.initialDone;
  }

  function append(text) {
    const parts = (view.carry + text).split('\n');
    view.carry = parts.pop();
    const before = view.lines.length;
    for (const p of parts) view.lines.push(p.endsWith('\r') ? p.slice(0, -1) : p);
    if (view.query) {
      if (view.matches.at(-1) === before) view.matches.pop();
      for (let i = before; i < lineCount(); i++) if (lineAt(i).toLowerCase().includes(view.query)) view.matches.push(i);
    }
    return view.lines.length - before;
  }

  async function pull(t) {
    if (!view?.file || view.busy || t !== token) return;
    view.busy = true;
    try {
      for (;;) {
        const base = view.base;
        const r = await getJson(`/api/log?${base}&f=${encodeURIComponent(view.file)}&from=${view.next}&max=${CHUNK}&version=${view.version || ''}`);
        if (t !== token) return;
        if (r.reset) {
          Object.assign(view, { lines: [], carry: '', next: 0, matches: [], current: -1, notice: 'File changed or truncated. Reloaded from its start.' });
          renderLog();
          continue;
        }
        const oldGeometry = geometry();
        const top = logBox.scrollTop * oldGeometry.ratio;
        const added = r.text ? append(r.text) : 0;
        view.waiting = !r.text && r.next < r.size;
        view.next = r.next; view.size = r.size; view.version = r.version;
        if (added && !$('v-follow').checked && view.initialDone) view.unseen += added;
        if (r.text && $('v-follow').checked) scrollToEnd();
        else if (r.text) {
          if (oldGeometry.ratio !== geometry().ratio) setScroll(top / geometry().ratio);
          renderLog();
        }
        updateNew(); setStatus(); updateCount();
        if (r.next >= r.size || r.text === '') break;
      }
      view.initialDone = true;
      setStatus();
      if (view.notice && view.notice.startsWith('could not read')) { view.notice = ''; setStatus(); }
    } catch (e) {
      if (t === token && view) { view.notice = `could not read: ${e.message}`; setStatus(); }
    } finally { if (view && t === token) view.busy = false; }
  }

  function updateCount() {
    if (!view) return;
    $('v-count').textContent = view.query ? `${view.matches.length ? `${Math.max(0, view.matches.indexOf(view.current)) + 1} / ` : ''}${view.matches.length} match(es)` : '';
  }

  function search(step) {
    const q = $('v-search').value.toLowerCase();
    if (q !== view.query) {
      view.query = q;
      view.matches = [];
      if (q) for (let i = 0; i < lineCount(); i++) if (lineAt(i).toLowerCase().includes(q)) view.matches.push(i);
      view.current = -1;
    }
    if (q && view.matches.length && step) {
      const i = view.matches.indexOf(view.current);
      const next = i === -1 ? (step > 0 ? 0 : view.matches.length - 1) : (i + step + view.matches.length) % view.matches.length;
      view.current = view.matches[next];
      $('v-follow').checked = false;
      scrollToLine(view.current, true);
    }
    renderLog(); updateCount();
  }

  async function openFile(fileId) {
    const t = ++token;
    $('v-follow').checked = false;
    logBox.scrollLeft = 0;
    view.file = fileId; view.lines = []; view.carry = ''; view.next = 0; view.size = 0; view.matches = []; view.current = -1;
    view.unseen = 0; view.notice = ''; view.initialDone = false; view.busy = false; view.query = '';
    $('v-search').value = ''; updateCount();
    const href = `/api/raw?${view.base}&f=${encodeURIComponent(fileId)}`;
    $('v-raw').href = href; $('v-download').href = `${href}&download=1`;
    win.replaceChildren(); spacer.style.height = '0px'; setScroll(0); updateNew();
    history.replaceState(null, '', `#run=${encodeURIComponent(view.key)}&file=${encodeURIComponent(fileId)}`);
    renderLog(); setStatus();
    await pull(t);
  }

  function updateRun(run) {
    view.live = run.state === 'running';
    $('v-title').textContent = `${view.project.label} #${run.issue} ${run.title || ''}`;
    $('v-sub').textContent = [`run ${run.run}`, run.state, run.attempts > 1 ? `attempt ${run.attempt} of ${run.attempts}` : '', run.reason].filter(Boolean).join(' · ');
  }

  async function refreshFiles(t) {
    const current = view;
    if (current.listing) return;
    current.listing = true;
    try {
      const listing = await getJson(`/api/run?${view.base}`);
      if (t !== token) return;
      const sel = $('v-file');
      const ids = listing.files.map((f) => f.id);
      // Keep the selection and scroll position when later rounds, gates or reviews appear.
      const signature = JSON.stringify(ids);
      if (view.signature !== signature) {
        view.signature = signature;
        sel.replaceChildren(...listing.files.map((f) => el('option', { value: f.id, text: f.id === 'trace' ? 'Readable trace' : f.id.slice(5) + (f.kind ? ` (${f.kind})` : '') })));
      }
      view.missing = listing.missing || (ids.includes('trace') ? '' : 'Readable trace unavailable on disk.');
      if (view.file) {
        if (!ids.includes(view.file)) view.missing = 'Selected file no longer available on disk.';
        sel.value = view.file;
      } else if (ids.length) {
        const pick = ids.includes(view.requested) ? view.requested : ids[0];
        sel.value = pick;
        openFile(pick);
        if (view.requested && view.requested !== pick) view.notice = 'Requested file unavailable. Showing another file.';
      }
      setStatus();
    } catch (e) {
      if (t === token) { view.missing = `Could not list logs: ${e.message}`; setStatus(); }
    } finally { current.listing = false; }
  }

  function openRun(project, run, fileId) {
    selectedKey = run.key;
    const t = ++token;
    view = { project, requested: fileId, key: run.key, base: `p=${encodeURIComponent(project.id)}&i=${run.issue}&r=${encodeURIComponent(run.run)}`, lines: [], carry: '', next: 0, size: 0, matches: [], current: -1, query: '' };
    $('main').classList.add('split');
    $('viewer').hidden = false;
    updateRun(run);
    $('v-follow').checked = false;
    $('v-search').value = '';
    $('v-file').replaceChildren();
    for (const id of ['v-raw', 'v-download']) $(id).removeAttribute('href');
    $('v-copy').disabled = true;
    $('v-status').textContent = 'Looking for logs…';
    history.replaceState(null, '', `#run=${encodeURIComponent(view.key)}`);
    win.replaceChildren(); spacer.style.height = '0px';
    updateCount(); updateNew(); render();
    return refreshFiles(t);
  }

  function closeViewer() {
    token++; view = null; selectedKey = '';
    $('viewer').hidden = true; $('main').classList.remove('split');
    history.replaceState(null, '', location.pathname);
    render();
  }

  $('v-close').addEventListener('click', closeViewer);
  $('v-file').addEventListener('change', (e) => view && openFile(e.target.value));
  $('v-start').addEventListener('click', () => { $('v-follow').checked = false; scrollToLine(0, false); });
  $('v-end').addEventListener('click', scrollToEnd);
  $('v-follow').addEventListener('change', () => { if ($('v-follow').checked) scrollToEnd(); updateNew(); });
  $('v-new').addEventListener('click', () => { $('v-follow').checked = true; scrollToEnd(); updateNew(); });
  $('v-search').addEventListener('input', () => view && search(0));
  $('v-search').addEventListener('keydown', (e) => { if (e.key === 'Enter' && view) { e.preventDefault(); search(e.shiftKey ? -1 : 1); } });
  $('v-next').addEventListener('click', () => view && search(1));
  $('v-prev').addEventListener('click', () => view && search(-1));
  $('v-copy').addEventListener('click', async () => {
    if (!view) return;
    try { await navigator.clipboard.writeText(view.lines.concat(view.carry).join('\n')); $('v-copy').textContent = 'Copied'; }
    catch (e) { $('v-copy').textContent = 'Copy failed: use Raw'; }
    setTimeout(() => { $('v-copy').textContent = 'Copy all'; }, 2000);
  });
  window.addEventListener('resize', () => renderLog());

  setInterval(() => { if (view) pull(token); }, LOG_POLL_MS);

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
        await openRun(project, known || { key, issue: Number(m[2]), run: m[3], state: 'unknown', title: '', attempts: 1 }, hash.get('file') || undefined);
      }
    }
    setInterval(poll, POLL_MS);
  }
  start();
})();
