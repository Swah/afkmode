// Example integration of the Point and Talk web recorder in a WebGL game. See ../README.md.
//
// The "game" is deliberately tiny: a WebGL canvas with moving shapes, a marker under the pointer and a square
// wherever you click (each click also becomes a game event). Everything about recording is in startExample():
// consent first, then start, pause/resume, stop, send (through your own storage) or download, retry and discard.

import { createRecorder, checkSupport, listStoredSessions, ERRORS } from "../point-and-talk-recorder.js";

// --- a minimal WebGL game ---------------------------------------------------------------------------------------

function startGame(canvas, onClick) {
  // preserveDrawingBuffer stays false (the default and the fastest): the recorder copes with it.
  const gl = canvas.getContext("webgl", { antialias: false });
  if (!gl) throw new Error("WebGL is not available in this browser.");
  const vs = `attribute vec2 p; uniform vec4 r; uniform vec2 size;
    void main() { vec2 px = r.xy + p * r.zw; gl_Position = vec4(px / size * 2.0 - 1.0, 0.0, 1.0);
                  gl_Position.y = -gl_Position.y; }`;
  const fs = `precision mediump float; uniform vec4 c; void main() { gl_FragColor = c; }`;
  const prog = gl.createProgram();
  for (const [type, src] of [[gl.VERTEX_SHADER, vs], [gl.FRAGMENT_SHADER, fs]]) {
    const sh = gl.createShader(type);
    gl.shaderSource(sh, src);
    gl.compileShader(sh);
    gl.attachShader(prog, sh);
  }
  gl.linkProgram(prog);
  gl.useProgram(prog);
  gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
  gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([0, 0, 1, 0, 0, 1, 1, 1]), gl.STATIC_DRAW);
  const loc = gl.getAttribLocation(prog, "p");
  gl.enableVertexAttribArray(loc);
  gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
  const u = { r: gl.getUniformLocation(prog, "r"), c: gl.getUniformLocation(prog, "c"),
              size: gl.getUniformLocation(prog, "size") };
  const rect = (x, y, w, h, color) => {
    gl.uniform4f(u.r, x, y, w, h);
    gl.uniform4f(u.c, ...color);
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
  };

  const state = { pointer: null, marks: [] };
  const toCanvas = (e) => {
    const b = canvas.getBoundingClientRect();
    return { x: (e.clientX - b.left) * canvas.width / b.width, y: (e.clientY - b.top) * canvas.height / b.height };
  };
  canvas.addEventListener("pointermove", (e) => { state.pointer = toCanvas(e); });
  canvas.addEventListener("pointerleave", () => { state.pointer = null; });
  canvas.addEventListener("pointerdown", (e) => {
    const p = toCanvas(e);
    state.marks.push({ ...p, at: performance.now() });
    onClick(p);
  });

  const resize = () => {
    const dpr = window.devicePixelRatio || 1;
    const w = Math.round(canvas.clientWidth * dpr), h = Math.round(canvas.clientHeight * dpr);
    if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
  };
  const frame = (now) => {
    requestAnimationFrame(frame);
    resize();
    const W = canvas.width, H = canvas.height, s = Math.max(1, W / 640);
    gl.viewport(0, 0, W, H);
    gl.uniform2f(u.size, W, H);
    const hue = (now / 8000) % 1;
    gl.clearColor(0.08 + 0.05 * Math.sin(hue * 6.28), 0.1, 0.16, 1);
    gl.clear(gl.COLOR_BUFFER_BIT);
    for (let i = 0; i < 6; i++) {
      const a = now / 1000 * (0.5 + i * 0.1) + i;
      rect(W / 2 + Math.cos(a) * W * 0.3 - 20 * s, H / 2 + Math.sin(a * 1.3) * H * 0.3 - 20 * s, 40 * s, 40 * s,
           [0.3 + i * 0.1, 0.6, 1 - i * 0.12, 1]);
    }
    // A seconds counter as a row of bars, so a frame's time can be read from the picture alone.
    const secs = Math.floor(now / 1000) % 60;
    for (let i = 0; i < 6; i++) {
      rect(10 * s + i * 14 * s, H - 20 * s, 10 * s, 10 * s, (secs >> i) & 1 ? [1, 1, 1, 1] : [0.25, 0.25, 0.25, 1]);
    }
    state.marks = state.marks.filter((m) => now - m.at < 3000);
    for (const m of state.marks) rect(m.x - 12 * s, m.y - 12 * s, 24 * s, 24 * s, [0, 1, 1, 1]);
    if (state.pointer) rect(state.pointer.x - 6 * s, state.pointer.y - 6 * s, 12 * s, 12 * s, [1, 0, 1, 1]);
  };
  requestAnimationFrame(frame);
}

// --- the recording UI ---------------------------------------------------------------------------------------------

/**
 * options.putFile: your upload hook (see README). Without it the example offers only the local download.
 * options.build: the build metadata to store in the bundle.
 */
export function startExample(options = {}) {
  const $ = (id) => document.getElementById(id);
  const canvas = $("game");
  let recorder = null, finished = null, uploadWarning = false;

  startGame(canvas, (p) => recorder && recorder.event("click", { x: Math.round(p.x), y: Math.round(p.y) }));

  const show = (id, on) => { $(id).hidden = !on; };
  const say = (text, error = false) => { $("message").textContent = text; $("message").className = error ? "error" : ""; };
  const fmt = (ms) => `${Math.floor(ms / 60000)}:${String(Math.floor(ms / 1000) % 60).padStart(2, "0")}`;

  const support = checkSupport();
  if (!support.ok) {
    say(`Recording is not available here: ${support.reason}`, true);
    $("agree").disabled = true;
  }
  $("agree").addEventListener("change", () => { $("start").disabled = !$("agree").checked; });

  const makeRecorder = () => createRecorder({
    canvas,
    build: options.build || { version: "example-1", commit: null },
    metadata: { page: "point-and-talk example" },
    putFile: options.putFile || null,
    onStatus: (s) => {
      $("state").textContent = s.state === "recording" ? `REC ${fmt(s.elapsedMs)}`
        : s.state === "paused" ? `PAUSED ${fmt(s.elapsedMs)} (nothing is being recorded)` : s.state;
      $("state").className = s.state;
      if (s.pendingUploads) $("uploads").textContent = `${s.uploadedParts} part(s) sent, ${s.pendingUploads} waiting`;
      if (uploadWarning && !s.error) { uploadWarning = false; say("Sending works again."); }
    },
    onError: (err) => { uploadWarning = err.code === ERRORS.UPLOAD_FAILED; say(err.message, true); },
  });
  setInterval(() => {
    if (recorder && recorder.state === "recording") $("state").textContent = `REC ${fmt(recorder.elapsedMs)}`;
  }, 500);

  $("start").addEventListener("click", async () => {
    say("");
    recorder = makeRecorder();
    try {
      // Called from the click: the browser asks for the microphone now, and only now.
      await recorder.start({ consent: { accepted: true, version: "example-consent-1" } });
      show("consent", false); show("controls", true); show("after", false);
    } catch (err) {
      const hint = err.code === ERRORS.MIC_DENIED ? " You can still play; recording needs the microphone." : "";
      say(err.message + hint, true);
      recorder = null;
    }
  });
  $("pause").addEventListener("click", async () => {
    if (recorder.state === "recording") { await recorder.pause(); $("pause").textContent = "Resume"; }
    else if (recorder.state === "paused") {
      try { await recorder.resume(); $("pause").textContent = "Pause"; } catch (err) { say(err.message, true); }
    }
  });
  $("stop").addEventListener("click", async () => {
    finished = await recorder.stop();
    show("controls", false);
    const failed = recorder.status.failedUploads;
    if (options.putFile && !failed) {          // all sent; the browser's copy is already deleted
      show("consent", true);
      say("Recording sent to the developer. Thank you!");
      return;
    }
    show("after", true);
    $("send").hidden = !options.putFile;
    say(options.putFile ? "Some parts could not be sent. Try Send again later, or Download the recording."
      : "Recording finished. Download it and send the file to the developer.", !!options.putFile);
  });
  $("discard").addEventListener("click", async () => {
    await recorder.discard();
    show("controls", false); show("consent", true);
    say("Recording discarded: nothing was kept.");
  });
  $("send").addEventListener("click", async () => {
    const r = await finished.uploadPending();
    if (!r.failed) { show("after", false); show("consent", true); }
    say(r.failed ? `${r.failed} file(s) not sent yet (${r.error}). Try again later or Download the recording.`
      : "Sent. Thank you!", !!r.failed);
  });
  $("download").addEventListener("click", async () => {
    try { say(`Saved ${await finished.download()}. Send this file to the developer.`); } catch (err) { say(err.message, true); }
  });
  $("drop").addEventListener("click", async () => {
    await finished.discard();
    show("after", false); show("consent", true);
    say("Recording deleted from this browser.");
  });

  // A recording interrupted by a crash or a closed tab is still in browser storage: offer to keep or delete it.
  listStoredSessions({ putFile: options.putFile }).then((stored) => {
    const left = stored.filter((s) => s.record.state !== "uploaded");
    if (!left.length) return;
    finished = left[0];
    show("after", true);
    $("send").hidden = !options.putFile;
    say(`A recording from ${finished.manifest.started_at} was not finished${finished.manifest.interrupted
      ? " (the page closed while recording)" : ""}. Send or download it, or delete it.`);
  });
  return { getRecorder: () => recorder, getFinished: () => finished };
}
