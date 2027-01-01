'use strict';
// The night shift in the page (page.js): a panel per project, and the finished change that waits at the top of a
// card's details. Model text and settings are only ever placed with textContent.

function createNight({ key, project, alive, send, toast, show, imageLink, refresh }) {
  const { $, el, when, ago, issueUrl } = Dash;
  const CLEAN = 5;
  const STAGES = { suggests: 'Suggests', queues: 'Queues', publishes: 'Publishes' };
  const ITEMS = { next: 'Next', open: 'Later', working: 'Working on it', waiting: 'Waits for you', finished: 'Finished', skipped: 'Skipped' };
  const RESULTS = { suggested: 'Suggested', failed: 'Dry run failed', held: 'Waits for you', accepted: 'Accepted', edited: 'Accepted, edited', returned: 'Sent back', refused: 'Refused', published: 'Published', reverted: 'Reverted', nothing: 'Nothing to do', 'needs-owner': 'Needs you', blocked: 'Blocked' };
  const READ_ONLY = 'Open the board with START_AGENT_QUEUE.cmd /dashboard to use its actions.';
  const opened = new Map(), drafts = new Map();   // what the owner opened or typed outlives a rebuild
  let busy = false, last = null, panelSeen = '', change = null, changeSeen = '';

  const received = () => (alive() ? 'Received. The queue carries it out at its next poll.' : 'Received. No queue is running for this project: it is carried out once you start it.');
  async function act(action, input) {
    if (busy) return false;
    busy = true; redraw();
    let ok = true;
    try { await send(action, input); toast(received()); } catch (e) { ok = false; toast(e.message, true); }
    busy = false;
    await refresh(); redraw();
    return ok;
  }
  const button = (text, action, input, cls = '') => el('button', { type: 'button', class: cls, text, disabled: !key || busy ? '' : null, title: key ? null : READ_ONLY, onclick: () => act(action, input) });
  const issueButton = (issue) => (issue ? el('button', { type: 'button', class: 'link', text: `#${issue}`, onclick: () => { $('night').hidePopover(); show(issue); } }) : null);
  const fold = (id, title, open, ...inside) => el('details', { open: (opened.has(id) ? opened.get(id) : open) ? '' : null, ontoggle: (e) => opened.set(id, e.target.open) }, el('summary', { text: title }), ...inside);

  // ---- The panel ----

  function progress(job) {
    const clean = `${job.clean} clean ${job.clean === 1 ? 'result' : 'results'} in a row`;
    if (job.suggestOnly) return 'Only lists what it finds, on this computer.';
    if (job.stage === 'suggests') return 'Changes nothing until you approve it.';
    if (job.waitForOwner) return `Always waits for your OK. ${clean} so far.`;
    return job.stage === 'publishes' ? `Publishes by itself. ${clean}.` : `${job.clean} of ${CLEAN} clean results, then it publishes by itself.`;
  }
  function why(job) {
    if (job.pending) return received();
    if (job.reason) return job.reason;
    return job.nextDue ? `May run again ${when(job.nextDue)}.` : 'Starts when the project is idle.';
  }

  function jobSection(job) {
    const buttons = [];
    if (job.paused) buttons.push(button('Resume', 'night-resume', { job: job.name }));
    else {
      if (!job.approved && !job.suggestOnly) buttons.push(button('Approve', 'night-approve', { job: job.name }, 'primary'));
      buttons.push(button('Pause', 'night-pause', { job: job.name }));
    }
    const results = job.results.filter((r) => r.outcome);
    return el('section', { 'data-job': job.name },
      el('div', { class: 'line' },
        el('div', null, el('h3', null, job.title, el('span', { class: 'chip', text: job.paused ? 'Paused' : STAGES[job.stage] || job.stage })), el('div', { text: progress(job) }), el('div', { class: 'muted', text: why(job) })),
        el('div', { class: 'actions' }, job.pending ? null : buttons)),
      job.items.length ? el('ol', { 'aria-label': 'Items' }, job.items.map((i) => el('li', null,
        el('span', { class: `state ${i.state}`, text: ITEMS[i.state] }),
        el('div', null, i.text, i.issue && i.state !== 'next' && i.state !== 'open' ? ' ' : null, i.state !== 'next' && i.state !== 'open' ? issueButton(i.issue) : null, i.reason ? el('div', { class: 'muted', text: i.reason }) : null, i.pending ? el('div', { class: 'muted', text: received() }) : null),
        i.pending ? null : i.state === 'skipped' ? button('Put back', 'night-restore', { job: job.name, item: i.text }) : ['next', 'open'].includes(i.state) ? button('Skip', 'night-skip', { job: job.name, item: i.text }) : null))) : null,
      job.suggestions ? fold(`${job.name}/suggestions`, `Would do (${job.suggestions.items.length}), ${ago(job.suggestions.at)}`, job.stage === 'suggests', job.suggestions.summary ? el('p', { text: job.suggestions.summary }) : null,
        el('ul', null, job.suggestions.items.map((s) => el('li', null, el('div', null, el('b', { text: s.title }), s.detail ? el('div', { text: s.detail }) : null, s.files.length ? el('div', { class: 'muted', text: s.files.join(', ') }) : null))))) : null,
      results.length ? fold(`${job.name}/results`, 'Last results', false, el('ul', null, results.map((r) => el('li', null, el('span', { class: `state ${r.outcome === 'held' ? 'waiting' : r.outcome}`, text: RESULTS[r.outcome] || r.outcome }),
        el('div', null, r.summary || '', ' ', issueButton(r.issue), el('div', { class: 'muted', text: when(r.at) })))))) : null);
  }

  function renderPanel(shift) {
    last = shift;
    const box = $('night'), head = $('night-button');
    head.hidden = !shift;
    if (!shift) { if (box.matches(':popover-open')) box.hidePopover(); return; }
    const seen = JSON.stringify([shift, busy, alive(), project().id, Math.floor(Date.now() / 60000)]);
    if (seen === panelSeen) return;
    panelSeen = seen;
    head.replaceChildren('Night shift', shift.waiting ? el('span', { class: 'count', title: `${shift.waiting} waiting for you`, text: shift.waiting }) : '');
    head.className = shift.problem ? 'alert' : '';
    const top = box.scrollTop, buttons = [...box.querySelectorAll('button')], focus = buttons.indexOf(document.activeElement);
    box.replaceChildren(
      shift.enabled ? '' : el('p', { text: `The night shift is off: ${shift.problem}` }),
      shift.objective ? el('h2', { text: 'Objective' }) : '', shift.objective ? el('p', { class: 'goal', text: shift.objective }) : '',
      shift.enabled && !shift.jobs.length ? el('p', { text: 'No job is listed in your settings.' }) : '',
      ...(key ? [] : [el('p', { class: 'muted', text: `Read-only. ${READ_ONLY}` })]),
      ...(shift.enabled ? [...shift.jobs].sort((a, b) => Number(b.name === 'objective') - Number(a.name === 'objective')).map(jobSection) : []));
    box.scrollTop = top;
    if (focus >= 0) box.querySelectorAll('button')[focus]?.focus({ preventScroll: true });
  }

  // ---- The finished change ----

  function renderChange(task, evidence = []) {
    change = { task, evidence };
    const box = $('change');
    if (!task || !task.sha || !['held', 'filed'].includes(task.state)) { changeSeen = ''; box.replaceChildren(); return; }
    const seen = JSON.stringify([task, evidence, busy, alive()]);
    if (seen === changeSeen && box.children.length) return;
    changeSeen = seen;
    const issue = task.issue, held = task.state === 'held';
    const url = (issueUrl(project().repository, issue) || '').replace(/\/issues\/\d+$/, `/compare/${task.base}...${task.sha}`);
    const typing = document.activeElement?.id === 'night-text' ? document.activeElement.selectionStart : -1;
    const input = el('textarea', { id: 'night-text', rows: '3', maxlength: '4000', 'aria-label': 'Message about this change', placeholder: 'What to change, or why you refuse it', disabled: key ? null : '', oninput: (e) => drafts.set(issue, e.target.value) });
    input.value = drafts.get(issue) || '';
    const decide = async (action) => {
      const text = input.value.trim();
      if (action === 'night-changes' && !text) { toast('Say what to change.', true); input.focus(); return; }
      if (await act(action, { issue, sha: task.sha, text })) { drafts.delete(issue); if ($('night-text')) $('night-text').value = ''; }
    };
    const choice = (text, action, cls = '') => el('button', { type: 'button', class: cls, text, disabled: !key || busy ? '' : null, title: key ? null : READ_ONLY, onclick: () => decide(action) });
    const shown = task.files.slice(0, 30);
    box.replaceChildren(
      el('h3', { text: task.title || 'Finished change' }),
      task.notice ? el('div', { class: 'notice', text: task.notice }) : '',
      task.about ? el('div', { class: 'text', text: task.about }) : '',
      task.changes.length ? el('ul', null, task.changes.map((t) => el('li', { text: t }))) : '',
      task.objective ? el('h3', { text: 'Objective' }) : '', task.objective ? el('div', { text: task.objective }) : '',
      task.item ? el('h3', { text: 'Item' }) : '', task.item ? el('div', { text: task.item }) : '',
      evidence.length ? el('h3', { text: 'Screenshots' }) : '',
      evidence.length ? el('div', { class: 'shots' }, evidence.map((i) => el('a', { href: imageLink(i.id), target: '_blank', rel: 'noopener noreferrer', title: i.name }, el('img', { src: imageLink(i.id), alt: i.name, loading: 'lazy', onerror: (e) => e.target.parentNode.remove() })))) : '',
      el('h3', { text: `Changed files (${task.files.length})` }), el('ul', null, shown.map((f) => el('li', { text: f })), task.files.length > shown.length ? el('li', { text: `and ${task.files.length - shown.length} more` }) : null),
      !url ? '' : el('p', null, el('a', { href: url, target: '_blank', rel: 'noopener noreferrer', text: 'See the difference on GitHub' })),
      task.pending ? el('div', { class: 'notice', text: `${{ accept: 'You accepted it.', changes: 'You asked for changes.', refuse: 'You refused it.' }[task.pending] || ''} ${received()}` })
        : held ? el('div', null, input, el('div', { class: 'actions' }, choice('Accept', 'night-accept', 'primary'), choice('Ask for changes', 'night-changes'), choice('Refuse', 'night-refuse')),
          key ? '' : el('div', { class: 'muted', text: `Read-only. ${READ_ONLY}` })) : '');
    if (typing >= 0 && $('night-text')) { $('night-text').focus({ preventScroll: true }); $('night-text').setSelectionRange(typing, typing); }
  }

  function redraw() { if (last) renderPanel(last); if (change) renderChange(change.task, change.evidence); }
  return { renderPanel, renderChange };
}
