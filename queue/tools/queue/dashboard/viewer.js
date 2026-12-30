'use strict';
// Shared by the board (page.js) and the run list (app.js): small helpers and the log viewer, which works on
// the page's v-* elements. Every value from the server is untrusted text: it is only ever placed with
// textContent or as an attribute value; nothing here builds HTML from data.

const Dash = (() => {
  const $ = (id) => document.getElementById(id);
  const LOG_POLL_MS = 1500, CHUNK = 1024 * 1024;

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
  // When an entry was written: hours and minutes, the seconds while the mouse is over it, then the date as a tooltip.
  // `after`: the entry has no time of its own and this is the last one before it.
  function stamp(at, after) {
    const d = new Date(at || NaN);
    if (Number.isNaN(d.getTime())) return el('span', { class: 'at' });
    const full = () => `${after ? 'After ' : ''}${d.toLocaleString(undefined, { weekday: 'short', month: 'short', day: 'numeric' })}, ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())} (${ago(d)})`;
    const node = el('span', { class: 'at', onmouseenter: () => { node.title = full(); } }, after ? null : [`${pad(d.getHours())}:${pad(d.getMinutes())}`, el('span', { class: 'sec', text: `:${pad(d.getSeconds())}` })]);
    return node;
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

  function createLogViewer({ onOpen = () => { }, onFile = () => { }, onClose = () => { } } = {}) {

    const LH = 18, MAX_PX = 15000000;
    const logBox = $('v-log'), spacer = $('v-spacer'), win = $('v-window');
    let view = null;   // the open run and file
    let token = 0;

    function lineCount() { return view ? view.lines.length + (view.carry ? 1 : 0) : 0; }

    // A trace entry starts with its local time, "[10:04:19] " or "10:04:19 step: ...", without the date: that is the
    // run's, one day further each time the clock passes midnight. Other logs start a line with a full date, or are
    // JSON events with a timestamp. Lines without one get minus the time of the last line that had one.
    const CLOCK = /^(?:\[(\d\d):(\d\d):(\d\d)\] |(\d\d):(\d\d):(\d\d) )/;
    function timeOf(text) {
      const last = Math.abs(view.times.at(-1) || 0);
      const m = view.file === 'trace' ? CLOCK.exec(text) : null;
      let at = NaN;
      if (m && view.day) {
        const d = new Date(last || view.day);
        d.setHours(m[1] ?? m[4], m[2] ?? m[5], m[3] ?? m[6], 0);
        if (last && last - d > 12 * 3600000) d.setDate(d.getDate() + 1);
        at = d.getTime();
      } else if (view.file !== 'trace') {
        const iso = /^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\S*)/.exec(text) || (text[0] === '{' && /"timestamp":\s?"(\d{4}-[^"]+)"/.exec(text));
        if (iso) at = Date.parse(iso[1]);
      }
      return at || -last;
    }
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
        const partial = i >= view.lines.length;
        const at = partial ? 0 : view.times[i];
        const text = view.file === 'trace' && at > 0 ? lineAt(i).replace(CLOCK, '') : lineAt(i);   // shown beside it instead
        const tx = el('span', { class: 'tx' });
        if (query) {
          const lower = text.toLowerCase();
          let from = 0, hit;
          // A multi-megabyte JSON line can contain millions of matches. Keep the text intact.
          let highlights = 0;
          while (highlights++ < 500 && (hit = lower.indexOf(query, from)) !== -1) {
            tx.append(text.slice(from, hit), el('mark', { text: text.slice(hit, hit + query.length) }));
            from = hit + query.length;
          }
          tx.append(text.slice(from));
        } else tx.textContent = text;
        rows.push(el('div', { class: `ln${partial ? ' partial' : ''}${i === view.current ? ' current' : ''}` }, el('span', { class: 'no', text: String(i + 1) }), stamp(Math.abs(at), at < 0), tx));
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
      for (const p of parts) { view.times.push(timeOf(p)); view.lines.push(p.endsWith('\r') ? p.slice(0, -1) : p); }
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
            Object.assign(view, { lines: [], times: [], carry: '', next: 0, matches: [], current: -1, notice: 'File changed or truncated. Reloaded from its start.' });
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
      $('v-follow').checked = true;   // the newest line first; scrolling up stops it
      logBox.scrollLeft = 0;
      view.file = fileId; view.lines = []; view.times = []; view.carry = ''; view.next = 0; view.size = 0; view.matches = []; view.current = -1;
      view.unseen = 0; view.notice = ''; view.initialDone = false; view.busy = false; view.query = '';
      $('v-search').value = ''; updateCount();
      const href = `/api/raw?${view.base}&f=${encodeURIComponent(fileId)}`;
      $('v-raw').href = href; $('v-download').href = `${href}&download=1`;
      win.replaceChildren(); spacer.style.height = '0px'; setScroll(0); updateNew();
      onFile(view.key, fileId);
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
      const t = ++token;
      const day = /^(\d{4})(\d\d)(\d\d)-(\d\d)(\d\d)(\d\d)/.exec(run.run);   // the run's id is its local start
      view = { project, day: day && new Date(day[1], day[2] - 1, day[3], day[4], day[5], day[6]).getTime(), times: [], requested: fileId, key: run.key, base: `p=${encodeURIComponent(project.id)}&i=${run.issue}&r=${encodeURIComponent(run.run)}`, lines: [], carry: '', next: 0, size: 0, matches: [], current: -1, query: '' };
      onOpen(run.key);
      updateRun(run);
      $('v-follow').checked = true;
      $('v-search').value = '';
      $('v-file').replaceChildren();
      for (const id of ['v-raw', 'v-download']) $(id).removeAttribute('href');
      $('v-copy').disabled = true;
      $('v-status').textContent = 'Looking for logs…';
      win.replaceChildren(); spacer.style.height = '0px';
      updateCount(); updateNew();
      return refreshFiles(t);
    }

    function closeViewer() {
      token++; view = null;
      onClose();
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
    window.addEventListener('resize', () => { if (view && $('v-follow').checked) scrollToEnd(); else renderLog(); });

    setInterval(() => { if (view) pull(token); }, LOG_POLL_MS);

    // The page's poll: `run` is the open run as the server sees it now, or undefined.
    function refresh(find) {
      if (!view) return;
      const run = find(view.project.id, view.key);
      if (run) updateRun(run);
      else if (view.live) {
        view.live = false;
        $('v-sub').textContent = `Run ${view.key} · outside the current results, status unavailable`;
      }
      refreshFiles(token);
    }

    return { openRun, closeViewer, refresh, redraw: () => { if ($('v-follow').checked) scrollToEnd(); else renderLog(); }, get key() { return view ? view.key : ''; } };
  }

  return { $, el, getJson, when, stamp, span, ago, bytes, issueUrl, pad, createLogViewer };
})();
