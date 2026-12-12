'use strict';
// The queue dashboard: one read-only local web page for every project's queue on this machine.
//   node server.js [--port 8765] [--shared-state <dir>] [--root <project or .agent-run>]... [--log <file>]
// Binds 127.0.0.1 only and serves its three page files and a read-only JSON API over the queue's
// local state (model.js). It never starts, stops or changes a run, and never contacts GitHub or a
// provider. A second copy exits at once when this one already holds the port. README.md, "Dashboard".

const http = require('http');
const fs = require('fs');
const path = require('path');
const { randomUUID } = require('crypto');
const model = require('./model.js');

const APP = 'afkmode-queue-dashboard';
const DEFAULT_PORT = 8765;

function parseArgs(argv) {
  const opts = { port: DEFAULT_PORT, sharedState: '', roots: [], log: '' };
  if (process.env.AGENT_QUEUE_SHARED_STATE) opts.sharedState = process.env.AGENT_QUEUE_SHARED_STATE;
  else if (process.env.LOCALAPPDATA) opts.sharedState = path.join(process.env.LOCALAPPDATA, 'AgentQueue');
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i], v = argv[i + 1];
    if (a === '--port') { opts.port = Number(v); i++; }
    else if (a === '--shared-state') { opts.sharedState = v || ''; i++; }
    else if (a === '--root') { if (v) opts.roots.push(v); i++; }
    else if (a === '--log') { opts.log = v || ''; i++; }
    else throw new Error(`unknown argument ${a}`);
  }
  if (!Number.isInteger(opts.port) || opts.port < 0 || opts.port > 65535) throw new Error('--port must be 0-65535');
  return opts;
}

const PAGE_FILES = {
  '/': ['index.html', 'text/html; charset=utf-8'],
  '/app.js': ['app.js', 'text/javascript; charset=utf-8'],
  '/app.css': ['app.css', 'text/css; charset=utf-8'],
};

const SECURITY_HEADERS = {
  'Content-Security-Policy': "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  'X-Content-Type-Options': 'nosniff',
  'X-Frame-Options': 'DENY',
  'Referrer-Policy': 'no-referrer',
  'Cross-Origin-Resource-Policy': 'same-origin',
  'Cross-Origin-Opener-Policy': 'same-origin',
  'Cache-Control': 'no-store',
};

function createServer(opts) {
  const started = new Date().toISOString();
  const instance = randomUUID();
  // Read once: an engine update or cleanup of the folder this runs from never mixes page versions.
  const pages = Object.fromEntries(Object.entries(PAGE_FILES).map(([route, [file, type]]) => [route, [fs.readFileSync(path.join(__dirname, file)), type]]));
  let port = opts.port;
  let projectsCache = { at: 0, list: [] };
  const stateCache = new Map();
  const log = (line) => {
    if (!opts.log) return;
    try { fs.appendFileSync(opts.log, `${new Date().toISOString()} ${line}\n`); } catch (e) { /* logging never stops the server */ }
  };

  const projects = () => {
    if (Date.now() - projectsCache.at > 2000) projectsCache = { at: Date.now(), list: model.discoverProjects({ sharedState: opts.sharedState, roots: opts.roots }) };
    return projectsCache.list;
  };

  const send = (res, status, body, type = 'application/json; charset=utf-8', extra = {}) => {
    const data = typeof body === 'string' || Buffer.isBuffer(body) ? body : JSON.stringify(body);
    res.writeHead(status, { ...SECURITY_HEADERS, 'Content-Type': type, 'Content-Length': Buffer.byteLength(data), ...extra });
    res.end(res.req.method === 'HEAD' ? undefined : data);
  };
  const fail = (res, status, message) => send(res, status, { error: message });

  const allowedHosts = () => new Set(['127.0.0.1', 'localhost'].map((name) => port === 80 ? name : `${name}:${port}`));

  function checkRequest(req, url) {
    // Loopback page only: a foreign Host (DNS rebinding) or a cross-origin caller is refused.
    if (!allowedHosts().has(String(req.headers.host || '').toLowerCase())) return [421, 'unexpected Host header'];
    const origin = req.headers.origin;
    if (origin !== undefined && origin !== `http://${req.headers.host}`) return [403, 'cross-origin request refused'];
    const site = req.headers['sec-fetch-site'];
    if (url.pathname !== '/' && site !== undefined && !['same-origin', 'none'].includes(String(site))) return [403, 'cross-site request refused'];
    if (req.method !== 'GET' && req.method !== 'HEAD') return [405, 'read-only: GET only'];
    return null;
  }

  function runParams(url) {
    const project = projects().find((p) => p.id === url.searchParams.get('p'));
    const issue = Number(url.searchParams.get('i'));
    const run = String(url.searchParams.get('r') || '');
    if (!project) return { error: 'unknown project' };
    if (!Number.isSafeInteger(issue) || issue <= 0 || String(issue) !== url.searchParams.get('i') || !model.RUN_ID.test(run)) return { error: 'bad issue or run id' };
    return { project, issue, run };
  }

  function state(days) {
    const cached = stateCache.get(days);
    if (cached && Date.now() - cached.at < 1000) return cached.value;
    const now = Date.now();
    const list = projects();
    const costs = model.readCosts([opts.sharedState, ...list.filter((p) => p.available).map((p) => p.root)].filter(Boolean));
    const value = {
      generated: new Date(now).toISOString(), days,
      sharedState: opts.sharedState ? { path: opts.sharedState, registry: fs.existsSync(path.join(opts.sharedState, 'projects.json')) } : null,
      projects: list.map((p) => {
        try { return model.scanProject(p, { days, now, costs }); }
        catch (e) { return { id: p.id, label: p.label, repository: p.repository, root: p.root, error: `could not read: ${e.message}`, runs: [], waits: [], holds: [] }; }
      }),
      accounts: model.readAccounts(opts.sharedState, now),
    };
    stateCache.set(days, { at: Date.now(), value });
    return value;
  }

  function handle(req, res) {
    let url;
    try { url = new URL(req.url, 'http://127.0.0.1'); } catch (e) { return fail(res, 400, 'bad url'); }
    const refusal = checkRequest(req, url);
    if (refusal) return fail(res, refusal[0], refusal[1]);
    const page = Object.prototype.hasOwnProperty.call(pages, url.pathname) ? pages[url.pathname] : null;
    if (page) return send(res, 200, page[0], page[1]);
    switch (url.pathname) {
      case '/api/health':
        return send(res, 200, { app: APP, version: 1, pid: process.pid, port, started, instance });
      case '/api/state': {
        const days = Number(url.searchParams.get('days') ?? 3);
        if (![0, 1, 3, 7, 30].includes(days)) return fail(res, 400, 'invalid history period');
        return send(res, 200, state(days));
      }
      case '/api/run': {
        const p = runParams(url);
        if (p.error) return fail(res, 400, p.error);
        const listing = model.listRunFiles(p.project, p.issue, p.run);
        if (!listing || listing.files.length === 0) return send(res, 200, { files: [], missing: 'No readable logs found for this run on disk.' });
        return send(res, 200, { files: listing.files.map(({ path: _, ...f }) => f) });
      }
      case '/api/log': {
        const p = runParams(url);
        if (p.error) return fail(res, 400, p.error);
        for (const key of ['from', 'max']) {
          const n = Number(url.searchParams.get(key));
          if (!Number.isSafeInteger(n) || n < 0) return fail(res, 400, 'invalid byte range');
        }
        const file = model.resolveRunFile(p.project, p.issue, p.run, url.searchParams.get('f'));
        if (!file) return fail(res, 404, 'no such file for this run');
        try { return send(res, 200, model.readChunk(file.path, url.searchParams.get('from'), url.searchParams.get('max'), url.searchParams.get('version'))); }
        catch (e) { return fail(res, 503, `could not read the file now: ${e.code || e.message}`); }
      }
      case '/api/raw': {
        const p = runParams(url);
        if (p.error) return fail(res, 400, p.error);
        const file = model.resolveRunFile(p.project, p.issue, p.run, url.searchParams.get('f'));
        if (!file) return fail(res, 404, 'no such file for this run');
        const name = `${p.issue}-${p.run}-${file.id.replace(/^task\//, '').replace(/[^\w.-]+/g, '_')}`;
        const stream = fs.createReadStream(file.path);
        res.on('close', () => stream.destroy());
        stream.on('error', () => { if (!res.headersSent) fail(res, 503, 'could not read the file now'); else res.destroy(); });
        stream.on('open', () => {
          res.writeHead(200, {
            ...SECURITY_HEADERS, 'Content-Security-Policy': 'sandbox', 'Content-Type': 'text/plain; charset=utf-8',
            'Content-Disposition': `${url.searchParams.get('download') === '1' ? 'attachment' : 'inline'}; filename="${name}"`,
          });
          if (req.method === 'HEAD') { stream.destroy(); res.end(); } else stream.pipe(res);
        });
        return undefined;
      }
      default:
        return fail(res, 404, 'not found');
    }
  }

  const server = http.createServer((req, res) => {
    try { handle(req, res); }
    catch (e) { log(`request failed: ${e.stack || e}`); if (!res.headersSent) fail(res, 500, 'internal error'); else res.destroy(); }
  });
  server.on('listening', () => { port = server.address().port; log(`listening on http://127.0.0.1:${port}/ (pid ${process.pid})`); });
  return { server, log, instance, get port() { return port; } };
}

function probe(port) {
  return new Promise((resolve) => {
    const req = http.get({ host: '127.0.0.1', port, path: '/api/health', timeout: 1500, headers: { host: `127.0.0.1:${port}` } }, (res) => {
      let body = '';
      res.on('data', (c) => { if (body.length + c.length > 4096) { req.destroy(); resolve(null); } else body += c; });
      res.on('end', () => { try { resolve(JSON.parse(body)); } catch (e) { resolve(null); } });
    });
    req.on('timeout', () => { req.destroy(); resolve(null); });
    req.on('error', () => resolve(null));
  });
}

function main() {
  let opts;
  try { opts = parseArgs(process.argv.slice(2)); } catch (e) { process.stderr.write(`${e.message}\n`); process.exit(2); }
  if (opts.log) try { fs.mkdirSync(path.dirname(opts.log), { recursive: true }); } catch (e) { /* no log then */ }
  const { server, log, instance } = createServer(opts);
  // The helper can request shutdown only through local filesystem access. No HTTP control
  // endpoint, PID lookup or process termination. A stale request never affects a later server.
  if (opts.sharedState) {
    const stop = path.join(opts.sharedState, 'dashboard', `stop-${instance}`);
    const timer = setInterval(() => {
      if (!fs.existsSync(stop)) return;
      clearInterval(timer);
      try { fs.unlinkSync(stop); } catch { /* instance-specific, harmless if left behind */ }
      log('stopping on local request');
      server.close(() => process.exit(0));
      server.closeAllConnections?.();
    }, 500);
    timer.unref();
  }
  server.on('error', async (e) => {
    if (e.code === 'EADDRINUSE') {
      const other = await probe(opts.port);
      if (other && other.app === APP) { log(`already running (pid ${other.pid}); this copy exits`); process.exit(0); }
      log(`port ${opts.port} is used by another program`);
      process.stderr.write(`Port ${opts.port} on 127.0.0.1 is used by another program.\n`);
      process.exit(3);
    }
    log(`server error: ${e.stack || e}`);
    process.exit(1);
  });
  listen(server, opts.port);
}

// Loopback only, always: the page and its logs are never reachable from another machine.
function listen(server, port, callback) { return server.listen(port, '127.0.0.1', callback); }

if (require.main === module) main();
module.exports = { createServer, listen, parseArgs, APP };
