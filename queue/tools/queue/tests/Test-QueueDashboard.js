'use strict';
// Offline checks of the queue dashboard (dashboard/server.js) on a throwaway fixture: runs are told
// apart by project and run, every attempt stays reachable, a stale record is reported as such, logs
// read completely and in order across partial writes, and the server is loopback-only, read-only and
// refuses foreign hosts, cross-origin callers and paths outside a run. Run by Test-AgentQueue.ps1;
// prints one line per failure and exits 1 on any.
const fs = require('fs');
const os = require('os');
const path = require('path');
const http = require('http');
const { createServer, listen } = require('../dashboard/server.js');

let bad = 0, checks = 0;
const check = (ok, message) => { checks++; if (!ok) { bad++; console.log(`FAIL ${message}`); } };

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'queue-dashboard-'));
const shared = path.join(tmp, 'shared');
const rootA = path.join(tmp, 'alpha', '.agent-run');
const rootB = path.join(tmp, 'beta', '.agent-run');
for (const d of [shared, path.join(rootA, 'slots'), path.join(rootB, 'slots')]) fs.mkdirSync(d, { recursive: true });
const write = (file, data) => { fs.mkdirSync(path.dirname(file), { recursive: true }); fs.writeFileSync(file, data); };
const json = (file, value) => write(file, JSON.stringify(value));

json(path.join(shared, 'projects.json'), {
  a: { root: rootA, seen: '2026-12-01T10:00:00Z', repository: 'example/alpha' },
  b: { root: rootB, seen: '2026-12-01T10:00:00Z', repository: 'example/beta' },
});
// alpha #7: a failed first attempt and a running retry. beta #7: a record whose process is gone.
const OLD = '20261201-100000-aaaaaa', NEW = '20261201-110000-bbbbbb', BETA = OLD;
json(path.join(shared, 'cost-v1', 'a'.repeat(32) + '.json'), {
  version: 1, kind: 'attempt', repo: 'example/alpha', run: OLD, issue: 7, tokens: { input: 1200 },
});
write(path.join(rootA, 'slots', `7-${OLD}.log`), 'old attempt line 1\nold attempt last line\n');
write(path.join(rootA, `task-7-${OLD}`, 'events.jsonl'), '{"type":"x"}\n');
write(path.join(rootA, `task-7-${OLD}`, 'task.md'), '# Task #7: [agent-task] Alpha seven\n\n- Runtime: claude / account main / model m1 / effort high / difficulty low\n');
write(path.join(rootA, 'queue-ledger.jsonl'), [
  { kind: 'slot-start', issue: 7, run: OLD, account: 'claude:main', at: '2026-12-01T10:00:05Z' },
  { kind: 'slot-end', issue: 7, run: OLD, outcome: 'failed', reason: 'gate failed', at: '2026-12-01T10:30:00Z' },
  { kind: 'slot-start', issue: 7, run: NEW, account: 'claude:main', at: '2026-12-01T11:00:05Z' },
].map((r) => JSON.stringify(r)).join('\n') + '\n');
const liveLog = path.join(rootA, 'slots', `7-${NEW}.log`);
// The writer is mid-line and mid-character: 'é' is C3 A9 and only C3 is on disk yet.
write(liveLog, Buffer.concat([Buffer.from('FIRST LINE\r\nsecond\nthird caf'), Buffer.from([0xc3])]));
json(path.join(rootA, 'slots', '7.json'), { issue: 7, run_id: NEW, phase: 'agent', pid: process.pid, title: '[agent-task] Alpha seven', started: '2026-12-01T11:00:00Z', log: liveLog });
json(path.join(rootA, 'watcher.json'), { pid: process.pid, state: 'working', updated: new Date().toISOString(), parallel: 2 });
write(path.join(rootB, 'slots', `7-${BETA}.log`), '<script>alert(1)</script>\n');
json(path.join(rootB, 'slots', '7.json'), { issue: 7, run_id: BETA, phase: 'agent', pid: 2147483000, title: 'Beta seven', started: '2026-12-01T10:00:00Z' });
write(path.join(tmp, 'private', 'events.jsonl'), 'not a log');
fs.symlinkSync(path.join(tmp, 'private'), path.join(rootB, `task-7-${BETA}`), 'junction');

function request(port, pathAndQuery, headers = {}, method = 'GET') {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, path: pathAndQuery, method, headers: { host: `127.0.0.1:${port}`, ...headers } }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => {
        const body = Buffer.concat(chunks).toString('utf8');
        let parsed = null;
        try { parsed = JSON.parse(body); } catch (e) { /* not JSON */ }
        resolve({ status: res.statusCode, headers: res.headers, body, json: parsed });
      });
    });
    req.on('error', reject);
    req.end();
  });
}

async function main() {
  const { server } = createServer({ port: 0, sharedState: shared, roots: [], log: '' });
  await new Promise((resolve) => listen(server, 0, resolve));
  const port = server.address().port;
  try {
    check(server.address().address === '127.0.0.1', `the server binds loopback only (got ${server.address().address})`);

    const state = (await request(port, '/api/state?days=0')).json;
    const alpha = state.projects.find((p) => p.repository === 'example/alpha');
    const beta = state.projects.find((p) => p.repository === 'example/beta');
    check(alpha && beta && alpha.id !== beta.id, 'both registered projects are listed with distinct ids');
    const a7 = alpha ? alpha.runs.filter((r) => r.issue === 7) : [];
    const old = a7.find((r) => r.run === OLD), live = a7.find((r) => r.run === NEW);
    check(a7.length === 2 && old && live && old.key !== live.key, 'a retried issue lists each attempt separately');
    check(old && old.state === 'failed' && old.attempt === 1 && old.title === '[agent-task] Alpha seven' && old.model === 'm1', 'the finished attempt keeps its outcome, attempt number, title and model from disk');
    check(live && live.state === 'running' && live.attempt === 2, 'the retry is running (attempt 2)');
    const b7 = beta ? beta.runs.find((r) => r.issue === 7) : null;
    check(b7 && b7.key !== old.key && b7.state === 'interrupted' && !b7.cost && old.cost?.tokens.input === 1200,
      'identical issue and run ids in another repository share neither outcome nor cost, and a missing process is reported interrupted');

    // The whole log from its first byte, then the rest once the writer finishes the line.
    const q = `p=${alpha.id}&i=7&r=${NEW}`;
    const files = (await request(port, `/api/run?${q}`)).json.files;
    check(files.length && files[0].id === 'trace', 'the readable trace is the first file of a run');
    let chunk = (await request(port, `/api/log?${q}&f=trace&from=0`)).json;
    check(chunk.text === 'FIRST LINE\r\nsecond\nthird caf' && chunk.next === chunk.size - 1, 'a read starts at the first line and stops before a half-written character');
    fs.appendFileSync(liveLog, Buffer.from([0xa9, 0x0a]));
    chunk = (await request(port, `/api/log?${q}&f=trace&from=${chunk.next}`)).json;
    check(chunk.text === 'é\n' && chunk.next === chunk.size, 'the next read continues exactly where the last one stopped');

    // A large log in pieces: every byte, in order.
    const big = Array.from({ length: 60000 }, (_, i) => `line ${i} ${'x'.repeat(40)} ü中`).join('\n') + '\n';
    write(path.join(rootA, `task-7-${OLD}`, 'round-2', 'events.jsonl'), big);
    let text = '', from = 0, size = 1, reads = 0;
    while (from < size && reads < 100) {
      const r = (await request(port, `/api/log?p=${alpha.id}&i=7&r=${OLD}&f=${encodeURIComponent('task/round-2/events.jsonl')}&from=${from}&max=1048576`)).json;
      text += r.text; from = r.next; size = r.size; reads++;
    }
    check(text === big && reads > 1, `a large log reads completely and in order in several pieces (${reads} reads)`);

    // Read-only, loopback-only, same-origin, and only a run's own files.
    const refused = [
      [await request(port, '/api/state', { host: `evil.example:${port}` }), 421, 'a foreign Host header (DNS rebinding)'],
      [await request(port, '/api/state', { origin: 'http://evil.example' }), 403, 'a cross-origin caller'],
      [await request(port, '/api/state', { origin: `http://localhost:${port}` }), 403, 'a different loopback origin'],
      [await request(port, '/api/state', { 'sec-fetch-site': 'cross-site' }), 403, 'a cross-site fetch'],
      [await request(port, '/api/state', {}, 'POST'), 405, 'a write method'],
      [await request(port, `/api/raw?${q}&f=${encodeURIComponent('task/../../secret.txt')}`), 404, 'a traversal inside a task file id'],
      [await request(port, `/api/log?p=${alpha.id}&i=7&r=${encodeURIComponent('../x')}&f=trace`), 400, 'a run id that is not one'],
      [await request(port, '/server.js'), 404, 'a source file of the dashboard'],
      [await request(port, '/%2e%2e/%2e%2e/secret.txt'), 404, 'an encoded traversal in the page path'],
    ];
    for (const [res, want, what] of refused) check(res.status === want, `${what} is refused with ${want} (got ${res.status})`);
    const raw = await request(port, `/api/raw?p=${beta.id}&i=7&r=${BETA}&f=trace`);
    check(raw.status === 200 && raw.body === '<script>alert(1)</script>\n' && /^text\/plain/.test(raw.headers['content-type']) &&
      raw.headers['x-content-type-options'] === 'nosniff' && /sandbox/.test(raw.headers['content-security-policy']), 'a raw log is served byte for byte as sandboxed plain text');
    const page = await request(port, '/');
    check(page.status === 200 && /script-src 'self'/.test(page.headers['content-security-policy'] || '') && !page.headers['access-control-allow-origin'], 'the page has a strict content policy and no CORS grant');
    const betaFiles = (await request(port, `/api/run?p=${beta.id}&i=7&r=${BETA}`)).json.files;
    check(betaFiles.length === 1 && betaFiles[0].id === 'trace', 'a junction in place of the task folder cannot expose other files');
  } finally {
    server.close();
    fs.rmSync(tmp, { recursive: true, force: true });
  }
  console.log(`${checks} dashboard checks, ${bad} failed`);
  process.exit(bad ? 1 : 0);
}

main().catch((e) => { console.log(`FAIL ${e.stack || e}`); try { fs.rmSync(tmp, { recursive: true, force: true }); } catch (x) { } process.exit(1); });
