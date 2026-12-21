// A real browser (headless Google Chrome, fresh incognito context: no cookies,
// no account) opens a share link, loads the video, plays it, and seeks. Then
// the link is revoked and the same page must stop working.
//   node test/browser-playback.mjs [--screenshot out.png]      (from share-server/)
// Skips (exit 0) when Chrome or ffmpeg isn't installed.
import { pbkdf2Sync } from "node:crypto";
import { spawn, execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync, mkdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import assert from "node:assert/strict";
import { ROOT, startServer } from "./server.mjs";

const CHROME = process.env.CHROME_BIN || "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const shotArg = process.argv.indexOf("--screenshot");
const SHOT = shotArg > 0 ? process.argv[shotArg + 1] : null;
if (!existsSync(CHROME)) { console.log("SKIP: Google Chrome not found (set CHROME_BIN)"); process.exit(0); }
try { execFileSync("ffmpeg", ["-version"], { stdio: "ignore" }); } catch { console.log("SKIP: ffmpeg not found"); process.exit(0); }

// 10 s H.264/AAC with a visible clock, keyframe every second.
const FIX = join(ROOT, "test", ".fixtures");
mkdirSync(FIX, { recursive: true });
const clip = join(FIX, "seek.mp4");
if (!existsSync(clip)) {
  execFileSync("ffmpeg", ["-y", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30",
    "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "10", "-c:v", "libx264", "-g", "30",
    "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart", clip]);
}
const bytes = readFileSync(clip);

const srv = await startServer({ registrationCode: null, vars: { REGISTRATION_MODE: "open", PART_SIZE_MB: String(5 * 1024 * 1024 / 1e6) } });
let chrome, profile, exitCode = 1;
try {
  // Upload like the app does.
  const reg = await (await fetch(`${srv.origin}/api/register`, { method: "POST", headers: { "Content-Type": "application/json" }, body: "{}" })).json();
  const auth = { Authorization: `Bearer ${reg.token}` };
  const clientRef = crypto.randomUUID();
  const proof = pbkdf2Sync("Test recording 🔐", "MangoLoom/v2/" + clientRef, 600000, 32, "sha256").toString("hex");
  const video = await (await fetch(`${srv.origin}/api/videos`, { method: "POST", headers: { ...auth, "Content-Type": "application/json" },
    body: JSON.stringify({ clientRef, proof, ttlSeconds: 3600, title: "Browser test", sizeBytes: bytes.length, contentType: "video/mp4", durationSeconds: 10 }) })).json();
  for (let n = 1; n <= video.partCount; n++) {
    const r = await fetch(`${srv.origin}/api/videos/${video.id}/parts/${n}`, { method: "PUT", headers: auth,
      body: bytes.subarray((n - 1) * video.partSizeBytes, n * video.partSizeBytes) });
    assert.equal(r.status, 200);
  }
  assert.equal((await fetch(`${srv.origin}/api/videos/${video.id}/complete`, { method: "POST", headers: auth })).status, 200);

  // Headless Chrome, throwaway profile, new incognito browser context.
  profile = mkdtempSync(join(tmpdir(), "mango-chrome-"));
  chrome = spawn(CHROME, ["--headless=new", `--user-data-dir=${profile}`, "--remote-debugging-port=0", "--no-first-run",
    "--no-default-browser-check", "--disable-extensions", "--mute-audio", "--autoplay-policy=no-user-gesture-required", "about:blank"],
    { stdio: ["ignore", "ignore", "pipe"] });
  const wsURL = await new Promise((resolve, reject) => {
    let buf = "";
    const t = setTimeout(() => reject(new Error("Chrome didn't start")), 20000);
    chrome.stderr.on("data", (d) => {
      buf += d;
      const m = buf.match(/DevTools listening on (ws:\/\/\S+)/);
      if (m) { clearTimeout(t); resolve(m[1]); }
    });
  });
  const cdp = await connect(wsURL);
  const { browserContextId } = await cdp.send("Target.createBrowserContext", {});   // incognito-like
  const { targetId } = await cdp.send("Target.createTarget", { url: "about:blank", browserContextId });
  const { sessionId } = await cdp.send("Target.attachToTarget", { targetId, flatten: true });
  const page = (method, params = {}) => cdp.send(method, params, sessionId);
  const responses = [];
  cdp.on("Network.responseReceived", (p, sid) => { if (sid === sessionId) responses.push(p.response); });
  await page("Network.enable");
  await page("Page.enable");
  const loaded = cdp.once("Page.loadEventFired", sessionId);
  await page("Page.navigate", { url: video.url });
  await loaded;
  const evaluate = async (expression) => {
    const r = await page("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true, userGesture: true });
    if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
    return r.result.value;
  };

  assert.equal(await evaluate('!!document.querySelector("video")'), false);
  const unlocked = cdp.once("Page.loadEventFired", sessionId);
  await evaluate('document.querySelector("input").value="Test recording 🔐";document.querySelector("button").click()');
  await Promise.race([unlocked, new Promise((_,reject) => setTimeout(() => reject(new Error("Unlock failed")), 12000))]);
  const doc = await evaluate(`({ cookies: document.cookie, label: document.body.innerText, title: document.title })`);
  assert.equal(doc.cookies, "", "session is HttpOnly");
  assert.match(doc.label, /Password protected/);

  const meta = await evaluate(`new Promise((resolve, reject) => {
    const v = document.querySelector("video");
    const done = () => resolve({ duration: v.duration, w: v.videoWidth, h: v.videoHeight, src: v.currentSrc });
    if (v.readyState >= 1) done(); else { v.addEventListener("loadedmetadata", done, { once: true }); v.addEventListener("error", () => reject(new Error("video error " + v.error?.code)), { once: true }); }
    setTimeout(() => reject(new Error("no metadata")), 15000);
  })`);
  console.log("metadata:", JSON.stringify({ ...meta, src: meta.src.replace(/s=[^&]+/, "s=…") }));
  assert.ok(Math.abs(meta.duration - 10) < 0.2, `duration ${meta.duration}`);
  assert.equal(meta.w, 1280);

  const played = await evaluate(`(async () => {
    const v = document.querySelector("video"); v.muted = true;
    await v.play();
    const t0 = performance.now();
    while (v.currentTime < 1.5 && performance.now() - t0 < 15000) await new Promise((r) => setTimeout(r, 100));
    const t = v.currentTime; v.pause(); return t;
  })()`);
  console.log("played to", played.toFixed(2), "s");
  assert.ok(played >= 1.5, "playback advanced past 1.5 s");

  const seek = await evaluate(`new Promise((resolve, reject) => {
    const v = document.querySelector("video");
    v.addEventListener("seeked", () => {
      const poll = () => v.readyState >= 2 ? resolve({ t: v.currentTime, readyState: v.readyState }) : setTimeout(poll, 50);
      poll();
    }, { once: true });
    v.currentTime = 7.5;
    setTimeout(() => reject(new Error("seek timed out")), 15000);
  })`);
  console.log("seeked:", JSON.stringify(seek));
  assert.ok(Math.abs(seek.t - 7.5) < 0.3, "seeked near 7.5 s");
  assert.ok(seek.readyState >= 2, "frame available after seek");

  const media = responses.filter((r) => new URL(r.url).pathname.startsWith("/m/"));
  console.log("media responses:", media.map((r) => r.status).join(","));
  assert.ok(media.length > 0 && media.every((r) => r.status === 206 || r.status === 200), "media served");
  assert.ok(media.some((r) => r.status === 206), "range requests (206) used for seeking");
  assert.ok(media.every((r) => /no-store/.test(r.headers["cache-control"] || r.headers["Cache-Control"] || "")), "media not cacheable");

  if (SHOT) {
    await evaluate(`new Promise((r) => { const v = document.querySelector("video"); v.addEventListener("seeked", () => setTimeout(r, 300), { once: true }); v.currentTime = 3; })`);
    const { data } = await page("Page.captureScreenshot", { format: "png" });
    writeFileSync(SHOT, Buffer.from(data, "base64"));
    console.log("screenshot:", SHOT);
  }

  // Revoke → the open page's player can't fetch any more, and a reload is 410.
  assert.equal((await fetch(`${srv.origin}/api/videos/${video.id}`, { method: "DELETE", headers: auth })).status, 200);
  const afterRevoke = await evaluate(`fetch(document.querySelector("video").currentSrc, { headers: { Range: "bytes=0-99" } }).then((r) => r.status)`);
  assert.equal(afterRevoke, 410, "still-valid signed media URL stops working after revoke");
  const reloaded = cdp.once("Page.loadEventFired", sessionId);
  await page("Page.reload", { ignoreCache: true });
  await reloaded;
  const gone = await evaluate(`({ text: document.body.innerText, hasVideo: !!document.querySelector("video") })`);
  assert.equal(gone.hasVideo, false);
  console.log("after revoke:", gone.text.split("\n")[0]);
  const status = responses.filter((r) => new URL(r.url).pathname.startsWith("/v/")).map((r) => r.status);
  assert.equal(status.at(-1), 410);

  await cdp.send("Target.disposeBrowserContext", { browserContextId });
  cdp.close();
  console.log("PASS: incognito Chrome watched, played and seeked the shared video; revoke stopped it");
  exitCode = 0;
} catch (e) {
  console.error("FAIL:", e?.stack || e);
} finally {
  if (chrome && chrome.exitCode === null) {
    const exited = new Promise((r) => chrome.once("exit", r));
    chrome.kill();
    await Promise.race([exited, new Promise((r) => setTimeout(r, 5000))]);
  }
  await srv.stop();
  if (profile) { try { rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }); } catch {} }
}
process.exit(exitCode);

/** Minimal CDP client over Node's built-in WebSocket. */
async function connect(url) {
  const ws = new WebSocket(url);
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = () => rej(new Error("CDP connect failed")); });
  let id = 0;
  const pending = new Map();
  const listeners = [];
  ws.onmessage = (ev) => {
    const msg = JSON.parse(String(ev.data));
    if (msg.id && pending.has(msg.id)) {
      const { resolve, reject } = pending.get(msg.id); pending.delete(msg.id);
      msg.error ? reject(new Error(`${msg.error.message}`)) : resolve(msg.result);
    } else if (msg.method) {
      for (const l of [...listeners]) if (l.method === msg.method) l.fn(msg.params, msg.sessionId);
    }
  };
  return {
    send(method, params = {}, sessionId) {
      const m = ++id;
      ws.send(JSON.stringify({ id: m, method, params, ...(sessionId ? { sessionId } : {}) }));
      return new Promise((resolve, reject) => pending.set(m, { resolve, reject }));
    },
    on(method, fn) { listeners.push({ method, fn }); },
    once(method, sessionId) {
      return new Promise((resolve) => {
        const l = { method, fn: (p, sid) => { if (!sessionId || sid === sessionId) { listeners.splice(listeners.indexOf(l), 1); resolve(p); } } };
        listeners.push(l);
      });
    },
    close() { ws.close(); },
  };
}
