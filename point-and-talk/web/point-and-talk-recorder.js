/*!
 * Point and Talk web recorder: narrated playtests of a browser game, with nothing to install for the tester.
 * Part of afkmode (https://github.com/Swah/afkmode), Apache License 2.0. No dependencies.
 *
 * Records only the canvas you hand it (never the page, the browser or the desktop), the microphone after an
 * explicit start, the pointer, optional consented game inputs and the game events you send. The result is a session
 * bundle that `afkmode talk import-bundle` turns into an ordinary Point and Talk session on the developer's
 * machine, where it is transcribed locally. Nothing here transcribes, uploads or contacts any server by itself:
 * uploads go through the `putFile` hook you supply. See README.md next to this file for the full API.
 */

export const RECORDER_VERSION = "1.1.0";
export const BUNDLE_FORMAT = "afkmode-talk-bundle";
export const BUNDLE_VERSION = 1;

const DB_NAME = "afkmode-point-and-talk";
const DEFAULTS = {
  video: { maxWidth: 1280, maxHeight: 720, fps: 15, bitsPerSecond: 1500000, drawPointer: false },
  audio: { required: true, bitsPerSecond: 64000,
           constraints: { echoCancellation: true, noiseSuppression: true, autoGainControl: true } },
  chunkMs: 5000,
  storage: "indexeddb",            // "indexeddb" (survives a reload or crash), "memory", or a store object
  keepAfterUpload: false,          // false: delete the browser's copy once every file was sent
  failOnBlankCanvas: false,        // true: start() refuses when the canvas reads back empty
  pointerHz: 30,                   // pointer moves are thinned to this rate; button changes are always kept
  logInput: false,                 // also needs consent.input === true and focus on the game canvas
  logKeys: "game",                 // "game", "all", or "off"
  frameSource: "auto",             // "auto": copy the canvas every animation frame; "manual": call captureFrame()
  mimeTypes: [
    "video/webm;codecs=vp8,opus", "video/webm;codecs=vp9,opus", "video/webm;codecs=h264,opus", "video/webm",
    "video/mp4;codecs=avc1.42E01F,mp4a.40.2", "video/mp4",
  ],
  // 0.5 + 1 + 2 s between the 4 attempts of one file; after a file fails them all, live uploads pause and are
  // tried again (every part not sent yet) with the first chunk recorded resumeAfterMs later.
  upload: { retries: 3, backoffMs: 500, resumeAfterMs: 30000 },
};

const INPUT_HEADER = "t,device,control,state\n";
const LINE_TRACKS = ["pointer", "events", "input"];
const PAD_BUTTONS = [
  "A", "B", "X", "Y", "LeftShoulder", "RightShoulder", "LeftTrigger", "RightTrigger", "Back", "Start",
  "LeftThumb", "RightThumb", "DPadUp", "DPadDown", "DPadLeft", "DPadRight", "Guide",
];
const STICK_DIRECTIONS = ["right", "up-right", "up", "up-left", "left", "down-left", "down", "down-right"];
const GAME_KEY_CODES = /^(Arrow(Up|Down|Left|Right)|Key[WASD]|(Digit|Numpad)[0-9]|F([1-9]|1[0-9]|2[0-4])|Space|Enter|Escape|Tab|(Shift|Control|Alt)(Left|Right))$/;
const EXTRA_KEY_CODES = /^(Key[A-Z]|Backspace|CapsLock|Insert|Delete|Home|End|PageUp|PageDown|PrintScreen|ScrollLock|Pause|Meta(Left|Right)|ContextMenu|NumLock|Numpad([0-9]|Add|Subtract|Multiply|Divide|Decimal|Enter)|Semicolon|Equal|Comma|Minus|Period|Slash|Backquote|BracketLeft|Backslash|BracketRight|Quote|IntlBackslash)$/;

function inputKey(code, policy) {
  if (policy === "off" || (!GAME_KEY_CODES.test(code) && !(policy === "all" && EXTRA_KEY_CODES.test(code)))) {
    return null;
  }
  if (code.startsWith("Key")) return policy === "game" ? "key" : code.slice(3);
  if (code.startsWith("Arrow") || code.startsWith("Digit")) return code.slice(5);
  if (code.startsWith("Control")) return "Ctrl";
  if (code === "NumpadEnter") return "Enter";
  if (code === "ContextMenu") return "Menu";
  return code.replace(/^(Shift|Alt|Meta)(Left|Right)$/, "$1");
}

/** Machine-readable error codes on RecorderError.code. */
export const ERRORS = {
  UNSUPPORTED: "unsupported",              // no MediaRecorder, captureStream, getUserMedia or usable codec
  INSECURE_CONTEXT: "insecure-context",    // the page is not https (or localhost): the microphone is refused
  NO_CONSENT: "no-consent",                // start() without consent: { accepted: true }
  MIC_DENIED: "microphone-denied",         // the tester or the browser refused the microphone
  MIC_UNAVAILABLE: "microphone-unavailable",
  MIC_LOST: "microphone-lost",             // the microphone stopped mid-session (unplugged, revoked): auto-paused
  CANVAS_TAINTED: "canvas-tainted",        // the canvas drew cross-origin images without CORS: cannot be captured
  CANVAS_BLANK: "canvas-blank",            // the canvas reads back empty (see README: WebGL preserveDrawingBuffer)
  RECORDING_FAILED: "recording-failed",    // MediaRecorder reported an error; what was recorded is kept
  STORAGE_FAILED: "storage-failed",        // a chunk could not be stored (quota, private mode)
  UPLOAD_FAILED: "upload-failed",          // putFile kept failing after its retries; retry with uploadPending()
  BAD_STATE: "bad-state",
  TOO_LARGE: "too-large",                  // the zip export is limited to 4 GiB: upload the parts instead
};

export class RecorderError extends Error {
  constructor(code, message, cause) {
    super(message);
    this.name = "RecorderError";
    this.code = code;
    if (cause) this.cause = cause;
  }
}

const nowUnix = () => (performance.timeOrigin + performance.now()) / 1000;
const round = (v, d = 3) => Math.round(v * 10 ** d) / 10 ** d;
const pad = (n, w) => String(n).padStart(w, "0");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function merge(base, extra) {
  const out = { ...base };
  for (const [k, v] of Object.entries(extra || {})) {
    out[k] = v && typeof v === "object" && !Array.isArray(v) && base[k] && typeof base[k] === "object"
      && !Array.isArray(base[k]) && !(v instanceof HTMLElement) ? merge(base[k], v) : v;
  }
  return out;
}

function uuid() {
  if (crypto.randomUUID) return crypto.randomUUID();
  const b = crypto.getRandomValues(new Uint8Array(16));
  b[6] = (b[6] & 0x0f) | 0x40; b[8] = (b[8] & 0x3f) | 0x80;
  const h = [...b].map((x) => x.toString(16).padStart(2, "0")).join("");
  return `${h.slice(0, 8)}-${h.slice(8, 12)}-${h.slice(12, 16)}-${h.slice(16, 20)}-${h.slice(20)}`;
}

// --- CRC-32 and SHA-256 (zip export and integrity) -----------------------------------------------------------

const CRC_TABLE = (() => {
  const t = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    t[n] = c >>> 0;
  }
  return t;
})();

function crc32(bytes) {
  let c = 0xffffffff;
  for (let i = 0; i < bytes.length; i++) c = CRC_TABLE[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
  return (c ^ 0xffffffff) >>> 0;
}

async function digest(blob) {
  const bytes = new Uint8Array(await blob.arrayBuffer());
  const hash = await crypto.subtle.digest("SHA-256", bytes);
  return { sha256: [...new Uint8Array(hash)].map((x) => x.toString(16).padStart(2, "0")).join(""),
           crc32: crc32(bytes), bytes: bytes.length };
}

// --- support detection ---------------------------------------------------------------------------------------

/** What this browser can do. `ok` is false with a human-readable `reason` when recording cannot work. */
export function checkSupport(mimeTypes = DEFAULTS.mimeTypes) {
  const out = { ok: false, reason: null, mimeType: null, secureContext: !!window.isSecureContext };
  if (!window.isSecureContext) {
    out.code = ERRORS.INSECURE_CONTEXT;
    out.reason = "This page is not served over https (or localhost), so the browser refuses the microphone.";
    return out;
  }
  if (typeof MediaRecorder === "undefined") {
    out.code = ERRORS.UNSUPPORTED;
    out.reason = "This browser cannot record (no MediaRecorder). Use a current Chrome, Edge or Firefox.";
    return out;
  }
  if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) {
    out.code = ERRORS.UNSUPPORTED;
    out.reason = "This browser gives no microphone access (no getUserMedia).";
    return out;
  }
  if (typeof HTMLCanvasElement === "undefined" || !HTMLCanvasElement.prototype.captureStream) {
    out.code = ERRORS.UNSUPPORTED;
    out.reason = "This browser cannot capture a canvas (no canvas.captureStream).";
    return out;
  }
  out.mimeType = mimeTypes.find((m) => MediaRecorder.isTypeSupported(m)) || null;
  if (!out.mimeType) {
    out.code = ERRORS.UNSUPPORTED;
    out.reason = "This browser supports none of the recording formats (WebM VP8/VP9/H.264 or MP4 H.264).";
    return out;
  }
  out.ok = true;
  return out;
}

// --- chunk stores ---------------------------------------------------------------------------------------------

/** Parts kept in memory: lost on reload, but no storage permission needed. */
export class MemoryStore {
  constructor() { this.sessions = new Map(); this.parts = new Map(); }
  async putSession(rec) { this.sessions.set(rec.id, structuredClone(rec)); }
  async getSession(id) { const r = this.sessions.get(id); return r ? structuredClone(r) : null; }
  async listSessions() { return [...this.sessions.values()].map((r) => structuredClone(r)); }
  async putPart(id, path, blob) { this.parts.set(`${id}\n${path}`, blob); }
  async getPart(id, path) { return this.parts.get(`${id}\n${path}`) || null; }
  async deleteSession(id) {
    this.sessions.delete(id);
    for (const k of [...this.parts.keys()]) if (k.startsWith(`${id}\n`)) this.parts.delete(k);
  }
}

/** Parts kept in IndexedDB as they are recorded, so a reload, crash or closed tab loses at most one chunk. */
export class IndexedDBStore {
  constructor(name = DB_NAME) { this.name = name; this._db = null; }
  _open() {
    if (this._db) return this._db;
    this._db = new Promise((resolve, reject) => {
      const req = indexedDB.open(this.name, 1);
      req.onupgradeneeded = () => {
        const db = req.result;
        db.createObjectStore("sessions", { keyPath: "id" });
        db.createObjectStore("parts");
      };
      req.onsuccess = () => resolve(req.result);
      req.onerror = () => reject(req.error);
    });
    return this._db;
  }
  async _tx(stores, mode, fn) {
    const db = await this._open();
    return new Promise((resolve, reject) => {
      const tx = db.transaction(stores, mode);
      let result;
      Promise.resolve(fn(tx)).then((r) => { result = r; });
      tx.oncomplete = () => resolve(result);
      tx.onerror = () => reject(tx.error);
      tx.onabort = () => reject(tx.error || new Error("IndexedDB transaction aborted"));
    });
  }
  _req(r) { return new Promise((res, rej) => { r.onsuccess = () => res(r.result); r.onerror = () => rej(r.error); }); }
  async putSession(rec) { await this._tx(["sessions"], "readwrite", (tx) => { tx.objectStore("sessions").put(rec); }); }
  async getSession(id) {
    return this._tx(["sessions"], "readonly", (tx) => this._req(tx.objectStore("sessions").get(id)));
  }
  async listSessions() {
    return this._tx(["sessions"], "readonly", (tx) => this._req(tx.objectStore("sessions").getAll()));
  }
  async putPart(id, path, blob) {
    await this._tx(["parts"], "readwrite", (tx) => { tx.objectStore("parts").put(blob, `${id}\n${path}`); });
  }
  async getPart(id, path) {
    return this._tx(["parts"], "readonly", (tx) => this._req(tx.objectStore("parts").get(`${id}\n${path}`)));
  }
  async deleteSession(id) {
    await this._tx(["sessions", "parts"], "readwrite", (tx) => {
      tx.objectStore("sessions").delete(id);
      tx.objectStore("parts").delete(IDBKeyRange.bound(`${id}\n`, `${id}\n￿`));
    });
  }
}

function makeStore(option) {
  if (option && typeof option === "object") return option;
  if (option === "memory" || typeof indexedDB === "undefined") return new MemoryStore();
  return new IndexedDBStore();
}

// --- bundle (zip export, manifest) ---------------------------------------------------------------------------

const enc = new TextEncoder();

function zipHeader(sig, fields) {
  const size = fields.reduce((n, [, w]) => n + w, 4);
  const buf = new DataView(new ArrayBuffer(size));
  buf.setUint32(0, sig, true);
  let o = 4;
  for (const [v, w] of fields) {
    if (w === 2) buf.setUint16(o, v, true); else buf.setUint32(o, v >>> 0, true);
    o += w;
  }
  return new Uint8Array(buf.buffer);
}

/** A store-only zip (no compression: video does not compress) assembled from Blobs without copying them. */
function buildZip(entries) {
  const parts = [], central = [];
  let offset = 0;
  const date = new Date();
  const dosTime = (date.getHours() << 11) | (date.getMinutes() << 5) | (date.getSeconds() >> 1);
  const dosDate = ((date.getFullYear() - 1980) << 9) | ((date.getMonth() + 1) << 5) | date.getDate();
  for (const e of entries) {
    const name = enc.encode(e.path);
    if (offset + 30 + name.length + e.bytes > 0xfffffff0) {
      throw new RecorderError(ERRORS.TOO_LARGE, "The session is larger than 4 GiB, the zip export limit. Upload "
        + "its parts with putFile instead, or record shorter sessions.");
    }
    const common = [[20, 2], [0x0800, 2], [0, 2], [dosTime, 2], [dosDate, 2], [e.crc32, 4], [e.bytes, 4], [e.bytes, 4],
                    [name.length, 2], [0, 2]];
    parts.push(zipHeader(0x04034b50, common), name, e.blob);
    central.push(zipHeader(0x02014b50, [[20, 2], ...common, [0, 2], [0, 2], [0, 2], [0, 4], [offset, 4]]), name);
    offset += 30 + name.length + e.bytes;
  }
  const cdSize = central.reduce((n, p) => n + p.length, 0);
  const end = zipHeader(0x06054b50, [[0, 2], [0, 2], [entries.length, 2], [entries.length, 2], [cdSize, 4],
                                     [offset, 4], [0, 2]]);
  return new Blob([...parts, ...central, end], { type: "application/zip" });
}

function extensionFor(mime) {
  return mime.startsWith("video/mp4") ? "mp4" : "webm";
}

/**
 * A recorded (or recovered) session in the store: export it as a zip, upload its parts, or discard it.
 * Returned by Recorder.stop() and by listStoredSessions().
 */
export class StoredSession {
  constructor(store, record, options = {}) {
    this.store = store;
    this.record = record;
    this.upload = merge(DEFAULTS.upload, options.upload || {});
    this.putFile = options.putFile || null;
    this.keepAfterUpload = !!options.keepAfterUpload;
    this.onStatus = options.onStatus || (() => {});
  }
  get id() { return this.record.id; }
  get manifest() { return this.record.manifest; }

  /** Every file of the bundle, manifest last: [{path, blob, bytes, sha256, crc32}]. */
  async files() {
    const out = [];
    for (const p of this.record.parts) {
      const blob = await this.store.getPart(this.id, p.path);
      if (!blob) throw new RecorderError(ERRORS.STORAGE_FAILED, `Part ${p.path} is missing from browser storage.`);
      out.push({ ...p, blob });
    }
    const listed = this.record.parts.map(({ path, kind, bytes, sha256 }) => ({ path, kind, bytes, sha256 }));
    const manifest = new Blob([JSON.stringify({ ...this.record.manifest, parts: listed }, null, 2) + "\n"],
                              { type: "application/json" });
    out.push({ path: "manifest.json", blob: manifest, ...(await digest(manifest)) });
    return out;
  }

  /** The portable bundle as one zip Blob (store-only; the parts are referenced, not copied in memory). */
  async exportBundle() {
    return buildZip(await this.files());
  }

  /** Save the bundle through the browser's download (the local export fallback). Returns the file name. */
  async download(filename) {
    const blob = await this.exportBundle();
    const name = filename || `point-and-talk-${this.manifest.started_at.replace(/[:.]/g, "-")}.zip`;
    const url = URL.createObjectURL(blob);
    const a = Object.assign(document.createElement("a"), { href: url, download: name, rel: "noopener" });
    document.body.appendChild(a);
    a.click();
    a.remove();
    setTimeout(() => URL.revokeObjectURL(url), 60000);
    return name;
  }

  /**
   * Send every part not yet acknowledged by putFile, then the manifest. Safe to call again after a failure:
   * acknowledged parts are skipped. The manifest goes last, so a complete manifest in your storage means every
   * part arrived. Stops at the first file that still fails after its retries (the network is probably down).
   * Resolves with { uploaded, failed, error }: `failed` is the number of files not sent yet.
   */
  async uploadPending(putFile = this.putFile) {
    if (!putFile) throw new RecorderError(ERRORS.BAD_STATE, "No putFile hook was given.");
    const files = await this.files();
    const pending = files.filter((f) => !(this.record.uploaded || []).includes(f.path));
    let sent = 0, error = null;
    for (const f of pending) {
      try {
        await withRetries(() => putFile({ sessionId: this.id, path: f.path, blob: f.blob, bytes: f.bytes,
                                          sha256: f.sha256, final: f.path === "manifest.json" }), this.upload);
      } catch (err) {
        error = String(err && err.message || err);
        this.onStatus({ type: "upload-failed", path: f.path, error });
        break;
      }
      sent++;
      this.record.uploaded = [...(this.record.uploaded || []), f.path];
      await this.store.putSession(this.record);
    }
    const failed = pending.length - sent;
    if (!failed) {
      this.record.state = "uploaded";
      // Everything arrived: the tester's browser keeps no copy of their voice unless asked to.
      if (this.keepAfterUpload) await this.store.putSession(this.record);
      else await this.store.deleteSession(this.id);
    }
    return { uploaded: (this.record.uploaded || []).length, failed, error };
  }

  /** Delete the recording from browser storage. */
  async discard() {
    await this.store.deleteSession(this.id);
    this.record.state = "discarded";
  }
}

async function withRetries(fn, { retries, backoffMs }) {
  let last;
  for (let attempt = 0; attempt <= retries; attempt++) {
    try {
      return await fn();
    } catch (err) {
      last = err;
      if (attempt < retries) await sleep(backoffMs * 2 ** attempt);
    }
  }
  throw last;
}

/**
 * Sessions left in browser storage: unfinished ones (the tab closed or crashed mid-recording) are marked
 * `interrupted` in their manifest and can still be exported or uploaded.
 */
export async function listStoredSessions(options = {}) {
  const store = makeStore(options.storage || "indexeddb");
  const records = await store.listSessions();
  return records.map((r) => {
    if (r.state === "recording" || r.state === "paused" || r.state === "stopping") {
      r.manifest.interrupted = true;
      r.state = "interrupted";
    }
    return new StoredSession(store, r, options);
  });
}

// --- the recorder --------------------------------------------------------------------------------------------

/**
 * Create a recorder for one game canvas. Nothing is captured until start(); see README.md for the options.
 */
export function createRecorder(options) {
  return new Recorder(options);
}

export class Recorder {
  constructor(options = {}) {
    if (!options.canvas || typeof options.canvas.getContext !== "function") {
      throw new RecorderError(ERRORS.BAD_STATE, "createRecorder needs { canvas } (the game's <canvas> element).");
    }
    this.options = merge(DEFAULTS, options);
    this.canvas = options.canvas;
    this.store = makeStore(this.options.storage);
    this.state = "idle";
    this._listeners = new Set();
    if (options.onStatus) this._listeners.add(options.onStatus);
    this._uploadQueue = Promise.resolve();
    this._queued = new Set();                // parts queued for live upload or already sent
    this._pendingWrites = new Set();
  }

  /** Subscribe to status changes; returns an unsubscribe function. */
  onStatus(fn) { this._listeners.add(fn); return () => this._listeners.delete(fn); }

  /** Current state, elapsed recorded time (pauses excluded) and upload progress. */
  get status() {
    const r = this._record;
    return {
      state: this.state,
      elapsedMs: this.elapsedMs,
      sessionId: r ? r.id : null,
      segments: r ? r.manifest.segments.length : 0,
      bytes: r ? r.parts.reduce((n, p) => n + p.bytes, 0) : 0,
      uploadedParts: r ? (r.uploaded || []).length : 0,
      pendingUploads: this._pendingUploads || 0,
      failedUploads: this._failedUploads || 0,        // files not sent when stop() finished
      uploadsSuspended: !!this._uploadsSuspended,     // a live upload failed; retried later and at stop()
      mimeType: this._mimeType || null,
      error: this._error || null,
    };
  }

  get elapsedMs() {
    if (!this._record) return 0;
    let ms = this._activeMs || 0;
    if (this.state === "recording" && this._segStartPerf != null) ms += performance.now() - this._segStartPerf;
    return Math.round(ms);
  }

  _emit(extra = {}) {
    const s = { ...this.status, ...extra };
    for (const fn of this._listeners) {
      try { fn(s); } catch (err) { console.error("point-and-talk onStatus hook failed", err); }
    }
  }

  _fail(code, message, cause) {
    const err = new RecorderError(code, message, cause);
    this._error = { code, message };
    if (this.options.onError) {
      try { this.options.onError(err); } catch (e) { console.error(e); }
    }
    this._emit({ type: "error", code, message });
    return err;
  }

  /**
   * Start recording. Call it from the tester's click on your "Start recording" button, after they agreed.
   * `consent` must be { accepted: true, ... }; it is stored in the manifest (for example the version of the
   * text they agreed to). Throws a RecorderError with a `code` from ERRORS when recording cannot start.
   */
  async start({ consent } = {}) {
    if (this.state !== "idle") throw new RecorderError(ERRORS.BAD_STATE, `start() while ${this.state}.`);
    if (!consent || consent.accepted !== true) {
      throw this._fail(ERRORS.NO_CONSENT, "start() needs { consent: { accepted: true } }: ask the tester first.");
    }
    const support = checkSupport(this.options.mimeTypes);
    if (!support.ok) throw this._fail(support.code, support.reason);
    this._mimeType = support.mimeType;
    this.state = "starting";
    this._emit();
    try {
      this._setupCompositor();
      await this._checkCanvas();
      await this._openMicrophone();
      this._record = this._newRecord(consent);
      await this.store.putSession(this._record);
      this._attachPointer();
      if (this._record.manifest.input) this._attachInput();
      this._attachLifecycle();
      await this._startSegment();
      this.state = "recording";
      this._emit();
    } catch (err) {
      this._teardown();
      this.state = "idle";
      if (err instanceof RecorderError) {
        if (!this._error || this._error.code !== err.code) this._fail(err.code, err.message, err.cause);
        throw err;
      }
      throw this._fail(ERRORS.RECORDING_FAILED, `Recording could not start: ${err && err.message || err}`, err);
    }
  }

  /** Pause recording until resume(). */
  pause() { return this._serial(() => this._pause()); }

  /** Resume after pause() (or after the microphone was lost: it is opened again). */
  resume() { return this._serial(() => this._resume()); }

  /** Pause, resume and stop run one at a time, in call order, so a quick double click is harmless. */
  _serial(fn) {
    const run = (this._busy || Promise.resolve()).catch(() => {}).then(fn);
    this._busy = run;
    return run;
  }

  async _pause() {
    if (this.state !== "recording") return false;
    this.state = "pausing";
    this._emit();
    await this._endSegment();
    this._record.manifest.pauses.push({ paused_at_unix: round(nowUnix()), resumed_at_unix: null });
    if (this._mic) for (const t of this._mic.getAudioTracks()) t.enabled = false;
    this.state = "paused";
    await this._saveRecord();
    this._emit();
    return true;
  }

  async _resume() {
    if (this.state !== "paused") return false;
    this.state = "resuming";
    this._emit();
    try {
      if (!this._mic || this._mic.getAudioTracks().every((t) => t.readyState === "ended")) {
        await this._openMicrophone();
      }
      for (const t of this._mic ? this._mic.getAudioTracks() : []) t.enabled = true;
      await this._startSegment();
    } catch (err) {
      this.state = "paused";
      this._emit();
      throw err instanceof RecorderError ? err
        : this._fail(ERRORS.RECORDING_FAILED, `Could not resume: ${err && err.message || err}`, err);
    }
    const p = this._record.manifest.pauses;
    if (p.length) p[p.length - 1].resumed_at_unix = round(nowUnix());
    this.state = "recording";
    await this._saveRecord();
    this._emit();
    return true;
  }

  /**
   * Record a game event on the session timeline, e.g. event("level_start", { level: 3 }). Ignored unless
   * recording (paused time is not recorded). `data` must be JSON-serialisable.
   */
  event(name, data = {}) {
    if (this.state !== "recording") return false;
    this._lines("events", { t: round(nowUnix()), event: String(name), ...data });
    return true;
  }

  /** With frameSource "manual": copy the canvas now (call it right after your game renders a frame). */
  captureFrame() {
    if (this._comp) this._drawComposite();
  }

  /**
   * Stop, release the microphone and finish the bundle. Resolves with a StoredSession (export, upload,
   * discard). Waits for queued uploads; failed ones can be retried with session.uploadPending().
   */
  stop() { return this._serial(() => this._stop()); }

  async _stop() {
    if (this.state === "recording") await this._endSegment();
    else if (this.state !== "paused") throw new RecorderError(ERRORS.BAD_STATE, `stop() while ${this.state}.`);
    this.state = "stopping";
    this._emit();
    const m = this._record.manifest;
    const p = m.pauses;
    if (p.length && p[p.length - 1].resumed_at_unix === null) p[p.length - 1].stopped_while_paused = true;
    m.ended_at = new Date().toISOString();
    m.ended_at_unix = round(nowUnix());
    m.duration_s = round(this._activeMs / 1000);
    this._flushLines();
    await Promise.all([...this._pendingWrites]);
    this._teardown();
    this._record.state = "stopped";
    await this.store.putSession(this._record);
    await this._uploadQueue;
    const session = new StoredSession(this.store, this._record, this.options);
    if (this.options.putFile) {
      const result = await session.uploadPending(this.options.putFile);
      this._failedUploads = result.failed;
    }
    this.state = "stopped";
    this._emit();
    return session;
  }

  /** Stop without keeping anything: the recording is deleted from browser storage. */
  async discard() {
    if (this.state === "recording" || this.state === "paused") {
      try { await this._endSegment(); } catch (_) { /* discarding anyway */ }
    }
    this._teardown();
    if (this._record) await this.store.deleteSession(this._record.id);
    this.state = "discarded";
    this._emit();
  }

  // --- internals ---------------------------------------------------------------------------------------------

  _newRecord(consent) {
    const o = this.options;
    const id = uuid();
    const started = new Date();
    return {
      id, state: "recording", parts: [], uploaded: [],
      manifest: {
        format: BUNDLE_FORMAT, version: BUNDLE_VERSION, session_id: id,
        recorder: { name: "point-and-talk-web", version: RECORDER_VERSION, user_agent: navigator.userAgent },
        started_at: started.toISOString(), started_at_unix: round(nowUnix()),
        ended_at: null, ended_at_unix: null, duration_s: null, interrupted: false,
        consent: { ...consent, accepted_at: started.toISOString() },
        build: o.build || {}, metadata: o.metadata || {},
        media: { mime_type: this._mimeType, width: this._comp.width, height: this._comp.height, fps: o.video.fps,
                 video_bits_per_second: o.video.bitsPerSecond, audio_bits_per_second: o.audio.bitsPerSecond,
                 microphone: this._micInfo || null, pointer_composited: !!o.video.drawPointer },
        canvas: { width: this.canvas.width, height: this.canvas.height, blank_at_start: !!this._blank },
        pointer: { coords: "video pixels of the recorded frame (the canvas as drawn into the video)",
                   buttons: "bitmask: 1 left (or touch/pen contact), 2 right, 4 middle" },
        ...(o.logInput && consent.input === true ? {
          input: { key_policy: ["game", "all", "off"].includes(o.logKeys) ? o.logKeys : "off" },
        } : {}),
        segments: [], pauses: [], tracks: { pointer: [], events: [], input: [] }, errors: [],
      },
    };
  }

  _setupCompositor() {
    const o = this.options.video;
    const cw = this.canvas.width || 1, ch = this.canvas.height || 1;
    const scale = Math.min(1, o.maxWidth / cw, o.maxHeight / ch);    // never upscale
    const w = Math.max(2, Math.round(cw * scale / 2) * 2), h = Math.max(2, Math.round(ch * scale / 2) * 2);
    const comp = document.createElement("canvas");
    comp.width = w;
    comp.height = h;
    this._comp = comp;
    this._compCtx = comp.getContext("2d", { alpha: false });
    this._stream = comp.captureStream(o.fps);
    this._fit = null;
    this._lastDraw = 0;
    this._drawComposite();
    if (this.options.frameSource !== "manual") {
      const tick = (ts) => {
        this._raf = requestAnimationFrame(tick);
        if (ts - this._lastDraw >= 1000 / o.fps - 4) { this._lastDraw = ts; this._drawComposite(); }
      };
      // Registered from inside a frame, so this callback runs after the game's own callback of the same frame.
      this._raf = requestAnimationFrame(() => { this._raf = requestAnimationFrame(tick); });
    }
  }

  /** Where the game canvas sits inside the video frame: scaled to fit, letterboxed if its shape changed. */
  _fitRect() {
    const W = this._comp.width, H = this._comp.height;
    const cw = this.canvas.width || 1, ch = this.canvas.height || 1;
    const s = Math.min(W / cw, H / ch);
    const w = cw * s, h = ch * s;
    return { x: (W - w) / 2, y: (H - h) / 2, w, h };
  }

  _drawComposite() {
    const ctx = this._compCtx;
    const f = this._fitRect();
    this._fit = f;
    if (f.w !== this._comp.width || f.h !== this._comp.height) {
      ctx.fillStyle = "#000";
      ctx.fillRect(0, 0, this._comp.width, this._comp.height);
    }
    try {
      ctx.drawImage(this.canvas, f.x, f.y, f.w, f.h);
    } catch (err) {
      if (!this._drawError) {
        this._drawError = true;
        this._note(`canvas could not be drawn: ${err && err.message || err}`);
      }
    }
    if (this.options.video.drawPointer && this._pointer && this._pointer.inside) {
      const { x, y, buttons } = this._pointer;
      ctx.lineWidth = 3;
      ctx.strokeStyle = "#000";
      ctx.beginPath(); ctx.arc(x, y, 10, 0, Math.PI * 2); ctx.stroke();
      ctx.lineWidth = 2;
      ctx.strokeStyle = buttons ? "#ff3030" : "#ffdc00";
      ctx.beginPath(); ctx.arc(x, y, 9, 0, Math.PI * 2); ctx.stroke();
    }
  }

  /**
   * Early check that the canvas is capturable: not tainted, and not reading back as empty. The canvas is read
   * inside an animation frame, after the game's own callback, exactly when the recording copies it: a WebGL canvas
   * without preserveDrawingBuffer reads back empty at any other moment. Without animation frames within a second
   * (hidden tab, game not running) it is read directly.
   */
  async _checkCanvas() {
    const read = () => {
      const probe = document.createElement("canvas");
      probe.width = 32; probe.height = 32;
      const pctx = probe.getContext("2d", { willReadFrequently: true });
      pctx.drawImage(this.canvas, 0, 0, 32, 32);
      const data = pctx.getImageData(0, 0, 32, 32).data;
      let alpha = 0;
      for (let i = 3; i < data.length; i += 4) alpha |= data[i];
      return alpha;
    };
    let result;
    const attempt = () => { try { result = { alpha: read() }; } catch (err) { result = { err }; } };
    await new Promise((resolve) => {
      const timer = setTimeout(resolve, 1000);
      requestAnimationFrame(() => requestAnimationFrame(() => { attempt(); clearTimeout(timer); resolve(); }));
    });
    if (!result) attempt();
    if (result.err) {
      if (result.err.name !== "SecurityError") throw result.err;
      throw new RecorderError(ERRORS.CANVAS_TAINTED, "The game canvas shows cross-origin images without CORS, so "
        + "the browser forbids recording it. Serve those images with CORS headers (crossOrigin=\"anonymous\").",
        result.err);
    }
    this._blank = result.alpha === 0;
    if (this._blank && this.options.failOnBlankCanvas) {
      throw new RecorderError(ERRORS.CANVAS_BLANK, "The game canvas reads back empty. For WebGL create the context "
        + "with preserveDrawingBuffer: true, or use frameSource: \"manual\" and call captureFrame() after rendering.");
    }
  }

  async _openMicrophone() {
    let stream;
    try {
      stream = await navigator.mediaDevices.getUserMedia({ audio: this.options.audio.constraints, video: false });
    } catch (err) {
      const name = err && err.name;
      if (!this.options.audio.required) {
        this._note(`microphone not used: ${name || err}`);
        this._mic = null;
        return;
      }
      if (name === "NotAllowedError" || name === "SecurityError") {
        throw new RecorderError(ERRORS.MIC_DENIED, "Microphone access was refused. Allow the microphone for this "
          + "site (the icon in the address bar) and start again.", err);
      }
      throw new RecorderError(ERRORS.MIC_UNAVAILABLE, `No microphone could be opened (${name || err}). Plug one in `
        + "or check the system's privacy settings, then start again.", err);
    }
    this._mic = stream;
    const track = stream.getAudioTracks()[0];
    const s = track && track.getSettings ? track.getSettings() : {};
    this._micInfo = { label_present: !!(track && track.label), sample_rate: s.sampleRate || null,
                      channel_count: s.channelCount || null };
    if (track) {
      track.addEventListener("ended", () => this._onMicLost());
    }
  }

  async _onMicLost() {
    if (this.state !== "recording") return;
    this._note("microphone stopped during the recording; paused automatically");
    try { await this.pause(); } catch (_) { /* reported below */ }
    this._fail(ERRORS.MIC_LOST, "The microphone stopped (unplugged or access revoked). The recording is paused; "
      + "resume to continue with the microphone opened again.");
  }

  _note(text) {
    if (this._record) this._record.manifest.errors.push({ at_unix: round(nowUnix()), message: text });
  }

  _startSegment() {
    const index = this._record.manifest.segments.length + 1;
    const tracks = [...this._stream.getVideoTracks(), ...(this._mic ? this._mic.getAudioTracks() : [])];
    const mr = new MediaRecorder(new MediaStream(tracks), {
      mimeType: this._mimeType,
      videoBitsPerSecond: this.options.video.bitsPerSecond,
      audioBitsPerSecond: this.options.audio.bitsPerSecond,
    });
    const seg = { index, t0_unix: null, end_unix: null, last_data_unix: null, parts: [], has_audio: !!this._mic };
    let seq = 0;
    mr.ondataavailable = (e) => {
      if (!e.data || !e.data.size) return;
      seq += 1;
      seg.last_data_unix = round(nowUnix());          // end anchor for the importer if the tab dies
      const path = `media/s${pad(index, 3)}-${pad(seq, 6)}.${extensionFor(this._mimeType)}`;
      seg.parts.push(path);
      this._storePart(path, e.data, "media");
      this._flushLines();
    };
    mr.onerror = (e) => this._onRecorderError(e);
    this._mr = mr;
    this._seg = seg;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new RecorderError(ERRORS.RECORDING_FAILED,
        "The browser did not start recording within 10 s.")), 10000);
      mr.onstart = () => {
        clearTimeout(timer);
        seg.t0_unix = round(nowUnix());
        this._segStartPerf = performance.now();
        this._record.manifest.segments.push(seg);
        this._saveRecord().then(resolve, resolve);
      };
      try {
        mr.start(this.options.chunkMs);
      } catch (err) {
        clearTimeout(timer);
        reject(new RecorderError(ERRORS.RECORDING_FAILED, `The browser refused to record: ${err.message}`, err));
      }
    });
  }

  _endSegment() {
    const mr = this._mr, seg = this._seg;
    if (!mr) return Promise.resolve();
    if (this._clearInput) this._clearInput();
    this._mr = null;
    const endedAt = round(nowUnix());
    if (this._segStartPerf != null) {
      this._activeMs = (this._activeMs || 0) + performance.now() - this._segStartPerf;
      this._segStartPerf = null;
    }
    seg.end_unix = endedAt;
    return new Promise((resolve) => {
      if (mr.state === "inactive") { resolve(); return; }
      mr.onstop = () => resolve();
      try { mr.stop(); } catch (_) { resolve(); }
    }).then(() => {
      this._flushLines();   // persist releases at the boundary even if no final media chunk arrived
      return Promise.all([...this._pendingWrites]);
    }).then(() => this._saveRecord());
  }

  async _onRecorderError(e) {
    const msg = (e && e.error && e.error.message) || "unknown MediaRecorder error";
    this._note(`MediaRecorder error: ${msg}`);
    this._fail(ERRORS.RECORDING_FAILED, `Recording failed (${msg}). What was recorded so far is kept: stop the `
      + "session and export or upload it.");
    if (this.state === "recording") {
      try { await this.pause(); } catch (_) { /* already reported */ }
    }
  }

  /** Buffered tracks, written as parts alongside each media chunk. */
  _lines(kind, obj) {
    this._buffers = this._buffers || { pointer: [], events: [], input: [] };
    this._buffers[kind].push(kind === "input" ? obj : JSON.stringify(obj));
  }

  _flushLines() {
    if (!this._buffers || !this._record) return;
    for (const kind of LINE_TRACKS) {
      const lines = this._buffers[kind];
      if (!lines.length) continue;
      this._buffers[kind] = [];
      const list = this._record.manifest.tracks[kind];
      const input = kind === "input";
      const path = `${kind}/${pad(list.length + 1, 6)}.${input ? "csv" : "jsonl"}`;
      list.push(path);
      this._storePart(path, new Blob([input ? INPUT_HEADER : "", lines.join("\n") + "\n"],
        { type: input ? "text/csv" : "application/x-ndjson" }), kind);
    }
  }

  _storePart(path, blob, kind) {
    const id = this._record.id;
    const work = (async () => {
      const info = await digest(blob);
      await this.store.putPart(id, path, blob);
      this._record.parts.push({ path, kind, bytes: info.bytes, sha256: info.sha256, crc32: info.crc32 });
      await this._saveRecord();
      if (this.options.putFile) {
        this._maybeResumeUploads();
        this._queueUpload({ path, blob, ...info });
      }
    })().catch((err) => {
      this._fail(ERRORS.STORAGE_FAILED, `A recorded chunk could not be stored in the browser (${err && err.message
        || err}). Free some disk space; the recording continues in memory where possible.`, err);
      if (!(this.store instanceof MemoryStore)) {
        // Keep recording rather than lose the session: from here on parts stay in memory.
        const fallback = new MemoryStore();
        const old = this.store;
        this.store = {
          putSession: (r) => fallback.putSession(r).then(() => old.putSession(r).catch(() => {})),
          getSession: (i) => fallback.getSession(i),
          listSessions: () => fallback.listSessions(),
          putPart: (i, p, b) => fallback.putPart(i, p, b),
          getPart: async (i, p) => (await fallback.getPart(i, p)) || old.getPart(i, p),
          deleteSession: (i) => Promise.all([fallback.deleteSession(i), old.deleteSession(i).catch(() => {})]),
        };
        return this.store.putPart(id, path, blob).then(() => digest(blob)).then((info) => {
          this._record.parts.push({ path, kind, bytes: info.bytes, sha256: info.sha256, crc32: info.crc32 });
        });
      }
      return undefined;
    });
    this._pendingWrites.add(work);
    work.finally(() => this._pendingWrites.delete(work));
    return work;
  }

  /** Live upload while recording, one part at a time. After a part fails its retries, live uploads are suspended
   * (the network is probably down): parts wait in browser storage, and once `upload.resumeAfterMs` has passed the
   * next recorded chunk queues every part not sent yet. Whatever is still missing is sent by stop(). */
  _queueUpload(file) {
    const o = this.options;
    if (this._uploadsSuspended || this._queued.has(file.path)) return;
    this._queued.add(file.path);
    this._pendingUploads = (this._pendingUploads || 0) + 1;
    this._uploadQueue = this._uploadQueue.then(async () => {
      try {
        if (this._uploadsSuspended) { this._queued.delete(file.path); return; }
        const blob = file.blob || await this.store.getPart(this._record.id, file.path);
        if (!blob) throw new Error(`${file.path} is missing from browser storage`);
        await withRetries(() => o.putFile({ sessionId: this._record.id, path: file.path, blob,
                                            bytes: file.bytes, sha256: file.sha256, final: false }), o.upload);
        this._record.uploaded.push(file.path);
        if (this._error && this._error.code === ERRORS.UPLOAD_FAILED) this._error = null;   // sending works again
        await this._saveRecord();
      } catch (err) {
        this._queued.delete(file.path);
        this._uploadsSuspended = true;
        this._suspendedAt = performance.now();
        this._fail(ERRORS.UPLOAD_FAILED, `Uploading ${file.path} failed (${err && err.message || err}). Recording `
          + `continues; the parts stay in the browser, sending is tried again in ${Math.round(o.upload.resumeAfterMs
          / 1000)} s and when the session stops, or later with uploadPending().`, err);
      } finally {
        this._pendingUploads -= 1;
        this._emit();
      }
    });
  }

  /** After a suspension has lasted `upload.resumeAfterMs`, queue every stored part that was not sent yet. */
  _maybeResumeUploads() {
    if (!this._uploadsSuspended || performance.now() - this._suspendedAt < this.options.upload.resumeAfterMs) return;
    this._uploadsSuspended = false;
    const sent = new Set(this._record.uploaded);
    for (const p of this._record.parts) {
      if (!sent.has(p.path)) this._queueUpload({ path: p.path, bytes: p.bytes, sha256: p.sha256 });
    }
  }

  _saveRecord() {
    if (!this._record) return Promise.resolve();
    if (this.state === "paused") this._record.state = "paused";
    else if (["starting", "recording", "pausing", "resuming"].includes(this.state)) this._record.state = "recording";
    return this.store.putSession(this._record).catch(() => {});
  }

  _attachPointer() {
    const minGap = 1000 / this.options.pointerHz;
    let lastT = 0, lastButtons = -1;
    const onPointer = (e) => {
      if (this.state !== "recording" || !e.isPrimary) return;
      const rect = this.canvas.getBoundingClientRect();
      const left = rect.left + this.canvas.clientLeft, top = rect.top + this.canvas.clientTop;
      const cw = this.canvas.clientWidth || rect.width, ch = this.canvas.clientHeight || rect.height;
      const nx = (e.clientX - left) / (cw || 1), ny = (e.clientY - top) / (ch || 1);
      const f = this._fit || this._fitRect();
      const x = f.x + nx * f.w, y = f.y + ny * f.h;
      const buttons = e.buttons || 0;
      this._pointer = { x, y, buttons, inside: nx >= 0 && nx <= 1 && ny >= 0 && ny <= 1 };
      const now = performance.now();
      if (buttons === lastButtons && e.type === "pointermove" && now - lastT < minGap) return;
      lastT = now;
      lastButtons = buttons;
      this._lines("pointer", { t: round(nowUnix()), x: round(x, 1), y: round(y, 1), b: buttons,
                               type: e.pointerType || "mouse", nx: round(nx, 5), ny: round(ny, 5) });
    };
    const types = ["pointermove", "pointerdown", "pointerup", "pointercancel"];
    for (const t of types) window.addEventListener(t, onPointer, { capture: true, passive: true });
    this._detachPointer = () => { for (const t of types) window.removeEventListener(t, onPointer, { capture: true }); };
  }

  _attachInput() {
    const policy = this._record.manifest.input.key_policy;
    const keys = new Map(), pads = new Map();
    const active = () => this.state === "recording" && this._mr && this._mr.state === "recording"
      && document.visibilityState === "visible" && document.hasFocus() && document.activeElement === this.canvas;
    const write = (t, device, control, state) => this._lines("input", [t, device, control, state].join(","));
    const keyChange = (e) => {
      if (!active() || !e.isTrusted || e.isComposing || e.repeat) return;
      const code = e.code, name = inputKey(code, policy);
      if (!name) return;
      if (e.type === "keydown" && !keys.has(code)) {
        // Identical named modifiers share one held state. Masked letters retain each edge.
        if (name === "key" || !Array.from(keys.values()).includes(name)) write(round(nowUnix()), "keyboard", name, "down");
        keys.set(code, name);
      } else if (e.type === "keyup" && keys.delete(code)) {
        if (name === "key" || !Array.from(keys.values()).includes(name)) write(round(nowUnix()), "keyboard", name, "up");
      }
    };
    const padChanges = (t, index, current) => {
      const previous = pads.get(index) || new Map();
      for (const [name, value] of previous) {
        if (!current.has(name)) write(t, `gamepad${index}`, name, value === "down" ? "up" : "dir=center");
      }
      for (const [name, value] of current) {
        if (previous.get(name) !== value) write(t, `gamepad${index}`, name, value);
      }
    };
    const clear = () => {
      if (!this._mr || this._seg.end_unix !== null) return;
      const t = round(nowUnix()), released = new Set();
      for (const name of keys.values()) {
        if (name === "key" || !released.has(name)) write(t, "keyboard", name, "up");
        released.add(name);
      }
      keys.clear();
      for (const index of pads.keys()) padChanges(t, index, new Map());
      pads.clear();
    };
    let raf;
    const poll = () => {
      raf = requestAnimationFrame(poll);
      if (!active()) {
        if (keys.size || pads.size) clear();
        return;
      }
      let connected;
      try { connected = navigator.getGamepads?.() || []; } catch (_) { connected = []; }
      const seen = new Set(), t = round(nowUnix());
      for (const pad of connected) {
        if (!pad || pad.mapping !== "standard" || pad.index > 999) continue;
        seen.add(pad.index);
        const current = new Map();
        PAD_BUTTONS.forEach((name, i) => {
          const button = pad.buttons[i];
          if (button && ((i === 6 || i === 7) ? button.value > 30 / 255 : button.pressed)) current.set(name, "down");
        });
        for (const [name, i, deadzone] of [["LeftStick", 0, 0.24], ["RightStick", 2, 0.265]]) {
          const x = pad.axes[i], y = -pad.axes[i + 1];
          if (Math.hypot(x, y) > deadzone) {
            const sector = Math.floor(Math.atan2(y, x) / (Math.PI / 4) + 0.5);
            current.set(name, `dir=${STICK_DIRECTIONS[(sector + 8) % 8]}`);
          }
        }
        padChanges(t, pad.index, current);
        pads.set(pad.index, current);
      }
      for (const index of pads.keys()) {
        if (seen.has(index)) continue;
        padChanges(t, index, new Map());
        pads.delete(index);
      }
    };
    this._clearInput = clear;
    if (policy !== "off") {
      this.canvas.addEventListener("keydown", keyChange);
      this.canvas.addEventListener("keyup", keyChange);
    }
    this.canvas.addEventListener("blur", clear);
    window.addEventListener("blur", clear);
    raf = requestAnimationFrame(poll);
    this._detachInput = () => {
      cancelAnimationFrame(raf);
      this.canvas.removeEventListener("keydown", keyChange);
      this.canvas.removeEventListener("keyup", keyChange);
      this.canvas.removeEventListener("blur", clear);
      window.removeEventListener("blur", clear);
      this._clearInput = this._detachInput = null;
    };
  }

  _attachLifecycle() {
    // Flush what is buffered when the tab is hidden or closed, so a crash loses as little as possible.
    const onHide = () => {
      if (this._mr && this._mr.state === "recording") {
        try { this._mr.requestData(); } catch (_) { /* ignore */ }
      }
      this._flushLines();
    };
    document.addEventListener("visibilitychange", onHide);
    window.addEventListener("pagehide", onHide);
    this._detachLifecycle = () => {
      document.removeEventListener("visibilitychange", onHide);
      window.removeEventListener("pagehide", onHide);
    };
  }

  /** Release everything: microphone, capture stream, listeners. Safe to call more than once. */
  _teardown() {
    if (this._raf) cancelAnimationFrame(this._raf);
    this._raf = null;
    if (this._detachPointer) this._detachPointer();
    if (this._detachInput) this._detachInput();
    if (this._detachLifecycle) this._detachLifecycle();
    this._detachPointer = this._detachLifecycle = null;
    for (const s of [this._mic, this._stream]) {
      if (s) for (const t of s.getTracks()) t.stop();
    }
    this._mic = null;
    this._stream = null;
  }
}

if (typeof window !== "undefined") {
  window.PointAndTalkRecorder = { createRecorder, checkSupport, listStoredSessions, MemoryStore, IndexedDBStore,
                                  RecorderError, ERRORS, RECORDER_VERSION, BUNDLE_FORMAT, BUNDLE_VERSION };
}
