#!/usr/bin/env node
'use strict';
// Host-owned headless browser broker for one queue run (protocol afkmode.browser/1).
//
// The queue host starts this script from its own engine copy (never from a worker's checkout) with a
// host-only settings file, and stops it when the run ends. A sandboxed worker cannot start Chromium itself
// (docs/browser-broker.md, "Diagnosis"), so it asks this broker through files: it writes one request per
// file into the run's requests folder inside its worktree (browser-client.js does that), and reads the
// answer from the broker's host-only responses folder (or, in worktree delivery, from a copy the broker
// writes back into that worktree; see writeWorktreeFile). The broker:
//   - serves only the project's approved web export folder of that worktree, from a loopback origin on a
//     random port (also the browser's only proxy, which refuses every other destination);
//   - runs the approved browser headless, muted, with a fresh per-run profile, driven over a private
//     DevTools pipe (no debugging port);
//   - accepts a closed set of typed operations (start, status, screenshot, pointer, key, text, touch,
//     resize, wait, close): no script evaluation, no navigation outside the export, no file paths,
//     no command-line options from the worker;
//   - keeps responses, screenshots, the profile and its log in the host-only state folder. Only with
//     worktreeDelivery (runtimes whose sandbox cannot read outside the worktree) does it also write a copy
//     of each response and screenshot into <worktree>/.agent-run/browser, created new, through plain
//     folders only, checked right before each write;
//   - runs the project's export command (settings.export, from the owner's configuration) when asked, on
//     the host, with the same scrubbed environment, and answers with success, duration and a log tail.
// Everything a worker sends (paths, names, numbers, web content, console text) is untrusted.

const fs = require('fs');
const path = require('path');
const http = require('http');
const crypto = require('crypto');
const { spawn, spawnSync } = require('child_process');
const { lower, isInside, assertNoReparse, createWorktreeWriter } = require('./browser-delivery');

const PROTOCOL = 'afkmode.browser/1';
const VERSION = 1;

// ---- Settings ---------------------------------------------------------------------------------

function fail(message) {
  // The log once the state folder is known (a startup diagnostic the host points to), stderr always.
  try { fs.appendFileSync(logPath, `${new Date().toISOString()} startup failed: ${message}\n`); } catch (_) { /* not known yet */ }
  process.stderr.write(`browser-broker: ${message}\n`);
  process.exit(2);
}

const argv = process.argv.slice(2);
const settingsIndex = argv.indexOf('--settings');
if (settingsIndex < 0 || !argv[settingsIndex + 1]) fail('usage: browser-broker.js --settings <host-only settings.json>');
let settings;
try { settings = JSON.parse(fs.readFileSync(argv[settingsIndex + 1], 'utf8')); } catch (e) { fail(`cannot read settings: ${e.message}`); }
const session = process.env.AGENT_QUEUE_BROWSER_SESSION || '';
if (!/^[a-f0-9]{64}$/.test(session)) fail('AGENT_QUEUE_BROWSER_SESSION is missing or malformed');

function requireString(name, pattern) {
  const v = settings[name];
  if (typeof v !== 'string' || !v || (pattern && !pattern.test(v))) fail(`settings.${name} is missing or invalid`);
  return v;
}
function limit(name, def, min, max) {
  const v = settings.limits && settings.limits[name];
  if (v === undefined || v === null) return def;
  if (typeof v !== 'number' || !Number.isFinite(v) || v < min || v > max) fail(`settings.limits.${name} must be ${min}..${max}`);
  return v;
}

const runId = requireString('runId', /^[A-Za-z0-9._-]{1,80}$/);
const worktree = path.resolve(requireString('worktree'));
const exportRoot = path.resolve(requireString('exportRoot'));
const requestsDir = path.resolve(requireString('requestsDir'));
const stateDir = path.resolve(requireString('stateDir'));
const browserPath = path.resolve(requireString('browser'));
const browserSha256 = (settings.browserSha256 || '').toLowerCase();
const hostPid = Number(settings.hostPid) || 0;
// Opt-in: also deliver answers and screenshots into the worktree (the host's copy stays the record).
const worktreeDelivery = settings.worktreeDelivery === true;
// Optional host-side export: { command, args, timeoutMinutes, env }, resolved and checked by the host.
const exportSpec = (() => {
  const e = settings.export;
  if (e === undefined || e === null) return null;
  if (typeof e !== 'object' || typeof e.command !== 'string' || !path.isAbsolute(e.command) || !Array.isArray(e.args) ||
      e.args.some((a) => typeof a !== 'string') || typeof e.timeoutMinutes !== 'number' || !(e.timeoutMinutes >= 1 && e.timeoutMinutes <= 120) ||
      (e.env !== undefined && (typeof e.env !== 'object' || Array.isArray(e.env) || Object.values(e.env).some((v) => typeof v !== 'string')))) {
    fail('settings.export is invalid');
  }
  return { command: path.resolve(e.command), args: e.args.slice(), timeoutMinutes: e.timeoutMinutes, env: Object.assign({}, e.env || {}) };
})();
const LIMITS = {
  idleMinutes: limit('idleMinutes', 15, 1, 240),
  lifetimeMinutes: limit('lifetimeMinutes', 360, 1, 1440),
  startSeconds: limit('startSeconds', 45, 5, 300),
  opSeconds: limit('opSeconds', 20, 2, 120),
  maxScreenshots: limit('maxScreenshots', 400, 1, 5000),
  maxRequests: limit('maxRequests', 5000, 10, 100000),
  maxFileMegabytes: limit('maxFileMegabytes', 512, 1, 4096),
  maxWidth: limit('maxWidth', 3840, 320, 7680),
  maxHeight: limit('maxHeight', 2160, 240, 4320),
};
const REQUEST_MAX_BYTES = 16 * 1024;
const REQUEST_MAX_AGE_MS = 120 * 1000;
const RESPONSE_MAX_BYTES = 256 * 1024;
const SCREENSHOT_MAX_BYTES = 64 * 1024 * 1024;
const responsesDir = path.join(stateDir, 'responses');
const shotsDir = path.join(stateDir, 'screenshots');
const logPath = path.join(stateDir, 'broker.log');
const stopPath = path.join(stateDir, 'stop');
const readyPath = path.join(stateDir, 'ready.json');
const startedAt = Date.now();
// The worker's channel folder (<worktree>/.agent-run/browser): requests, and with worktreeDelivery the
// copies of responses and screenshots.
const channelDir = path.dirname(requestsDir);
const wtResponsesDir = path.join(channelDir, 'responses');
const wtShotsDir = path.join(channelDir, 'screenshots');

function log(line) {
  try { fs.appendFileSync(logPath, `${new Date().toISOString()} ${line}\n`); } catch (_) { /* log is best effort */ }
}

// ---- Paths: canonical, inside their root, no reparse point on the way ----------------------------
// (browser-delivery.js; with worktreeDelivery, also the only writer into the worker's folder)

let worktreeWriter = null; // set at startup with worktreeDelivery
function writeWorktreeFile(dir, name, data, maxBytes) { return worktreeWriter.writeFile(dir, name, data, maxBytes); }

function mkdirPlain(dir) {
  fs.mkdirSync(dir, { recursive: true });
  if (fs.lstatSync(dir).isSymbolicLink()) throw new Error(`${dir} is a link`);
}

// Host-only folders. The state folder is the host's; requests live in the worktree.
try {
  if (!isInside(lower(exportRoot), lower(worktree))) throw new Error('the export folder is outside the worktree');
  if (!isInside(lower(requestsDir), lower(worktree))) throw new Error('the requests folder is outside the worktree');
  if (isInside(lower(stateDir), lower(worktree))) throw new Error('the state folder must be outside the worktree');
  if (isInside(lower(browserPath), lower(worktree))) throw new Error('the browser must be outside the worktree');
  for (const d of [stateDir, responsesDir, shotsDir]) mkdirPlain(d);
  mkdirPlain(requestsDir);
  assertNoReparse(worktree, requestsDir);
  if (worktreeDelivery) {
    worktreeWriter = createWorktreeWriter(worktree, channelDir);
    worktreeWriter.ensureDir(wtResponsesDir);
    worktreeWriter.ensureDir(wtShotsDir);
  }
} catch (e) { fail(e.message); }

// ---- The approved browser ---------------------------------------------------------------------

function verifyBrowser() {
  const st = fs.statSync(browserPath);
  if (!st.isFile()) throw new Error(`the approved browser is not a file: ${browserPath}`);
  if (browserSha256) {
    const digest = crypto.createHash('sha256').update(fs.readFileSync(browserPath)).digest('hex');
    if (digest !== browserSha256) throw new Error(`the browser's SHA-256 ${digest} does not match the pinned ${browserSha256}`);
  }
}

// ---- Loopback origin: the export, and the browser's only proxy ---------------------------------

const MIME = {
  '.html': 'text/html; charset=utf-8', '.htm': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8', '.json': 'application/json',
  '.wasm': 'application/wasm', '.pck': 'application/octet-stream', '.bin': 'application/octet-stream',
  '.data': 'application/octet-stream', '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg',
  '.gif': 'image/gif', '.webp': 'image/webp', '.svg': 'image/svg+xml', '.ico': 'image/x-icon',
  '.ogg': 'audio/ogg', '.mp3': 'audio/mpeg', '.wav': 'audio/wav', '.ttf': 'font/ttf', '.otf': 'font/otf',
  '.woff': 'font/woff', '.woff2': 'font/woff2', '.txt': 'text/plain; charset=utf-8', '.webmanifest': 'application/manifest+json',
};
// The page may load and connect only to its own origin; with the proxy and request interception below,
// this is one of three independent layers.
const CSP = "default-src 'self' data: blob: 'unsafe-inline' 'unsafe-eval' 'wasm-unsafe-eval'; connect-src 'self' data: blob:; " +
  "frame-ancestors 'none'; form-action 'none'; base-uri 'self'; object-src 'none'";
let origin = '';
let originHost = '';
const served = { files: 0, refused: 0, lastRefused: [] };

function refuse(res, code, why, target) {
  served.refused += 1;
  served.lastRefused.push(`${code} ${String(target).slice(0, 160)} (${why})`);
  if (served.lastRefused.length > 20) served.lastRefused.shift();
  res.writeHead(code, { 'Content-Type': 'text/plain; charset=utf-8', 'Cache-Control': 'no-store' });
  res.end(`${code} ${why}\n`);
}

function resolveExportFile(urlPath) {
  // urlPath is already decoded. Only plain names: no drive, stream, parent, hidden or empty segment.
  if (urlPath.length > 512 || /[\x00-\x1f\\:*?"<>|]/.test(urlPath)) throw new Error('invalid path');
  let rel = urlPath.replace(/^\/+/, '');
  if (rel === '' || rel.endsWith('/')) rel += 'index.html';
  const segments = rel.split('/');
  for (const s of segments) {
    if (!s || s === '.' || s === '..' || s.startsWith('.') || s.endsWith('.') || s.endsWith(' ')) throw new Error('invalid path segment');
  }
  const ext = path.extname(rel).toLowerCase();
  if (!MIME[ext]) throw new Error('file type not served');
  const file = path.join(exportRoot, ...segments);
  // From the worktree root down: a junction anywhere above the export (or in it) could reach outside.
  const st = assertNoReparse(worktree, file);
  if (!isInside(lower(fs.realpathSync.native(file)), lower(fs.realpathSync.native(exportRoot)))) throw new Error('outside the export');
  if (!st.isFile()) throw new Error('not a file');
  if (st.size > LIMITS.maxFileMegabytes * 1024 * 1024) throw new Error('file too large');
  return { file, size: st.size, type: MIME[ext] };
}

function handleHttp(req, res) {
  const raw = req.url || '';
  let target;
  try {
    // A proxied request carries an absolute URL; a direct one a path and a Host header. Either way only
    // this exact origin is served (a foreign Host header is how DNS rebinding would show up).
    if (/^[a-z][a-z0-9+.-]*:/i.test(raw)) target = new URL(raw);
    else target = new URL(raw, `http://${req.headers.host || 'invalid.invalid'}`);
  } catch (_) { return refuse(res, 400, 'bad request', raw); }
  if (target.protocol !== 'http:' || target.host !== originHost) return refuse(res, 403, 'destination not allowed', raw);
  if (req.method !== 'GET' && req.method !== 'HEAD') return refuse(res, 405, 'method not allowed', raw);
  let found;
  try { found = resolveExportFile(decodeURIComponent(target.pathname)); } catch (e) { return refuse(res, 404, e.code ? 'not found' : e.message, target.pathname); }
  served.files += 1;
  res.writeHead(200, {
    'Content-Type': found.type, 'Content-Length': found.size, 'Cache-Control': 'no-store',
    'Cross-Origin-Opener-Policy': 'same-origin', 'Cross-Origin-Embedder-Policy': 'require-corp',
    'Cross-Origin-Resource-Policy': 'same-origin', 'X-Content-Type-Options': 'nosniff',
    'Content-Security-Policy': CSP, 'Referrer-Policy': 'no-referrer',
  });
  if (req.method === 'HEAD') return res.end();
  fs.createReadStream(found.file).on('error', () => res.destroy()).pipe(res);
}

const server = http.createServer(handleHttp);
server.maxConnections = 128;
server.headersTimeout = 15000;
server.requestTimeout = 60000;
// HTTPS, WebSocket and any other tunnel through the proxy: refused.
// A tunnel's socket leaves the HTTP server's error handling: the browser resetting it (ECONNRESET) must not
// become an unhandled 'error' that ends the broker.
server.on('connect', (req, socket) => {
  socket.on('error', () => { /* refused anyway */ });
  served.refused += 1;
  served.lastRefused.push(`CONNECT ${String(req.url).slice(0, 160)} (tunnel not allowed)`);
  if (served.lastRefused.length > 20) served.lastRefused.shift();
  socket.end('HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n');
});
server.on('upgrade', (req, socket) => { socket.on('error', () => { /* refused anyway */ }); served.refused += 1; socket.destroy(); });
server.on('clientError', (err, socket) => { socket.destroy(); });

// ---- DevTools over a private pipe --------------------------------------------------------------

class Pipe {
  constructor(writable, readable) {
    this.writable = writable; this.nextId = 1; this.pending = new Map(); this.handlers = new Set(); this.buffer = '';
    this.closed = false;
    readable.on('data', (chunk) => this.onData(chunk));
    readable.on('close', () => this.onClose());
    readable.on('error', () => this.onClose());
    writable.on('error', () => this.onClose());
  }
  onData(chunk) {
    this.buffer += chunk.toString('utf8');
    let end;
    while ((end = this.buffer.indexOf('\0')) >= 0) {
      const text = this.buffer.slice(0, end);
      this.buffer = this.buffer.slice(end + 1);
      let msg;
      try { msg = JSON.parse(text); } catch (_) { continue; }
      if (msg.id && this.pending.has(msg.id)) {
        const p = this.pending.get(msg.id); this.pending.delete(msg.id); clearTimeout(p.timer);
        if (msg.error) p.reject(new Error(`${p.method}: ${msg.error.message}`)); else p.resolve(msg.result || {});
      } else if (msg.method) {
        for (const h of this.handlers) { try { h(msg); } catch (e) { log(`event handler: ${e.message}`); } }
      }
    }
    if (this.buffer.length > 64 * 1024 * 1024) this.buffer = '';
  }
  onClose() {
    if (this.closed) return;
    this.closed = true;
    for (const p of this.pending.values()) { clearTimeout(p.timer); p.reject(new Error('the browser closed its DevTools pipe')); }
    this.pending.clear();
  }
  send(method, params = {}, sessionId, timeoutMs = LIMITS.opSeconds * 1000) {
    if (this.closed) return Promise.reject(new Error('the browser is not running'));
    const id = this.nextId++;
    const msg = { id, method, params };
    if (sessionId) msg.sessionId = sessionId;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => { this.pending.delete(id); reject(new Error(`${method}: timed out`)); }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer, method });
      this.writable.write(JSON.stringify(msg) + '\0');
    });
  }
}

// ---- Browser session ----------------------------------------------------------------------------

let browser = null; // { child, pipe, sessionId, targetId, profile, width, height, touch, console, exit, stderr }
let lastBrowserExit = null;
let screenshots = 0;

function tail(list, n) { return list.slice(Math.max(0, list.length - n)); }
function clip(text, n = 500) { text = String(text); return text.length > n ? text.slice(0, n) + '...' : text; }
function hex(code) { return code === null || code === undefined ? null : '0x' + ((code >>> 0).toString(16).toUpperCase().padStart(8, '0')); }

function browserEnvironment() {
  const env = {};
  for (const [k, v] of Object.entries(process.env)) {
    if (k.toUpperCase() === 'AGENT_QUEUE_BROWSER_SESSION') continue;
    env[k] = v;
  }
  return env;
}

async function launchBrowser(width, height, touch) {
  verifyBrowser();
  const profile = fs.mkdtempSync(path.join(stateDir, 'profile-'));
  const args = [
    '--headless', '--remote-debugging-pipe', `--user-data-dir=${profile}`,
    '--no-first-run', '--no-default-browser-check', '--disable-default-apps', '--disable-extensions',
    '--disable-component-extensions-with-background-pages', '--disable-background-networking', '--disable-sync',
    '--disable-component-update', '--disable-domain-reliability', '--metrics-recording-only', '--no-pings',
    '--mute-audio', '--deny-permission-prompts', '--disable-notifications',
    // Every request leaves through the broker's own origin server, which refuses any other destination;
    // loopback is not bypassed, names never resolve, and WebRTC may not send UDP around the proxy.
    `--proxy-server=http://${originHost}`, '--proxy-bypass-list=<-loopback>',
    '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
    '--force-webrtc-ip-handling-policy=disable_non_proxied_udp', '--webrtc-ip-handling-policy=disable_non_proxied_udp',
    `--window-size=${width},${height}`, 'about:blank',
  ];
  const child = spawn(browserPath, args, {
    cwd: profile, env: browserEnvironment(), windowsHide: true,
    stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe'],
  });
  const session = { child, profile, width, height, touch, console: [], dialogs: [], webgl: null, stderr: [], exit: null, sessionId: '', targetId: '', url: '', title: '', popupsClosed: 0, blocked: 0 };
  child.stderr.on('data', (d) => {
    for (const line of d.toString('utf8').split(/\r?\n/)) if (line.trim()) { session.stderr.push(clip(line, 400)); if (session.stderr.length > 200) session.stderr.shift(); }
  });
  child.on('exit', (code, signal) => {
    session.exit = { code, hex: hex(code), signal, at: new Date().toISOString() };
    log(`browser pid ${child.pid} exited ${hex(code)} ${signal || ''}`);
    if (browser === session) { lastBrowserExit = { ...session.exit, stderr: tail(session.stderr, 20) }; browser = null; removeProfile(session.profile); }
  });
  child.on('error', (e) => { session.exit = { code: null, hex: null, signal: null, error: e.message, at: new Date().toISOString() }; });
  session.pipe = new Pipe(child.stdio[3], child.stdio[4]);
  browser = session;
  log(`browser pid ${child.pid} started: ${browserPath}`);
  try {
    const deadline = LIMITS.startSeconds * 1000;
    await session.pipe.send('Browser.getVersion', {}, undefined, deadline);
    await session.pipe.send('Target.setDiscoverTargets', { discover: true });
    session.pipe.handlers.add((msg) => onBrowserEvent(session, msg));
    const targets = (await session.pipe.send('Target.getTargets')).targetInfos || [];
    const page = targets.find((t) => t.type === 'page');
    if (!page) throw new Error('the browser opened no page');
    session.targetId = page.targetId;
    session.sessionId = (await session.pipe.send('Target.attachToTarget', { targetId: page.targetId, flatten: true })).sessionId;
    const s = session.sessionId;
    // Second layer: every request the page makes is checked against the origin before it leaves.
    await session.pipe.send('Fetch.enable', { patterns: [{ urlPattern: '*' }] }, s);
    await session.pipe.send('Page.enable', {}, s);
    await session.pipe.send('Runtime.enable', {}, s);
    await session.pipe.send('Page.setDownloadBehavior', { behavior: 'deny' }, s).catch(() => {});
    await session.pipe.send('Browser.setDownloadBehavior', { behavior: 'deny' }).catch(() => {});
    await setViewport(session, width, height);
    if (touch) await session.pipe.send('Emulation.setTouchEmulationEnabled', { enabled: true, maxTouchPoints: 5 }, s);
    return session;
  } catch (e) {
    const exit = session.exit || lastBrowserExit;
    await closeBrowser('startup failed');
    const detail = exit ? ` (browser exit ${exit.hex}${exit.signal ? ' ' + exit.signal : ''})` : '';
    const err = new Error(`the browser did not start: ${e.message}${detail}`);
    err.code = 'browser_start_failed';
    err.details = { stderr: tail(session.stderr, 20), exit };
    throw err;
  }
}

function onBrowserEvent(session, msg) {
  const p = msg.params || {};
  if (msg.method === 'Fetch.requestPaused' && msg.sessionId === session.sessionId) {
    let allowed = false;
    try { const u = new URL(p.request.url); allowed = u.protocol === 'http:' && u.host === originHost; } catch (_) { allowed = false; }
    if (allowed) session.pipe.send('Fetch.continueRequest', { requestId: p.requestId }, session.sessionId).catch(() => {});
    else {
      session.blocked += 1;
      served.lastRefused.push(`intercepted ${clip(p.request.url, 160)}`);
      if (served.lastRefused.length > 20) served.lastRefused.shift();
      session.pipe.send('Fetch.failRequest', { requestId: p.requestId, errorReason: 'BlockedByClient' }, session.sessionId).catch(() => {});
    }
  } else if (msg.method === 'Runtime.consoleAPICalled' && msg.sessionId === session.sessionId) {
    const text = (p.args || []).map((a) => (a.value !== undefined ? String(a.value) : a.description || a.type)).join(' ');
    session.console.push({ level: p.type, text: clip(text) });
    if (session.console.length > 200) session.console.shift();
  } else if (msg.method === 'Runtime.exceptionThrown' && msg.sessionId === session.sessionId) {
    const d = p.exceptionDetails || {};
    session.console.push({ level: 'exception', text: clip((d.exception && d.exception.description) || d.text || 'exception') });
    if (session.console.length > 200) session.console.shift();
  } else if (msg.method === 'Page.javascriptDialogOpening' && msg.sessionId === session.sessionId) {
    // An open message box stops the whole page and nobody can see it here: note it for status, then close it.
    // Only "leave this page?" is accepted, so that start can always load the page again.
    session.dialogs.push({ type: clip(p.type, 20), message: clip(p.message), at: new Date().toISOString() });
    if (session.dialogs.length > 20) session.dialogs.shift();
    log(`closing a page message box (${clip(p.type, 20)}): ${clip(p.message, 200)}`);
    session.pipe.send('Page.handleJavaScriptDialog', { accept: p.type === 'beforeunload' }, session.sessionId).catch((e) => log(`message box not closed: ${clip(e.message, 200)}`));
  } else if (msg.method === 'Page.frameNavigated' && msg.sessionId === session.sessionId && p.frame && !p.frame.parentId) {
    session.webgl = null; // another page load: the next probe asks again
  } else if (msg.method === 'Target.targetCreated' && p.targetInfo && p.targetInfo.type === 'page' && p.targetInfo.targetId !== session.targetId) {
    // Pop-ups and new windows are not part of the protocol.
    session.popupsClosed += 1;
    session.pipe.send('Target.closeTarget', { targetId: p.targetInfo.targetId }).catch(() => {});
  } else if (msg.method === 'Target.targetInfoChanged' && p.targetInfo && p.targetInfo.targetId === session.targetId) {
    session.url = p.targetInfo.url; session.title = clip(p.targetInfo.title, 200);
  }
}

async function setViewport(session, width, height) {
  await session.pipe.send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 1, mobile: false }, session.sessionId);
  session.width = width; session.height = height;
}

function removeProfile(profile) {
  if (!profile || !isInside(lower(profile), lower(stateDir))) return;
  // fs.rmSync does not follow links; a profile is the browser's own folder, retried while it lets go.
  for (let i = 0; i < 20; i += 1) {
    try { fs.rmSync(profile, { recursive: true, force: true }); return; } catch (_) { Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 250); }
  }
  log(`could not remove profile ${profile}`);
}

async function closeBrowser(why) {
  const session = browser;
  if (!session) return false;
  browser = null;
  log(`closing the browser: ${why}`);
  try { await session.pipe.send('Browser.close', {}, undefined, 5000); } catch (_) { /* fall through to kill */ }
  const exited = await new Promise((resolve) => {
    if (session.exit) return resolve(true);
    const t = setTimeout(() => resolve(false), 5000);
    session.child.once('exit', () => { clearTimeout(t); resolve(true); });
  });
  if (!exited) {
    // Only the browser this broker started, and its own process tree.
    try { spawn('taskkill.exe', ['/PID', String(session.child.pid), '/T', '/F'], { windowsHide: true, stdio: 'ignore' }); } catch (_) { /* host sweep follows */ }
    await new Promise((r) => setTimeout(r, 1500));
  }
  lastBrowserExit = session.exit ? { ...session.exit, stderr: tail(session.stderr, 5) } : { code: null, hex: null, signal: 'killed', stderr: [] };
  removeProfile(session.profile);
  return true;
}

async function waitForLoad(session, ms) {
  return new Promise((resolve) => {
    const done = (v) => { clearTimeout(t); session.pipe.handlers.delete(h); resolve(v); };
    const h = (msg) => { if (msg.sessionId === session.sessionId && msg.method === 'Page.loadEventFired') done(true); };
    const t = setTimeout(() => done(false), ms);
    session.pipe.handlers.add(h);
  });
}

// A fixed, broker-owned probe in an isolated world: whether this page's browser offers WebGL2, and on
// which renderer. It never runs worker-supplied code and reads nothing of the page's own script state.
// Chrome keeps 16 WebGL contexts per page and then drops the oldest, which is the page's own: the probe runs
// once per page load (session.webgl keeps the answer) and gives its context back.
const WEBGL_PROBE = `(() => { try {
  const c = document.createElement('canvas'); const g = c.getContext('webgl2');
  if (!g) return { webgl2: false };
  const d = g.getExtension('WEBGL_debug_renderer_info');
  const found = { webgl2: true, vendor: String(d ? g.getParameter(d.UNMASKED_VENDOR_WEBGL) : g.getParameter(g.VENDOR)),
    renderer: String(d ? g.getParameter(d.UNMASKED_RENDERER_WEBGL) : g.getParameter(g.RENDERER)) };
  const release = g.getExtension('WEBGL_lose_context'); if (release) release.loseContext();
  return found;
} catch (e) { return { webgl2: false, error: String(e && e.message || e) }; } })()`;

async function probeWebgl(session) {
  if (session.webgl) return session.webgl;
  try {
    const tree = await session.pipe.send('Page.getFrameTree', {}, session.sessionId);
    const world = await session.pipe.send('Page.createIsolatedWorld', { frameId: tree.frameTree.frame.id, worldName: 'afkmode-broker-probe', grantUniveralAccess: false }, session.sessionId);
    const r = await session.pipe.send('Runtime.evaluate', { expression: WEBGL_PROBE, contextId: world.executionContextId, returnByValue: true }, session.sessionId);
    const v = r.result && r.result.value;
    if (!v || typeof v !== 'object') return { webgl2: false, error: 'probe returned nothing' };
    const webgl = { webgl2: !!v.webgl2, vendor: clip(v.vendor || '', 200), renderer: clip(v.renderer || '', 200), error: v.error ? clip(v.error, 200) : undefined };
    if (webgl.webgl2) session.webgl = webgl; // a failed probe is asked again
    return webgl;
  } catch (e) { return { webgl2: false, error: clip(e.message, 200) }; }
}

// ---- Request validation -------------------------------------------------------------------------

class RequestError extends Error { constructor(code, message) { super(message); this.code = code; } }

function only(args, allowed) {
  if (args === undefined || args === null) return {};
  if (typeof args !== 'object' || Array.isArray(args)) throw new RequestError('invalid_arguments', 'args must be an object');
  for (const k of Object.keys(args)) if (!allowed.includes(k)) throw new RequestError('invalid_arguments', `unknown argument: ${clip(k, 40)}`);
  return args;
}
function int(args, name, min, max, def) {
  const v = args[name];
  if (v === undefined) { if (def === undefined) throw new RequestError('invalid_arguments', `${name} is required`); return def; }
  if (typeof v !== 'number' || !Number.isInteger(v) || v < min || v > max) throw new RequestError('invalid_arguments', `${name} must be an integer ${min}..${max}`);
  return v;
}
function choice(args, name, values, def) {
  const v = args[name] === undefined ? def : args[name];
  if (!values.includes(v)) throw new RequestError('invalid_arguments', `${name} must be one of ${values.join(', ')}`);
  return v;
}
function page(args) {
  // A page of the export, relative to it, with an optional plain query: never a URL or a path elsewhere.
  const v = args.page === undefined ? 'index.html' : args.page;
  if (typeof v !== 'string' || v.length > 300) throw new RequestError('invalid_page', 'page must be a short relative path');
  const m = /^([A-Za-z0-9_][A-Za-z0-9_\-./]*)(\?[A-Za-z0-9_\-.=&,:%]*)?$/.exec(v);
  if (!m || m[1].split('/').some((s) => !s || s === '.' || s === '..' || s.startsWith('.'))) {
    throw new RequestError('invalid_page', 'page must be a file of the approved export (relative, no scheme, no ..)');
  }
  try { resolveExportFile(m[1]); } catch (e) { throw new RequestError('invalid_page', `page is not a file of the approved export: ${e.code ? 'not found' : e.message}`); }
  return `${origin}/${m[1]}${m[2] || ''}`;
}
function point(args, session, prefix = '') {
  return { x: int(args, prefix + 'x', 0, session.width - 1), y: int(args, prefix + 'y', 0, session.height - 1) };
}
function shotName(args) {
  const v = args.name;
  if (typeof v !== 'string' || !/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/.test(v)) throw new RequestError('invalid_name', 'name must match [A-Za-z0-9][A-Za-z0-9_-]{0,63} (no extension, no path)');
  return v;
}

const NAMED_KEYS = {
  Enter: [13, 'Enter', '\r'], Escape: [27, 'Escape'], Tab: [9, 'Tab'], Backspace: [8, 'Backspace'], Delete: [46, 'Delete'],
  Space: [32, 'Space', ' '], ArrowUp: [38, 'ArrowUp'], ArrowDown: [40, 'ArrowDown'], ArrowLeft: [37, 'ArrowLeft'], ArrowRight: [39, 'ArrowRight'],
  Home: [36, 'Home'], End: [35, 'End'], PageUp: [33, 'PageUp'], PageDown: [34, 'PageDown'], Shift: [16, 'ShiftLeft'],
  Control: [17, 'ControlLeft'], Alt: [18, 'AltLeft'],
};
for (let i = 1; i <= 12; i += 1) NAMED_KEYS[`F${i}`] = [111 + i, `F${i}`];
function keySpec(args) {
  const k = args.key;
  if (typeof k !== 'string') throw new RequestError('invalid_key', 'key is required');
  if (NAMED_KEYS[k]) { const [vk, code, text] = NAMED_KEYS[k]; return { key: k === 'Space' ? ' ' : k, code, windowsVirtualKeyCode: vk, text }; }
  if (/^[a-zA-Z0-9]$/.test(k)) {
    const upper = k.toUpperCase();
    return { key: k, code: /[0-9]/.test(k) ? `Digit${k}` : `Key${upper}`, windowsVirtualKeyCode: upper.charCodeAt(0), text: k };
  }
  const punct = { '-': [189, 'Minus'], '=': [187, 'Equal'], ',': [188, 'Comma'], '.': [190, 'Period'], '/': [191, 'Slash'], ';': [186, 'Semicolon'], "'": [222, 'Quote'], '[': [219, 'BracketLeft'], ']': [221, 'BracketRight'] };
  if (punct[k]) return { key: k, code: punct[k][1], windowsVirtualKeyCode: punct[k][0], text: k };
  throw new RequestError('invalid_key', 'key must be a letter, digit, common punctuation or a named key (Enter, Escape, Tab, Space, Arrow*, F1-F12, ...)');
}
function modifiers(args) {
  const list = args.modifiers === undefined ? [] : args.modifiers;
  if (!Array.isArray(list) || list.length > 3) throw new RequestError('invalid_arguments', 'modifiers must be a list of Shift, Control, Alt');
  let bits = 0;
  for (const m of list) {
    const bit = { Alt: 1, Control: 2, Shift: 8 }[m];
    if (!bit) throw new RequestError('invalid_arguments', 'modifiers must be Shift, Control or Alt');
    bits |= bit;
  }
  return bits;
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function requireBrowser() {
  if (!browser) throw new RequestError('not_started', `the browser is not running${lastBrowserExit ? ` (last exit ${lastBrowserExit.hex || lastBrowserExit.signal})` : ''}; send start first`);
  return browser;
}

// ---- Operations ---------------------------------------------------------------------------------

const OPS = {
  async start(args) {
    only(args, ['page', 'width', 'height', 'touch']);
    const width = int(args, 'width', 320, LIMITS.maxWidth, 1280);
    const height = int(args, 'height', 240, LIMITS.maxHeight, 720);
    if (args.touch !== undefined && typeof args.touch !== 'boolean') throw new RequestError('invalid_arguments', 'touch must be true or false');
    const touch = !!args.touch;
    const url = page(args);
    if (browser && browser.touch !== touch) await closeBrowser('touch emulation changed');
    const session = browser || await launchBrowser(width, height, touch);
    if (session.width !== width || session.height !== height) await setViewport(session, width, height);
    session.console.length = 0;
    session.dialogs.length = 0;
    const loaded = waitForLoad(session, LIMITS.startSeconds * 1000);
    const nav = await session.pipe.send('Page.navigate', { url }, session.sessionId);
    if (nav.errorText) throw new RequestError('navigation_failed', `navigation failed: ${nav.errorText}`);
    const load = await loaded;
    session.url = url;
    const webgl = await probeWebgl(session);
    return { helper: 'ready', browser_pid: session.child.pid, url, load_event: load, width, height, touch, webgl };
  },
  async status(args) {
    only(args, []);
    const b = browser;
    const out = {
      protocol: PROTOCOL, helper: 'ready', run: runId, origin, browser: b ? 'running' : 'closed',
      uptime_seconds: Math.round((Date.now() - startedAt) / 1000), screenshots, requests: seen.size,
      served_files: served.files, refused: served.refused, recent_refusals: tail(served.lastRefused, 10),
      limits: LIMITS, last_browser_exit: lastBrowserExit,
    };
    if (b) {
      let info = {};
      try { info = (await b.pipe.send('Target.getTargetInfo', { targetId: b.targetId })).targetInfo || {}; } catch (_) { /* reported as unknown */ }
      Object.assign(out, {
        browser_pid: b.child.pid, url: info.url || b.url, title: clip(info.title || '', 200), width: b.width, height: b.height,
        touch: b.touch, blocked_requests: b.blocked, popups_closed: b.popupsClosed, console: tail(b.console, 30),
        dialogs: tail(b.dialogs, 10),
        webgl: await probeWebgl(b),
      });
    }
    return out;
  },
  async screenshot(args) {
    only(args, ['name']);
    const name = shotName(args);
    const b = requireBrowser();
    if (screenshots >= LIMITS.maxScreenshots) throw new RequestError('limit_reached', `at most ${LIMITS.maxScreenshots} screenshots per run`);
    const shot = await b.pipe.send('Page.captureScreenshot', { format: 'png', captureBeyondViewport: false }, b.sessionId);
    const bytes = Buffer.from(shot.data || '', 'base64');
    if (bytes.length < 8 || bytes.length > SCREENSHOT_MAX_BYTES) throw new RequestError('screenshot_failed', 'the browser returned no usable image');
    const file = path.join(shotsDir, `${name}.png`);
    const tmp = path.join(shotsDir, `.${name}.${process.pid}.${Date.now()}.tmp`);
    fs.writeFileSync(tmp, bytes, { flag: 'wx' });
    fs.renameSync(tmp, file);
    screenshots += 1;
    const result = { path: file, bytes: bytes.length, width: b.width, height: b.height, sha256: crypto.createHash('sha256').update(bytes).digest('hex') };
    if (worktreeDelivery) {
      // The worker's readable copy. Created new only, so a repeated name gets a numbered file.
      let copy = '';
      try {
        let n = 1;
        let target = `${name}.png`;
        for (;;) {
          try { fs.lstatSync(path.join(wtShotsDir, target)); } catch (e) { if (e.code === 'ENOENT') break; throw e; }
          n += 1;
          if (n > LIMITS.maxScreenshots + 1) throw new Error('no free file name');
          target = `${name}-${n}.png`;
        }
        copy = writeWorktreeFile(wtShotsDir, target, bytes, SCREENSHOT_MAX_BYTES);
      } catch (e) {
        log(`screenshot ${name}: worktree copy refused: ${e.code || ''} ${clip(e.message, 200)}`);
        throw new RequestError('screenshot_failed', `the screenshot was taken but could not be delivered into .agent-run/browser/screenshots (${clip(e.message, 200)})`);
      }
      result.host_path = file;
      result.path = copy;
    }
    return result;
  },
  async pointer(args) {
    only(args, ['action', 'x', 'y', 'to_x', 'to_y', 'button', 'steps', 'delta_x', 'delta_y', 'modifiers']);
    const b = requireBrowser();
    const action = choice(args, 'action', ['click', 'double_click', 'down', 'up', 'move', 'drag', 'wheel'], 'click');
    const button = choice(args, 'button', ['left', 'right', 'middle'], 'left');
    const mods = modifiers(args);
    const p = point(args, b);
    const mouse = (type, x, y, extra = {}) => b.pipe.send('Input.dispatchMouseEvent', { type, x, y, modifiers: mods, ...extra }, b.sessionId);
    if (action === 'move') await mouse('mouseMoved', p.x, p.y);
    else if (action === 'down') await mouse('mousePressed', p.x, p.y, { button, clickCount: 1 });
    else if (action === 'up') await mouse('mouseReleased', p.x, p.y, { button, clickCount: 1 });
    else if (action === 'click' || action === 'double_click') {
      const clicks = action === 'click' ? 1 : 2;
      await mouse('mouseMoved', p.x, p.y);
      for (let c = 1; c <= clicks; c += 1) { await mouse('mousePressed', p.x, p.y, { button, clickCount: c }); await mouse('mouseReleased', p.x, p.y, { button, clickCount: c }); }
    } else if (action === 'wheel') {
      await mouse('mouseWheel', p.x, p.y, { deltaX: int(args, 'delta_x', -5000, 5000, 0), deltaY: int(args, 'delta_y', -5000, 5000, 0) });
    } else {
      const to = point(args, b, 'to_');
      const steps = int(args, 'steps', 1, 60, 10);
      await mouse('mouseMoved', p.x, p.y);
      await mouse('mousePressed', p.x, p.y, { button, clickCount: 1 });
      for (let i = 1; i <= steps; i += 1) {
        await mouse('mouseMoved', Math.round(p.x + ((to.x - p.x) * i) / steps), Math.round(p.y + ((to.y - p.y) * i) / steps), { button, buttons: 1 });
        await sleep(16);
      }
      await mouse('mouseReleased', to.x, to.y, { button, clickCount: 1 });
    }
    return { action, x: p.x, y: p.y };
  },
  async key(args) {
    only(args, ['action', 'key', 'modifiers', 'hold_ms']);
    const b = requireBrowser();
    const action = choice(args, 'action', ['press', 'down', 'up'], 'press');
    const spec = keySpec(args);
    const mods = modifiers(args);
    const holdMs = int(args, 'hold_ms', 0, 5000, 0);
    const down = { type: spec.text && !mods ? 'keyDown' : 'rawKeyDown', key: spec.key, code: spec.code, windowsVirtualKeyCode: spec.windowsVirtualKeyCode, modifiers: mods };
    if (spec.text && !mods) down.text = spec.text;
    const up = { type: 'keyUp', key: spec.key, code: spec.code, windowsVirtualKeyCode: spec.windowsVirtualKeyCode, modifiers: mods };
    if (action !== 'up') await b.pipe.send('Input.dispatchKeyEvent', down, b.sessionId);
    if (action === 'press' && holdMs) await sleep(holdMs);
    if (action !== 'down') await b.pipe.send('Input.dispatchKeyEvent', up, b.sessionId);
    return { action, key: args.key };
  },
  async text(args) {
    only(args, ['text']);
    const b = requireBrowser();
    if (typeof args.text !== 'string' || args.text.length < 1 || args.text.length > 256 || /[\x00-\x08\x0b-\x1f]/.test(args.text)) {
      throw new RequestError('invalid_arguments', 'text must be 1..256 printable characters');
    }
    await b.pipe.send('Input.insertText', { text: args.text }, b.sessionId);
    return { characters: args.text.length };
  },
  async touch(args) {
    only(args, ['action', 'x', 'y', 'to_x', 'to_y', 'steps']);
    const b = requireBrowser();
    if (!b.touch) throw new RequestError('touch_disabled', 'start the page with touch: true to send touch input');
    const action = choice(args, 'action', ['tap', 'start', 'move', 'end', 'swipe'], 'tap');
    const p = point(args, b);
    const touch = (type, pts) => b.pipe.send('Input.dispatchTouchEvent', { type, touchPoints: pts }, b.sessionId);
    const at = (x, y) => [{ x, y, id: 1, radiusX: 1, radiusY: 1, force: 1 }];
    if (action === 'start') await touch('touchStart', at(p.x, p.y));
    else if (action === 'move') await touch('touchMove', at(p.x, p.y));
    else if (action === 'end') await touch('touchEnd', []);
    else if (action === 'tap') { await touch('touchStart', at(p.x, p.y)); await sleep(50); await touch('touchEnd', []); }
    else {
      const to = point(args, b, 'to_');
      const steps = int(args, 'steps', 1, 60, 10);
      await touch('touchStart', at(p.x, p.y));
      for (let i = 1; i <= steps; i += 1) { await sleep(16); await touch('touchMove', at(Math.round(p.x + ((to.x - p.x) * i) / steps), Math.round(p.y + ((to.y - p.y) * i) / steps))); }
      await touch('touchEnd', []);
    }
    return { action, x: p.x, y: p.y };
  },
  async resize(args) {
    only(args, ['width', 'height']);
    const b = requireBrowser();
    const width = int(args, 'width', 320, LIMITS.maxWidth);
    const height = int(args, 'height', 240, LIMITS.maxHeight);
    await setViewport(b, width, height);
    return { width, height };
  },
  async wait(args) {
    only(args, ['ms']);
    const ms = int(args, 'ms', 0, 10000);
    await sleep(ms);
    return { waited_ms: ms };
  },
  async export(args) {
    only(args, []);
    if (!exportSpec) throw new RequestError('not_configured', 'this project has no host-side export (queue.BrowserBroker.ExportCommand); build the export yourself');
    return runExport();
  },
  async close(args) {
    only(args, []);
    const closed = await closeBrowser('closed by request');
    return { closed, browser: 'closed' };
  },
};

// ---- Request channel ------------------------------------------------------------------------------

const seen = new Set();
const REQUEST_FILE = /^[A-Za-z0-9_-]{1,64}\.json$/;

function writeResponse(id, body) {
  const file = path.join(responsesDir, `${id}.json`);
  const tmp = path.join(responsesDir, `.${id}.${process.pid}.tmp`);
  const text = JSON.stringify({ protocol: PROTOCOL, id, ...body }, null, 1);
  fs.writeFileSync(tmp, text, { flag: 'w' });
  fs.renameSync(tmp, file);
  if (!worktreeDelivery) return;
  // The host copy above is the record; this one is for a worker that cannot read the state folder.
  try { writeWorktreeFile(wtResponsesDir, `${id}.json`, Buffer.from(text, 'utf8'), RESPONSE_MAX_BYTES); } catch (e) {
    log(`${id} worktree delivery refused: ${e.code || ''} ${clip(e.message, 200)}`);
  }
}

// ---- Host-side export ---------------------------------------------------------------------------------
// The owner's configured command, resolved and checked by the host (Get-QueueBrowserBrokerSettings), run in
// the worktree from here, outside the worker's sandbox: the broker's scrubbed environment (no session token)
// plus the project's gate environment, a time limit, and its whole tree stopped on timeout or shutdown.

let exportChild = null;
function stopTree(pid) {
  if (!pid) return;
  const taskkill = path.join(process.env.SystemRoot || 'C:\\Windows', 'System32', 'taskkill.exe');
  try { spawnSync(taskkill, ['/PID', String(pid), '/T', '/F'], { windowsHide: true, stdio: 'ignore', timeout: 15000 }); } catch (_) { /* the marker sweep follows */ }
}
function logTail(file, lines) {
  try {
    const fd = fs.openSync(file, 'r');
    try {
      const size = fs.fstatSync(fd).size;
      const n = Math.min(size, 64 * 1024);
      const buf = Buffer.alloc(n);
      fs.readSync(fd, buf, 0, n, size - n);
      return tail(buf.toString('utf8').split(/\r?\n/).filter((l) => l.trim()), lines).map((l) => clip(l, 300));
    } finally { fs.closeSync(fd); }
  } catch (_) { return []; }
}
function runExport() {
  return new Promise((resolve, reject) => {
    const logFile = path.join(stateDir, 'export.log');
    const out = fs.openSync(logFile, 'w');
    const env = browserEnvironment();
    Object.assign(env, exportSpec.env, { AGENT_QUEUE_AGENT: '1' });
    const began = Date.now();
    let timedOut = false;
    let done = false;
    let timer = null;
    const finish = (code, startError) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      exportChild = null;
      try { fs.closeSync(out); } catch (_) { /* closed */ }
      const seconds = Math.round((Date.now() - began) / 100) / 10;
      const lines = logTail(logFile, 20);
      log(`export ${startError ? 'did not start' : timedOut ? 'timed out' : `exited ${code}`} after ${seconds} s`);
      if (!startError && !timedOut && code === 0) { resolve({ exported: true, seconds, exit_code: 0, log_tail: lines }); return; }
      const why = startError ? `the export command did not start (${clip(startError.message, 200)})`
        : timedOut ? `the export did not finish within ${exportSpec.timeoutMinutes} min and was stopped` : `the export exited with code ${code}`;
      const err = new RequestError('export_failed', why);
      err.details = { seconds, exit_code: code === undefined ? null : code, timed_out: timedOut, log_tail: lines };
      reject(err);
    };
    let child;
    try {
      // Exporters such as Godot refuse a missing target folder, and a fresh worktree has none. One level at a
      // time, refusing a link before going through it, so a planted junction cannot place a folder outside.
      let cursor = worktree;
      for (const part of path.relative(worktree, exportRoot).split(path.sep).filter(Boolean)) {
        cursor = path.join(cursor, part);
        if (!fs.existsSync(cursor)) fs.mkdirSync(cursor);
        if (fs.lstatSync(cursor).isSymbolicLink()) throw new Error('a link or junction is not allowed on the export path');
      }
      assertNoReparse(worktree, exportRoot);
      child = spawn(exportSpec.command, exportSpec.args, { cwd: worktree, env, stdio: ['ignore', out, out], windowsHide: true });
    } catch (e) { finish(null, e); return; }
    exportChild = child;
    timer = setTimeout(() => { timedOut = true; stopTree(child.pid); }, exportSpec.timeoutMinutes * 60000);
    child.on('error', (e) => finish(null, e));
    child.on('exit', (code) => finish(code, null));
  });
}

function readRequest(name) {
  const id = name.slice(0, -5);
  const file = path.join(requestsDir, name);
  const st = fs.lstatSync(file);
  if (st.isSymbolicLink() || !st.isFile()) throw new RequestError('invalid_request', 'a request must be a plain file');
  if (st.size > REQUEST_MAX_BYTES) throw new RequestError('invalid_request', `a request is at most ${REQUEST_MAX_BYTES} bytes`);
  // Read through one handle that is still the plain file just checked inside the requests folder: a link
  // swapped in after the check would make the broker read a host file with its own rights.
  let text;
  const fd = fs.openSync(file, 'r');
  try {
    const opened = fs.fstatSync(fd);
    if (!opened.isFile() || (st.ino && opened.ino !== st.ino) || opened.size > REQUEST_MAX_BYTES ||
        !isInside(lower(fs.realpathSync.native(file)), lower(fs.realpathSync.native(requestsDir)))) {
      throw new RequestError('invalid_request', 'a request must be a plain file');
    }
    const buf = Buffer.alloc(REQUEST_MAX_BYTES + 1);
    const n = fs.readSync(fd, buf, 0, buf.length, 0);
    if (n > REQUEST_MAX_BYTES) throw new RequestError('invalid_request', `a request is at most ${REQUEST_MAX_BYTES} bytes`);
    text = buf.subarray(0, n).toString('utf8');
  } finally { fs.closeSync(fd); }
  let req;
  try { req = JSON.parse(text); } catch (_) { throw new RequestError('invalid_request', 'a request must be JSON'); }
  if (!req || typeof req !== 'object' || Array.isArray(req)) throw new RequestError('invalid_request', 'a request must be a JSON object');
  // The run and its session bind a request to this broker, and are checked before anything that would echo
  // the request's own content: a refusal never quotes a file the worker could not have written itself.
  if (req.protocol !== PROTOCOL) throw new RequestError('unsupported_protocol', `protocol must be ${PROTOCOL}`);
  if (req.run !== runId) throw new RequestError('wrong_run', 'this request is for another run');
  const given = Buffer.from(String(req.session || ''), 'utf8');
  const expected = Buffer.from(session, 'utf8');
  if (given.length !== expected.length || !crypto.timingSafeEqual(given, expected)) throw new RequestError('unauthorized', 'wrong or missing session');
  for (const k of Object.keys(req)) if (!['protocol', 'id', 'run', 'session', 'issued', 'op', 'args'].includes(k)) throw new RequestError('invalid_request', `unknown field: ${clip(k, 40)}`);
  if (req.id !== id) throw new RequestError('invalid_request', 'id must equal the file name');
  if (typeof req.issued !== 'number' || req.issued < startedAt - 1000 || Date.now() - req.issued > REQUEST_MAX_AGE_MS || req.issued > Date.now() + 60000) {
    throw new RequestError('stale_request', 'the request is older than this broker or than two minutes');
  }
  if (!Object.prototype.hasOwnProperty.call(OPS, req.op)) throw new RequestError('unknown_operation', `unknown operation: ${clip(String(req.op), 40)}`);
  return req;
}

let busy = false;
let lastChannelProblem = '';
let lastActivity = Date.now();
let stopping = false;

async function pollOnce() {
  if (busy || stopping) return;
  busy = true;
  try {
    // The requests folder is the worker's: it must stay a plain folder of this worktree.
    try { assertNoReparse(worktree, requestsDir); } catch (e) {
      const why = `requests folder refused: ${e.code === 'ENOENT' ? 'it is missing' : e.message}`;
      if (why !== lastChannelProblem) log(why);
      lastChannelProblem = why;
      return;
    }
    if (lastChannelProblem) { log('requests folder usable again'); lastChannelProblem = ''; }
    const names = fs.readdirSync(requestsDir).filter((n) => REQUEST_FILE.test(n) && !seen.has(n.slice(0, -5))).sort();
    for (const name of names) {
      const id = name.slice(0, -5);
      seen.add(id);
      lastActivity = Date.now();
      let op = '';
      try {
        if (seen.size > LIMITS.maxRequests) throw new RequestError('limit_reached', `at most ${LIMITS.maxRequests} requests per run`);
        const req = readRequest(name);
        op = req.op;
        const result = await OPS[op](req.args === undefined ? {} : req.args);
        writeResponse(id, { ok: true, op, result });
        log(`${id} ${op} ok`);
        lastActivity = Date.now();
      } catch (e) {
        const code = e.code || 'failed';
        writeResponse(id, { ok: false, op, error: { code, message: clip(e.message, 800), details: e.details } });
        log(`${id} ${op || '?'} refused: ${code} ${clip(e.message, 200)}`);
      }
      if (stopping) break;
    }
  } catch (e) { log(`poll: ${e.message}`); } finally { busy = false; }
}

function hostAlive() {
  if (!hostPid) return true;
  try { process.kill(hostPid, 0); return true; } catch (e) { return e.code === 'EPERM'; }
}

async function shutdown(why) {
  if (stopping) return;
  stopping = true;
  log(`stopping: ${why}`);
  clearInterval(pollTimer); clearInterval(watchTimer);
  if (exportChild) stopTree(exportChild.pid);
  await closeBrowser(why);
  try { server.close(); } catch (_) { /* exiting */ }
  // The requests folder is the worker's scratch for this run: its files go, links are removed, never followed.
  try { fs.rmSync(requestsDir, { recursive: true, force: true }); } catch (_) { /* host cleanup */ }
  try { fs.writeFileSync(path.join(stateDir, 'stopped.json'), JSON.stringify({ at: new Date().toISOString(), why })); } catch (_) { /* best effort */ }
  setTimeout(() => process.exit(0), 100);
}

let pollTimer;
let watchTimer;
server.listen(0, '127.0.0.1', () => {
  const port = server.address().port;
  originHost = `127.0.0.1:${port}`;
  origin = `http://${originHost}`;
  try { verifyBrowser(); } catch (e) { fail(e.message); }
  fs.writeFileSync(readyPath, JSON.stringify({ protocol: PROTOCOL, version: VERSION, pid: process.pid, run: runId, origin, requests: requestsDir, responses: responsesDir, screenshots: shotsDir,
    delivery: worktreeDelivery ? 'worktree' : 'host', worktree_responses: worktreeDelivery ? wtResponsesDir : null, worktree_screenshots: worktreeDelivery ? wtShotsDir : null,
    export: !!exportSpec, at: new Date().toISOString() }));
  log(`ready: ${origin} pid ${process.pid} run ${runId}`);
  pollTimer = setInterval(() => { pollOnce(); }, 100);
  watchTimer = setInterval(() => {
    if (fs.existsSync(stopPath)) return shutdown('the host asked to stop');
    if (!hostAlive()) return shutdown('the queue host is gone');
    if (Date.now() - startedAt > LIMITS.lifetimeMinutes * 60000) return shutdown('lifetime limit reached');
    if (browser && Date.now() - lastActivity > LIMITS.idleMinutes * 60000) { closeBrowser('idle limit reached'); }
    return undefined;
  }, 1000);
});
server.on('error', (e) => fail(`cannot listen on loopback: ${e.message}`));
process.on('SIGINT', () => shutdown('interrupted'));
process.on('SIGTERM', () => shutdown('terminated'));
