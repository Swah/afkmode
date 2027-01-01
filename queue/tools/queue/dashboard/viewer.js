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

    // What is on screen: the time shown beside a line is left out of its text.
    function shown(i) {
      if (i >= view.lines.length) return `${view.carry}  (no newline)`;
      return view.file === 'trace' && view.times[i] > 0 ? view.lines[i].replace(CLOCK, '') : view.lines[i];
    }

    // Long lines wrap. Only the rows in view are drawn, so the wrapping is worked out here, in characters of the
    // fixed-width font: `breaks[i]` has the offsets where line i's second and later rows start (null for a single
    // row), `tops[i]` the rows above line i, and the last of `tops` the rows of the whole log.
    const TAB = 8, UNEVEN = /[\t\u2e80-\uffff]/;
    let width = 0, cols = Infinity;
    function rowEnd(text, start, uneven) {
      if (!uneven) return start + cols;
      let used = 0, i = start;
      for (; i < text.length; i++) {
        const c = text.charCodeAt(i);
        used += c === 9 ? TAB - used % TAB : c < 0x2e80 ? 1 : c >= 0xd800 && c <= 0xdfff ? 1.25 : 2;   // an emoji is two halves, 2.5 wide
        if (used > cols) break;
      }
      return i < text.length && /[\udc00-\udfff]/.test(text[i]) ? i - 1 : i;
    }
    function wrap(text) {
      const uneven = UNEVEN.test(text);
      const breaks = [];
      for (let start = 0; ;) {
        const end = rowEnd(text, start, uneven);
        if (end >= text.length) break;
        // After a space, unless that leaves most of the row empty: a long path or JSON breaks anywhere.
        const space = text.slice(start, end + 1).lastIndexOf(' ');
        start = space >= cols / 2 ? start + space + 1 : end;
        if (start >= text.length) break;
        breaks.push(start);
      }
      return breaks.length ? breaks : null;
    }
    function layout(from) {
      view.breaks.length = from; view.tops.length = from + 1;
      for (let i = from; i < lineCount(); i++) {
        const breaks = wrap(shown(i));
        view.breaks.push(breaks);
        view.tops.push(view.tops[i] + (breaks ? breaks.length + 1 : 1));
      }
    }
    function lineOfRow(row) {
      let lo = 0, hi = Math.max(0, lineCount() - 1);
      while (lo < hi) {
        const mid = Math.ceil((lo + hi) / 2);
        if (view.tops[mid] <= row) lo = mid; else hi = mid - 1;
      }
      return lo;
    }
    // The log's width changed: wrap again, with the same line at the top.
    function rewrap() {
      const line = lineOfRow(Math.floor(logBox.scrollTop * geometry().ratio / LH));
      const text = el('span', { text: '0'.repeat(100) }), tx = el('span', { class: 'tx' }, text);
      win.replaceChildren(el('div', { class: 'ln' }, el('span', { class: 'no' }), el('span', { class: 'at' }), tx));
      width = logBox.clientWidth;
      cols = Math.max(20, Math.floor(tx.getBoundingClientRect().width / (text.getBoundingClientRect().width / 100)));
      layout(0);
      const g = geometry();
      spacer.style.height = `${g.height}px`;
      setScroll(view.tops[line] * LH / g.ratio);
    }

    function geometry() {
      const total = view ? view.tops.at(-1) * LH : 0;
      const height = Math.min(total, MAX_PX);
      const ratio = height > logBox.clientHeight && total > height ? (total - logBox.clientHeight) / (height - logBox.clientHeight) : 1;
      return { total, height, ratio };
    }

    // Line i, or of a very long one only its rows `from` up to `to`.
    function lineNode(i, from, to) {
      const text = shown(i), query = view.query, at = view.times[i] || 0;
      const startOf = (row) => (row ? view.breaks[i]?.[row - 1] ?? text.length : 0);
      const base = Math.max(0, startOf(from) - query.length);
      const lower = query ? text.slice(base, startOf(to) + query.length).toLowerCase() : '';
      let hit = query ? lower.indexOf(query) : -1;
      const tx = el('span', { class: 'tx' });
      for (let row = from; row < to; row++) {
        let pos = startOf(row);
        const end = startOf(row + 1);
        if (row > from) tx.append(el('wbr'));   // not a <br>: copied text keeps the log's own lines
        while (hit !== -1 && base + hit < end) {
          const hitEnd = base + hit + query.length;
          if (hitEnd > pos) {
            const a = Math.max(pos, base + hit), b = Math.min(hitEnd, end);
            tx.append(text.slice(pos, a), el('mark', { text: text.slice(a, b) }));
            pos = b;
          }
          if (hitEnd > end) break;   // goes on in the next row
          hit = lower.indexOf(query, hit + query.length);
        }
        tx.append(text.slice(pos, end));
      }
      const node = el('div', { class: `ln${i >= view.lines.length ? ' partial' : ''}${i === view.current ? ' current' : ''}` }, el('span', { class: 'no', text: String(i + 1) }), stamp(Math.abs(at), at < 0), tx);
      node.style.height = `${(to - from) * LH}px`;
      return node;
    }

    function renderLog() {
      if (!view) return;
      if (logBox.clientWidth && logBox.clientWidth !== width) rewrap();   // 0 while its tab is hidden
      const g = geometry();
      spacer.style.height = `${g.height}px`;
      const virtualTop = logBox.scrollTop * g.ratio;
      const first = Math.max(0, Math.floor(virtualTop / LH) - 5);
      const last = first + Math.ceil(logBox.clientHeight / LH) + 10;
      const rows = [];
      for (let i = lineOfRow(first); i < lineCount() && view.tops[i] < last; i++) {
        const top = view.tops[i];
        rows.push(lineNode(i, Math.max(first, top) - top, Math.min(last, view.tops[i + 1]) - top));
      }
      win.style.transform = `translateY(${logBox.scrollTop - (virtualTop - first * LH)}px)`;
      win.replaceChildren(...rows);
    }

    function setScroll(top) {
      const max = Math.max(0, logBox.scrollHeight - logBox.clientHeight);
      const want = Math.max(0, Math.min(max, top));
      if (Math.abs(logBox.scrollTop - want) >= 1) logBox.scrollTop = want;
    }
    function scrollToLine(i) {
      renderLog();
      setScroll((view?.tops[i] || 0) * LH / geometry().ratio);
      renderLog();
    }
    // The row of the line's first match, in the middle of the view.
    function scrollToMatch(i) {
      renderLog();
      const at = shown(i).toLowerCase().indexOf(view.query);
      const row = view.tops[i] + (view.breaks[i] || []).findLastIndex((start) => start <= at) + 1;
      setScroll(Math.max(0, row * LH - logBox.clientHeight / 2) / geometry().ratio);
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
      layout(before);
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
            Object.assign(view, { lines: [], times: [], breaks: [], tops: [0], carry: '', next: 0, matches: [], current: -1, notice: 'File changed or truncated. Reloaded from its start.' });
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
        scrollToMatch(view.current);
      }
      renderLog(); updateCount();
    }

    async function openFile(fileId) {
      const t = ++token;
      $('v-follow').checked = true;   // the newest line first; scrolling up stops it
      view.file = fileId; view.lines = []; view.times = []; view.breaks = []; view.tops = [0]; view.carry = ''; view.next = 0; view.size = 0; view.matches = []; view.current = -1;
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
      view = { project, day: day && new Date(day[1], day[2] - 1, day[3], day[4], day[5], day[6]).getTime(), times: [], requested: fileId, key: run.key, base: `p=${encodeURIComponent(project.id)}&i=${run.issue}&r=${encodeURIComponent(run.run)}`, lines: [], breaks: [], tops: [0], carry: '', next: 0, size: 0, matches: [], current: -1, query: '' };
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
    $('v-start').addEventListener('click', () => { $('v-follow').checked = false; scrollToLine(0); });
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
    new ResizeObserver(() => { if (view && $('v-follow').checked) scrollToEnd(); else renderLog(); }).observe(logBox);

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
