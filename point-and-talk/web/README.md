# Point and Talk web recorder

Collect narrated playtests from a browser game with **nothing to install on the tester's computer**. The tester opens your hosted game, agrees, clicks **Start recording**, plays and talks. Your game sends the recording to your own storage, or the tester downloads one file and sends it to you. On your machine, `afkmode talk import-bundle` turns it into an ordinary Point and Talk session: transcribed locally with Whisper, with frames, cursor lookups, game events, review and triage working as for a desktop recording.

- 🎯 **Only the game.** It records the `<canvas>` you hand it, never the page, the browser, the desktop or a camera. Plus the microphone, the pointer on that canvas and the game events you send.
- 🔒 **No capture before an explicit start.** The microphone is requested only when the tester clicks start, and released when the recording ends. Pausing records nothing: no video, sound, pointer or events.
- 🧳 **No services.** One dependency-free ES module. It contacts no server by itself: uploads go through a hook you write, to storage you authenticate. No cloud credentials or public upload endpoint are bundled.
- 🗣️ **Transcribed on your machine.** The tester's browser never transcribes and never calls a speech API. You do, locally, after import.

Files here:

| File | What it is |
|---|---|
| `point-and-talk-recorder.js` | The recorder module (`RECORDER_VERSION` inside). Copy it into your game's web files. |
| `example/` | A small WebGL game with consent text, start, pause, discard, send, download and recovery. Serve the `web` folder and open `example/index.html`. |

## Quick start

1. **Get a pinned copy** of the recorder that matches your afkmode:

   ```
   afkmode talk web-recorder --copy-to path/to/your-game/web
   ```

   It prints the recorder version, its SHA-256 and a `sha384-` integrity value. Alternatively, take `point-and-talk/web/point-and-talk-recorder.js` from a specific afkmode commit (see [Versions](#versions)). Serve it from your own site. Do not load it from a third-party URL at run time.

2. **Wire it to your canvas**, behind a consent step (the example has the full UI):

   ```js
   import { createRecorder, checkSupport } from "./point-and-talk-recorder.js";

   const support = checkSupport();                 // { ok, reason, code, mimeType }
   if (!support.ok) showMessage(support.reason);   // e.g. not https, no MediaRecorder

   const recorder = createRecorder({
     canvas: document.querySelector("#game"),
     build: { version: "1.4.2", commit: "0123abcd", branch: "main" },   // what the tester is playing
     metadata: { tester: "playtest-17" },          // anything you want back at import (no secrets)
     putFile: uploadToMyStorage,                   // optional, see "Uploading to your storage"
     onStatus: (s) => updateBadge(s),              // { state, elapsedMs, ... }
     onError: (err) => showMessage(err.message),   // RecorderError with err.code
   });

   startButton.onclick = async () => {             // a click: the browser asks for the microphone now
     await recorder.start({ consent: { accepted: true, version: "consent-2026-12" } });
   };
   pauseButton.onclick = () => recorder.state === "paused" ? recorder.resume() : recorder.pause();
   stopButton.onclick = async () => {
     const session = await recorder.stop();        // microphone released; bundle finished in browser storage
     if (!uploadToMyStorage) await session.download();   // no putFile: the tester sends you the file
     else if (recorder.status.failedUploads) offerRetryOrDownload(session);   // session.uploadPending() / download()
     // else: everything was sent, and the browser's copy is already deleted
   };
   discardButton.onclick = () => recorder.discard();   // nothing kept

   // Optional game events, on the same timeline as video and speech:
   recorder.event("level_start", { level: 3, seed: 1234 });
   ```

3. **Import on your machine** (needs afkmode with Point and Talk, FFmpeg and, for transcription, the `transcribe` extra):

   ```
   afkmode talk import-bundle point-and-talk-2026-12-13T14-11-15-394Z.zip --project my-game --commit 0123abcd
   afkmode talk import-bundle path/to/uploaded/<session-id>/ --project my-game
   afkmode talk review
   ```

The page must be served over **https** (or `http://localhost` while developing): browsers refuse the microphone elsewhere.

## Consent and what to tell testers

Show this before the start button, in your own words, and make agreeing an explicit action (a checkbox or a separate button). `start()` refuses to run without `consent: { accepted: true }`, and stores the object you pass (for example the version of the text) in the bundle.

- What is recorded: the game area only (not their screen, browser or camera), their **voice**, where they point and click in the game, and game events.
- Who gets it: the recording is submitted to you, the developer.
- What happens next: you transcribe it on your own computer. **Selected parts of the transcript and selected frames may be reviewed with an AI assistant** (the afkmode review sends them to your agent's model provider) to turn the feedback into bug reports.
- Control: they can **pause** at any time (nothing at all is recorded while paused), **discard** the recording instead of sending it, and retry sending later. If the page closes mid-recording, what was recorded stays in their browser until they send or delete it on their next visit.
- Your retention and deletion policy, and a contact.

The example's consent section (`example/index.html`) is a starting point.

**Optional input capture.** If you enable `logInput: true`, explain that button names, stick directions and key timings will travel with the recording, including in live uploads. Set `consent.input: true` in `start()` only after the tester opts in. Make the game canvas focusable (for example, `tabindex="0"`) and let the tester focus it to play. Input is collected during recording while the canvas has focus in the visible, focused game page. The recorder reads physical key codes and supports controllers exposed by the browser with standard Gamepad API mapping. Which buttons are available depends on the browser and controller. Keep captured input private.

## API

`createRecorder(options)` returns a `Recorder`. Nothing is captured until `start()`.

| Option | Default | Meaning |
|---|---|---|
| `canvas` | required | The game's `<canvas>` (WebGL, WebGL2 or 2D). |
| `build` | `{}` | Build metadata stored in the bundle: `version`, `commit`, `branch`, anything else. The importer uses `version`, `commit` and `branch`. |
| `metadata` | `{}` | Free-form JSON stored in the bundle and in `session.json` → `source.metadata`. Never put secrets or tokens here. |
| `logInput` | `false` | Capture keyboard and standard-mapped gamepads when `consent.input` is also `true`. |
| `logKeys` | `"game"` | Captures common game keys and masks WASD as `key`. `"all"` includes letter names and other common keys. `"off"` records gamepads only. |
| `video.maxWidth`, `video.maxHeight` | `1280`, `720` | The recording is scaled down to fit (never up). The game's own rendering resolution is not touched. |
| `video.fps` | `15` | Frames per second recorded. |
| `video.bitsPerSecond` | `1500000` | Video bitrate target (1 to 2 Mbps suits 720p). |
| `video.drawPointer` | `false` | Also draw a ring at the pointer into the video. Off by default: the exact pointer track is kept separately, and `--mark-cursor` draws it at review time. |
| `audio.required` | `true` | Refuse to record without a microphone. `false` records video only (nothing to transcribe). |
| `audio.bitsPerSecond` | `64000` | Microphone bitrate (Opus in WebM). |
| `audio.constraints` | echo cancellation, noise suppression, auto gain on | Passed to `getUserMedia`. |
| `chunkMs` | `5000` | The media is cut into chunks this long, each stored (and uploaded) as it arrives, so memory stays flat and a crash loses at most one chunk. |
| `storage` | `"indexeddb"` | Where chunks live until sent: `"indexeddb"` (survives a reload or crash), `"memory"`, or your own store object (`putSession`, `getSession`, `listSessions`, `putPart`, `getPart`, `deleteSession`). Falls back to memory if a write fails (quota). |
| `keepAfterUpload` | `false` | Once `putFile` has stored every file, the browser's copy is deleted. `true` keeps it until `discard()`. |
| `failOnBlankCanvas` | `false` | `true`: `start()` refuses (`canvas-blank`) when the canvas reads back empty. |
| `pointerHz` | `30` | Pointer moves are thinned to this rate. Button changes are always kept. |
| `frameSource` | `"auto"` | `"auto"` copies the canvas every animation frame (capped at `fps`). `"manual"`: you call `recorder.captureFrame()` right after rendering. |
| `mimeTypes` | VP8/Opus WebM first | Preference order for `MediaRecorder`. The first one the browser supports is used. |
| `putFile` | none | Your upload hook, see below. |
| `upload.retries`, `upload.backoffMs`, `upload.resumeAfterMs` | `3`, `500`, `30000` | Retries per file, with doubling back-off (0.5, 1, 2 s). When a file still fails, live uploads pause; after `resumeAfterMs` the next recorded chunk queues every part not sent yet. |
| `onStatus(status)` | none | Called on every state change and upload progress. `recorder.onStatus(fn)` adds more listeners. |
| `onError(error)` | none | Called with each `RecorderError` (also thrown by `start()`/`resume()` when they fail). |

Recorder methods and properties:

- `await start({ consent })`: opens the microphone (the browser prompts), checks the canvas, starts recording. Call it from a click.
- `await pause()`, `await resume()`: a pause ends the current media segment and records nothing until `resume()` starts the next one. They run one at a time, so double clicks are harmless.
- `event(name, data)`: a game event at the current moment. Ignored unless recording.
- `captureFrame()`: with `frameSource: "manual"`.
- `await stop()`: ends recording, releases the microphone and the capture stream, finishes the bundle and resolves with a `StoredSession`. With `putFile`, it waits until the live uploads are drained and the rest is sent (or until the first file that keeps failing; see `status.failedUploads`).
- `await discard()`: ends recording and deletes everything recorded.
- `state`: `idle`, `starting`, `recording`, `pausing`, `paused`, `resuming`, `stopping`, `stopped`, `discarded`.
- `elapsedMs`: recorded time, pauses excluded.
- `status`: `{ state, elapsedMs, sessionId, segments, bytes, uploadedParts, pendingUploads, failedUploads, uploadsSuspended, mimeType, error }`.

`StoredSession` (from `stop()` or `listStoredSessions()`): `id`, `manifest`, `await exportBundle()` (a zip `Blob`), `await download(filename?)` (the local export fallback), `await uploadPending(putFile?)` (resolves `{ uploaded, failed, error }`; call again to retry), `await discard()`.

`await listStoredSessions({ putFile })`: sessions still in browser storage, for example after the tab closed mid-recording. Those are marked `interrupted` and can still be sent, downloaded or discarded. Call it on page load and offer them to the tester (the example does).

`checkSupport()`: `{ ok, code, reason, mimeType, secureContext }` without touching the microphone.

Errors are `RecorderError` with a `code` from `ERRORS`:

| `code` | When | What the recorder does |
|---|---|---|
| `insecure-context` | Not https or localhost | Refuses to start. |
| `unsupported` | No `MediaRecorder`, `captureStream`, `getUserMedia` or usable format | Refuses to start. |
| `no-consent` | `start()` without `consent.accepted === true` | Refuses to start. |
| `microphone-denied` | The tester or browser refused the microphone | Refuses to start; nothing stored. Message says how to allow it. |
| `microphone-unavailable` | No microphone, or it is in use | Refuses to start. |
| `microphone-lost` | The microphone stopped mid-recording (unplugged, permission revoked) | Pauses. `resume()` opens it again. |
| `canvas-tainted` | The canvas drew cross-origin images without CORS | Refuses to start. Serve those images with CORS. |
| `recording-failed` | `MediaRecorder` error, or it did not start | Keeps what was recorded and pauses; stop and export it. |
| `storage-failed` | A chunk could not be stored (disk full, quota) | Keeps going in memory. |
| `upload-failed` | `putFile` kept failing for a file | Keeps recording; pauses live uploads and tries again every 30 s while recording; what is still unsent waits in storage for `stop()` or `uploadPending()`. |
| `too-large` | Zip export over 4 GiB | Upload the parts with `putFile` instead. |

## Uploading to your storage

`putFile({ sessionId, path, blob, bytes, sha256, final })` receives media chunks and any pointer, event and input chunks while recording, then `manifest.json` last (`final: true`). Resolve when the file is stored. Throw or reject to have it retried. Store it under `<sessionId>/<path>`. When `manifest.json` has arrived, every file it lists has too, so the folder is a complete bundle for `afkmode talk import-bundle`.

- Authenticate it your way: your login session, a signed URL your server issues per file, a pre-signed object-store PUT. Nothing in the recorder knows about credentials.
- Make it idempotent (a retry can send the same `path` twice) and accept only the paths of the bundle layout below, up to a size limit.
- `path` and `sessionId` come from the tester's browser: on your server, validate them (the layout below; `sessionId` is a UUID) before using them in a storage key.

```js
async function uploadToMyStorage({ sessionId, path, blob }) {
  const r = await fetch(`/api/playtests/${sessionId}/upload-url?path=${encodeURIComponent(path)}`,
                        { credentials: "include" });
  if (!r.ok) throw new Error(`no upload URL (${r.status})`);
  const { url } = await r.json();
  const put = await fetch(url, { method: "PUT", body: blob });
  if (!put.ok) throw new Error(`upload failed (${put.status})`);
}
```

Without `putFile`, `session.download()` saves the zip through the browser and the tester sends it to you however you agreed. That is also the fallback when uploads keep failing.

## Importing (developer machine)

```
afkmode talk import-bundle BUNDLE [--project NAME] [--commit SHA] [--branch NAME] [--build VERSION]
                                  [--tester LABEL] [--note TEXT] [--max-gb 8] [--no-process]
```

`BUNDLE` is the zip, or the folder your storage received (`<sessionId>/` with `manifest.json`). The bundle is only read, never changed.

- `--project` maps the recording onto a project of your afkmode registry (default `talk.default_project`). `--commit`, `--branch` and `--build` override the build metadata the game put in the bundle. When the commit exists in the project's checkout, its full hash and subject are recorded. The identity is never read from your current checkout.
- `source` in `session.json` records the attribution: bundle id, recorder version and browser, the consent object, your `metadata`, `--tester`, where it was imported from and whether the recording was interrupted.
- The result is a normal session: `recording.mkv` (video plus the microphone as FLAC on track 0), `mouse.csv`, `events.jsonl`, `transcript.md`/`.json` after local transcription. `afkmode talk frames|sheet|mouse|clip|glitches`, `--mark-cursor`, review and triage need nothing special. Frames hold only the game, so `--crop` is not needed.
- Opted-in sessions also have `input.csv`. Use `afkmode talk input` on transcript times or `--mark-input` on frames and sheets.
- `--no-process` imports only; `afkmode talk process` transcribes later (`process --pending` picks up every imported session).

The importer treats a bundle as untrusted input: only files the manifest lists are read, each name must match the fixed layout, every file is size-checked and SHA-256-verified, the whole bundle is capped (`--max-gb`), output names are chosen by afkmode, and FFmpeg reads the media only as WebM/Matroska or MP4 (never letting it guess a format that could pull in other files). A bundle that fails any check leaves no session behind.

## Session bundle format, version 1

A zip (store-only) or a folder:

```
manifest.json
media/s001-000001.webm      media of segment 1 (one segment per stretch between pauses), chunk 1, 2, ...
media/s002-000001.webm      segment 2 after the first resume ...   (.mp4 when the browser records MP4)
pointer/000001.jsonl        pointer samples, one JSON object per line
events/000001.jsonl         game events, one JSON object per line
input/000001.csv            optional keyboard and gamepad transitions
```

The chunks of one segment, concatenated in order, form one WebM (or fragmented MP4) file. Track chunks follow the numbered paths shown above.

`manifest.json`:

| Field | Meaning |
|---|---|
| `format`, `version` | `"afkmode-talk-bundle"`, `1`. |
| `session_id` | A random UUID made in the browser. |
| `recorder` | `{ name, version, user_agent }`. |
| `started_at`, `started_at_unix`, `ended_at`, `ended_at_unix`, `duration_s` | Wall-clock times on the tester's computer (unix seconds); `duration_s` excludes pauses. The end fields are null for an interrupted recording. |
| `interrupted` | True when the page closed before `stop()` and the session was recovered from storage. |
| `consent` | The object passed to `start()`, plus `accepted_at`. |
| `build`, `metadata` | As given to `createRecorder`. |
| `media` | `{ mime_type, width, height, fps, video_bits_per_second, audio_bits_per_second, microphone, pointer_composited }`. `width`/`height` are the recorded frame size. |
| `canvas` | The game canvas's pixel size at start, and `blank_at_start` (it read back empty at start, see Troubleshooting). |
| `segments` | `[{ index, t0_unix, end_unix, last_data_unix, has_audio, parts: [paths] }]`. `t0_unix` is the browser's `MediaRecorder` start event, `end_unix` its stop, `last_data_unix` when its last chunk arrived. |
| `pauses` | `[{ paused_at_unix, resumed_at_unix, stopped_while_paused? }]`. |
| `tracks` | `{ pointer: [paths], events: [paths], input: [paths] }` in order. Older bundles omit `input`. |
| `input` | Optional `{ key_policy: "game" \| "all" \| "off" }` for an opted-in input track. |
| `parts` | Every file except the manifest: `{ path, kind, bytes, sha256 }`. |
| `errors` | Notes from the recorder (microphone lost, canvas not drawable...). |

Pointer lines: `{ "t": unix seconds, "x", "y": position in the recorded frame's pixels, "b": buttons (1 left or touch/pen contact, 2 right, 4 middle), "type": "mouse" | "touch" | "pen", "nx", "ny": position relative to the canvas element (0..1) }`. Only the primary pointer is recorded. Positions outside the canvas are kept (they fall outside 0..1).

Event lines: `{ "t": unix seconds, "event": name, ...your data }`.

Input chunks have a `t,device,control,state` header. `t` is tester Unix time. The importer converts it to the joined recording clock in `input.csv`. A gamepad stick uses `dir=up`, `dir=up-right` and the other coarse directions, or `dir=center`. Buttons and keys use `down` and `up`. Use an importer that supports input parts for opted-in bundles.

Compatibility: readers refuse a `version` they do not know. New optional fields may be added within version 1; a change that old importers would misread gets a new version.

### Timing and coordinates

- The recorder copies the game canvas into a recording canvas of fixed size (fit inside `maxWidth`×`maxHeight`, never upscaled). If the game canvas later changes shape, it is letterboxed, and pointer positions are mapped through the same fit, so `x`, `y` always land on the recorded frame. CSS scaling and `devicePixelRatio` are accounted for, since positions are taken relative to the canvas element. Canvas `padding` is not supported (it shifts positions).
- Each pause ends a `MediaRecorder` segment. On import every segment is remuxed and the segments are joined end to end. Pointer samples, input and events are mapped from wall-clock time onto the joined timeline. Rows from pauses are dropped.
- With a microphone, browsers start a segment's media with a short pre-roll before the `start` event: measured 0.04 to 0.24 s, and about 2 s on the first microphone use of a browser session. The segment's end, however, matches the `stop` time within a frame. So when a segment's media is longer than its wall-clock span, the importer anchors it at its end (`session.json` → `recording.segments[].anchor`, `preroll_s`). An interrupted segment uses `last_data_unix` as its end.
- Measured accuracy after import (frames that paint the wall clock into the picture; a WebGL game drawing a marker under the pointer): frame times within 0.05 s of their true moment (under one frame at 15 FPS); the game's own pointer marker sits on the logged cursor (median 0.7 px) once the log is shifted by 0.02 to 0.04 s in Chrome and Edge, a constant lag of under half a frame at 15 FPS (about 12 to 18 px with the pointer moving at 400 px/s); clicks land on the game's click marks.

## Browsers and codecs

| Browser | Recording format | Status |
|---|---|---|
| Chrome 159 (Windows) | WebM VP8 + Opus | Tested headless: recording, WebGL with `preserveDrawingBuffer: false`, microphone (fake capture device playing speech), pause/resume, upload, outage and automatic resume, failure and retry, download, crash recovery, refused microphone, insecure page, a 30-minute session, import, transcription. |
| Edge 159 (Windows) | WebM VP8 + Opus | Tested headless: recording, pause/resume, upload, download, import, transcription. |
| Firefox (desktop) | WebM VP8 + Opus | Expected to work (same APIs); not tested. |
| Safari 14.1+ (macOS, iOS) | MP4 H.264 + AAC | Untested. The importer reads MP4 (`-f mov`) but Safari's fragmented MP4 chunks have not been tried. |
| Mobile browsers | | Untested. Touch input is recorded as pointer `type: "touch"` with button 1 while in contact. |

Requirements: `MediaRecorder`, `HTMLCanvasElement.captureStream`, `getUserMedia`, a secure context, and IndexedDB for crash recovery (memory otherwise). Real microphones (with permission prompts) were not tested in this automated run; the headless browsers used a fake capture device.

## Performance and limits

Measured in headless Chrome 159 on Windows (software WebGL), 720p-class frame (960×540), 15 FPS, 1.5 Mbps target:

| What | Measured |
|---|---|
| 30-minute session (one 10 s pause, pointer moving and clicking every 5 s, live upload on) | Recorded 1802 s in 2 segments, 1017 bundle files, 58 MB (about 1.9 MB per minute: the simple example scene stays far under the 1.5 Mbps target). |
| Page memory over those 30 minutes | JavaScript heap 1.1 to 2.1 MB throughout, no growth (60 samples). |
| Browser storage | Grows with the recording (60 MB at the end) until everything is sent, then deleted. |
| Network outage during recording | Live uploads pause after a file fails its retries and resume by themselves with the first chunk 30 s later; parts recorded meanwhile are sent then. In the 30-minute run (made before automatic resume existed, so uploads stayed paused after an outage at minute 2.5), `stop()` sent the 58 MB backlog to a local server in about 7 s. |
| Import of the 30-minute bundle on the developer machine | 62 s in total, including 47 s of local Whisper `large-v3-turbo` on a CUDA GPU; 34,739 pointer samples and 300 events aligned; the last click (29:59) lands on the game's click mark. |

- Memory stays flat during long sessions: chunks go to IndexedDB (or your storage) as they arrive; the page holds only the current chunk and a few seconds of pointer lines.
- Storage: the browser keeps the whole session in IndexedDB until every file has been sent (then it is deleted, unless `keepAfterUpload: true`) or the tester discards it. A downloaded session stays until discarded: offer a delete button (the example does). Expect up to about 11 MB per minute at 1.5 Mbps with busy content, less for simple scenes. Browsers cap IndexedDB at a share of free disk; on `storage-failed` the recorder continues in memory.
- The zip export is limited to 4 GiB (zip64 is not written); use `putFile` for longer sessions or a higher bitrate.
- The importer's default size cap is 8 GB (`--max-gb`).
- Not measured: CPU cost on real GPUs and low-end laptops, very long sessions (several hours), Firefox and Safari.

## Troubleshooting

- **The video is black or frozen, or `canvas.blank_at_start` is true.** The recorder copies the canvas each animation frame, after the game's own frame callback, which works with WebGL's default `preserveDrawingBuffer: false` in Chrome and Edge. If your game renders outside `requestAnimationFrame` (or the copy sees a cleared buffer), use `frameSource: "manual"` and call `recorder.captureFrame()` right after drawing, or create the context with `preserveDrawingBuffer: true`. `failOnBlankCanvas: true` makes `start()` refuse instead.
- **`canvas-tainted`.** Images, videos or fonts from another origin drawn without CORS make the canvas unreadable. Serve them with `Access-Control-Allow-Origin` and load them with `crossOrigin = "anonymous"`.
- **No microphone prompt.** The page is not https (`insecure-context`), the browser blocked the site (`microphone-denied`: the address-bar icon resets it), or `start()` was not called from a click.
- **The tab was closed mid-recording.** Call `listStoredSessions()` on the next visit; the recording up to the last chunk (5 s) is there.

## Versions

`RECORDER_VERSION` (in the module and in every manifest) follows semantic versioning; `BUNDLE_VERSION` is the bundle format. Pin the recorder to an afkmode commit: `afkmode talk web-recorder` prints the version and hashes of the copy that ships with your installed afkmode, whose importer reads its bundles. To take it from GitHub instead, use the file at a commit, for example `https://github.com/Swah/afkmode/blob/<commit>/point-and-talk/web/point-and-talk-recorder.js`, and check its SHA-256. Keep the recorder and your afkmode at versions that agree on `BUNDLE_VERSION`.
