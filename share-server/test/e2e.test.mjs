// End-to-end tests for the share server, run against a real local Worker
// (wrangler dev + miniflare R2/D1). No network, no Cloudflare account.
//
//   npm test                     (needs ffmpeg for the fixtures)
//   SHARE_TEST_VERBOSE=1 npm test
import { test, before, after, describe } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync } from "node:fs";
import { request as httpRequest } from "node:http";
import { join } from "node:path";
import { ROOT, startServer, storageObjectExists } from "./server.mjs";

const MiB = 1024 * 1024;
const PART = 5 * MiB;
const FIX = join(ROOT, "test", ".fixtures");

/** ~13 MB H.264/AAC MP4 → 3 upload parts at 5 MiB. Cached between runs. */
function fixture(name, args) {
  mkdirSync(FIX, { recursive: true });
  const out = join(FIX, name);
  if (!existsSync(out)) execFileSync("ffmpeg", ["-y", "-loglevel", "error", ...args, out]);
  return readFileSync(out);
}
const bigMP4 = () => fixture("big.mp4", ["-f", "lavfi", "-i", "testsrc2=size=1280x720:rate=30", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000",
  "-t", "12", "-vf", "noise=alls=40:allf=t", "-c:v", "libx264", "-b:v", "9M", "-maxrate", "9M", "-bufsize", "18M", "-pix_fmt", "yuv420p",
  "-c:a", "aac", "-movflags", "+faststart"]);
const smallMP4 = () => fixture("small.mp4", ["-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30", "-f", "lavfi", "-i", "sine=frequency=330:sample_rate=48000",
  "-t", "3", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart"]);
const quickTimeMOV = () => fixture("clip.mov", ["-f", "lavfi", "-i", "testsrc2=size=320x240:rate=30", "-t", "1", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-f", "mov"]);

const TITLE = "<script>alert(1)</script> Demo";
const sha = (b) => createHash("sha256").update(b).digest("hex");

const proof = "a".repeat(64);
const unlock = (url, key = proof) => fetch(url, {
  method: "POST", headers: {Origin: new URL(url).origin, "Content-Type": "application/json"},
  body: JSON.stringify({proof:key}),
});
async function viewer(url) {
  const res = await unlock(url);
  assert.equal(res.status, 204);
  const cookie = res.headers.get("set-cookie");
  assert.match(cookie, /HttpOnly; SameSite=Strict/);
  return (url, options = {}) => fetch(url, {...options, headers:{...options.headers, Cookie:cookie.split(";")[0]}});
}

function client(origin, token) {
  const h = (extra = {}) => ({ ...(token ? { Authorization: `Bearer ${token}` } : {}), ...extra });
  return {
    get: (p) => fetch(origin + p, { headers: h() }),
    del: (p) => fetch(origin + p, { method: "DELETE", headers: h() }),
    post: (p, body) => fetch(origin + p, { method: "POST", headers: h({ "Content-Type": "application/json" }), body: JSON.stringify(p === "/api/videos" ? {proof, ttlSeconds: 3600, ...body} : body ?? {}) }),
    put: (p, bytes) => fetch(origin + p, { method: "PUT", headers: h({ "Content-Type": "application/octet-stream" }), body: bytes }),
  };
}

async function register(origin, code) {
  const r = await client(origin).post("/api/register", code === undefined ? {} : { code });
  assert.equal(r.status, 201);
  const j = await r.json();
  assert.match(j.token, /^[a-f0-9]{64}$/);
  return client(origin, j.token);
}

async function uploadAll(api, video, bytes) {
  for (let n = 1; n <= video.partCount; n++) {
    const r = await api.put(`/api/videos/${video.id}/parts/${n}`, bytes.subarray((n - 1) * video.partSizeBytes, n * video.partSizeBytes));
    assert.equal(r.status, 200, `part ${n}: ${await r.text()}`);
  }
  const done = await api.post(`/api/videos/${video.id}/complete`);
  return done;
}

/** Send a part but cut the connection halfway — like Wi-Fi dropping mid-upload. */
function abortedPut(origin, token, path, bytes) {
  return new Promise((resolve) => {
    const u = new URL(origin + path);
    const req = httpRequest({ host: u.hostname, port: u.port, path: u.pathname, method: "PUT",
      headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/octet-stream", "Content-Length": bytes.length } });
    req.on("error", () => resolve("aborted"));
    req.on("response", (res) => { res.resume(); resolve(res.statusCode); });
    req.write(bytes.subarray(0, Math.floor(bytes.length / 2)), () => setTimeout(() => req.destroy(), 150));
  });
}

const signedSrc = (html) => {
  const m = html.match(/<video[^>]*src="([^"]+)"/);
  assert.ok(m, "player page has a video src");
  return m[1].replace(/&amp;/g, "&");
};

describe("share server (limits, upload, playback, revoke)", () => {
  let srv, A, B, tokenA;
  before(async () => {
    srv = await startServer({ vars: {
      PART_SIZE_MB: String(PART / 1e6), MAX_UPLOAD_MB: "40", MAX_VIDEOS_PER_UPLOADER: "3",
      MAX_STORAGE_MB_PER_UPLOADER: "20", TOTAL_STORAGE_LIMIT_MB: "35", REGISTRATION_MODE: "code",
    } });
  });
  after(async () => { await srv?.stop(); });

  let video, big, src, watch;

  test("config is public and reports enforced limits", async () => {
    const r = await fetch(`${srv.origin}/api/config`);
    const c = await r.json();
    assert.equal(c.partSizeBytes, PART);
    assert.equal(c.maxUploadBytes, 40e6);
    assert.equal(c.registration, "code");
    assert.equal(c.privateLinks, true);
  });

  test("registration needs the invite code; tokens are required for the API", async () => {
    assert.equal((await client(srv.origin).post("/api/register", {})).status, 403);
    assert.equal((await client(srv.origin).post("/api/register", { code: "wrong" })).status, 403);
    const r = await client(srv.origin).post("/api/register", { code: srv.registrationCode });
    assert.equal(r.status, 201);
    tokenA = (await r.json()).token;
    A = client(srv.origin, tokenA);
    B = await register(srv.origin, srv.registrationCode);
    assert.equal((await client(srv.origin).get("/api/videos")).status, 401);
    assert.equal((await client(srv.origin, "f".repeat(64)).get("/api/videos")).status, 401);
  });

  test("uploads are validated server-side", async () => {
    const base = { clientRef: "11111111-aaaa-bbbb-cccc-000000000000", title: "x", sizeBytes: 1000, contentType: "video/mp4" };
    assert.equal((await A.post("/api/videos", { ...base, contentType: "video/quicktime" })).status, 415);
    assert.equal((await A.post("/api/videos", { ...base, sizeBytes: 0 })).status, 400);
    assert.equal((await A.post("/api/videos", { ...base, sizeBytes: 1.5 })).status, 400);
    assert.equal((await A.post("/api/videos", { ...base, clientRef: "../../x" })).status, 400);
    for (const bad of [{proof:undefined}, {proof:"bad"}, {ttlSeconds:0}, {ttlSeconds:31 * 86400}]) {
      assert.equal((await A.post("/api/videos", {...base, ...bad})).status, 400);
    }
    const tooBig = await A.post("/api/videos", { ...base, sizeBytes: 41e6 });
    assert.equal(tooBig.status, 413);
    assert.match((await tooBig.json()).message, /share limit is 40 MB/);
  });

  test("create is idempotent on clientRef (retry never makes a second link)", async () => {
    big = bigMP4();
    assert.ok(big.length > 2 * PART, `fixture should span 3 parts, is ${big.length}`);
    const body = { clientRef: "aaaaaaaa-1111-2222-3333-444444444444", title: TITLE, sizeBytes: big.length, contentType: "video/mp4", durationSeconds: 12 };
    const r1 = await A.post("/api/videos", body);
    assert.equal(r1.status, 201);
    video = await r1.json();
    assert.equal(video.status, "uploading");
    assert.equal(video.partCount, 3);
    assert.deepEqual(video.receivedParts, []);
    const r2 = await A.post("/api/videos", body);
    assert.equal(r2.status, 200);
    const again = await r2.json();
    assert.equal(again.id, video.id);
    assert.equal(again.url, video.url);
    // Not watchable before it's complete.
    assert.equal((await fetch(video.url)).status, 404);
  });

  test("a dropped part is not recorded; resume reports exactly what's missing", async () => {
    const p1 = await A.put(`/api/videos/${video.id}/parts/1`, big.subarray(0, PART));
    assert.equal(p1.status, 200);
    // Wrong size is refused.
    assert.equal((await A.put(`/api/videos/${video.id}/parts/2`, big.subarray(PART, PART + 1000))).status, 400);
    // Connection dies halfway through part 2.
    await abortedPut(srv.origin, tokenA, `/api/videos/${video.id}/parts/2`, big.subarray(PART, 2 * PART));
    await new Promise((r) => setTimeout(r, 300));
    const resumed = await (await A.post("/api/videos", { clientRef: video.clientRef, title: TITLE, sizeBytes: big.length, contentType: "video/mp4" })).json();
    assert.equal(resumed.id, video.id);
    assert.deepEqual(resumed.receivedParts, [1]);
    const early = await A.post(`/api/videos/${video.id}/complete`);
    assert.equal(early.status, 409);
    assert.deepEqual((await early.json()).missingParts, [2, 3]);
  });

  test("restart (re-encoded file) drops old parts but keeps the same link", async () => {
    const SZ = PART + 100_000;   // 2 parts; fits next to the 13.5 MB upload under the 20 MB quota
    const created = await A.post("/api/videos", { clientRef: "ffffffff-0000-0000-0000-000000000001", title: "r", sizeBytes: SZ, contentType: "video/mp4" });
    const other = await created.json();
    assert.equal(created.status, 201, JSON.stringify(other));
    assert.equal((await A.put(`/api/videos/${other.id}/parts/2`, Buffer.alloc(SZ - PART))).status, 200);
    const again = await (await A.post("/api/videos", { clientRef: other.clientRef, title: "r", sizeBytes: SZ, contentType: "video/mp4" })).json();
    assert.deepEqual(again.receivedParts, [2]);
    const restarted = await (await A.post("/api/videos", { clientRef: other.clientRef, title: "r", sizeBytes: SZ, contentType: "video/mp4", restart: true })).json();
    assert.deepEqual(restarted.receivedParts, []);
    assert.equal(restarted.url, other.url);
    assert.equal((await A.del(`/api/videos/${other.id}`)).status, 200);
  });

  test("finishing the upload makes one ready link", async () => {
    for (const n of [2, 3]) {
      const r = await A.put(`/api/videos/${video.id}/parts/${n}`, big.subarray((n - 1) * PART, n * PART));
      assert.equal(r.status, 200);
    }
    const done = await A.post(`/api/videos/${video.id}/complete`);
    assert.equal(done.status, 200);
    const ready = await done.json();
    assert.equal(ready.status, "ready");
    assert.equal(ready.url, video.url);
    assert.equal(ready.passwordProtected, true);
    assert.equal(Date.parse(ready.expiresAt) - Date.parse(ready.readyAt), 3600000);
    assert.ok(!JSON.stringify(ready).includes(proof));
    // Completing / creating again returns the same link.
    assert.equal((await (await A.post(`/api/videos/${video.id}/complete`)).json()).url, video.url);
    assert.equal((await (await A.post("/api/videos", { clientRef: video.clientRef, title: TITLE, sizeBytes: big.length, contentType: "video/mp4" })).json()).url, video.url);
    const list = (await (await A.get("/api/videos")).json()).videos;
    assert.equal(list.filter((v) => v.status === "ready").length, 1);
    // The revoked restart-test video stays listed as a tombstone (title cleared, no file).
    assert.ok(list.filter((v) => v.status !== "ready").every((v) => v.status === "revoked" && v.title === ""));
  });

  test("other uploaders can't see, upload to, or revoke it", async () => {
    assert.equal((await B.get(`/api/videos/${video.id}`)).status, 404);
    assert.equal((await B.del(`/api/videos/${video.id}`)).status, 404);
    assert.equal((await B.put(`/api/videos/${video.id}/parts/1`, big.subarray(0, PART))).status, 404);
    assert.equal((await (await B.get("/api/videos")).json()).videos.length, 0);
  });

  test("the link alone reveals neither the title nor playback", async () => {
    const gate = await (await fetch(video.url)).text();
    assert.match(gate, /Private recording/);
    assert.doesNotMatch(gate, /Demo|<video|\/m\//);
    assert.equal((await unlock(video.url, "b".repeat(64))).status, 403);
    assert.equal((await fetch(video.url.replace("/v/","/api/play/"))).status, 403);
    watch = await viewer(video.url);
    const r = await watch(video.url);
    assert.equal(r.status, 200);
    assert.match(r.headers.get("content-security-policy"), /default-src 'none'/);
    assert.match(r.headers.get("x-robots-tag"), /noindex/);
    assert.equal(r.headers.get("cache-control"), "no-store");
    assert.equal(r.headers.get("referrer-policy"), "no-referrer");
    const html = await r.text();
    assert.match(html, /Password protected · Expires/);
    assert.ok(!html.includes("<script>alert(1)"), "title must be HTML-escaped");
    assert.ok(html.includes("&lt;script&gt;alert(1)&lt;/script&gt; Demo"));
    src = signedSrc(html);
    assert.equal((await fetch(src)).status, 403, "forwarded signed URL needs a session");
    assert.equal((await fetch(src, {method:"HEAD"})).status, 403);
    assert.equal((await fetch(src, {headers:{Range:"bytes=0-10"}})).status, 403);
    const robots = await (await fetch(`${srv.origin}/robots.txt`)).text();
    assert.match(robots, /Disallow: \//);
    const landing = await (await fetch(`${srv.origin}/`)).text();
    assert.ok(!landing.includes(new URL(video.url).pathname), "nothing is listed");
  });

  test("media streams with byte ranges (seeking) and matches the upload exactly", async () => {
    const full = await watch(src);
    assert.equal(full.status, 200);
    assert.equal(full.headers.get("content-type"), "video/mp4");
    assert.equal(full.headers.get("accept-ranges"), "bytes");
    assert.equal(Number(full.headers.get("content-length")), big.length);
    assert.match(full.headers.get("cache-control"), /no-store/);
    assert.equal(sha(Buffer.from(await full.arrayBuffer())), sha(big));

    const head = await watch(src, { headers: { Range: "bytes=0-99" } });
    assert.equal(head.status, 206);
    assert.equal(head.headers.get("content-range"), `bytes 0-99/${big.length}`);
    assert.deepEqual(Buffer.from(await head.arrayBuffer()), big.subarray(0, 100));

    const seek = big.length - 1_000_000; // a jump near the end, spanning parts 2→3
    const mid = await watch(src, { headers: { Range: `bytes=${seek}-` } });
    assert.equal(mid.status, 206);
    assert.equal(mid.headers.get("content-range"), `bytes ${seek}-${big.length - 1}/${big.length}`);
    assert.equal(sha(Buffer.from(await mid.arrayBuffer())), sha(big.subarray(seek)));

    const across = await watch(src, { headers: { Range: `bytes=${PART - 10}-${PART + 9}` } });
    assert.deepEqual(Buffer.from(await across.arrayBuffer()), big.subarray(PART - 10, PART + 10));

    const suffix = await watch(src, { headers: { Range: "bytes=-500" } });
    assert.equal(suffix.status, 206);
    assert.deepEqual(Buffer.from(await suffix.arrayBuffer()), big.subarray(big.length - 500));

    assert.equal((await watch(src, { headers: { Range: `bytes=${big.length}-` } })).status, 416);
    const h = await watch(src, { method: "HEAD" });
    assert.equal(h.status, 200);
    assert.equal(Number(h.headers.get("content-length")), big.length);
  });

  test("media URLs must be signed and unexpired", async () => {
    const u = new URL(src);
    const s = u.searchParams.get("s");
    const bad = new URL(src); bad.searchParams.set("s", (s[0] === "A" ? "B" : "A") + s.slice(1));
    assert.equal((await watch(bad)).status, 403);
    const past = new URL(src); past.searchParams.set("e", String(Math.floor(Date.now() / 1000) - 5));
    assert.equal((await watch(past)).status, 403);
    const far = new URL(src); far.searchParams.set("e", String(Math.floor(Date.now() / 1000) + 86_400));
    assert.equal((await watch(far)).status, 403);
    assert.equal((await watch(`${u.origin}${u.pathname}`)).status, 403);
    const fresh = await (await watch(`${srv.origin}/api/play${new URL(video.url).pathname.slice(2)}`)).json();
    assert.equal((await watch(fresh.src, { headers: { Range: "bytes=0-9" } })).status, 206);
  });

  test("QuickTime / non-MP4 uploads are rejected and deleted", async () => {
    const mov = quickTimeMOV();
    const v = await (await A.post("/api/videos", { clientRef: "bbbbbbbb-0000-0000-0000-000000000001", title: "mov", sizeBytes: mov.length, contentType: "video/mp4" })).json();
    const done = await uploadAll(A, v, mov);
    assert.equal(done.status, 422);
    assert.equal((await (await A.get(`/api/videos/${v.id}`)).json()).status, "rejected");
    assert.equal((await fetch(v.url)).status, 404);
    assert.equal(storageObjectExists(srv.persist, `videos/${v.id}.mp4`), false);
  });

  test("quotas: links per uploader, storage per uploader, total storage", async () => {
    const mk = (api, ref, size) => api.post("/api/videos", { clientRef: ref, title: "q", sizeBytes: size, contentType: "video/mp4" });
    assert.equal((await mk(A, "cccccccc-0000-0000-0000-000000000002", 1e6)).status, 201);
    assert.equal((await mk(A, "cccccccc-0000-0000-0000-000000000003", 1e6)).status, 201);
    const fourth = await mk(A, "cccccccc-0000-0000-0000-000000000004", 1e6);
    assert.equal(fourth.status, 429);
    assert.match((await fourth.json()).message, /Revoke one/);
    assert.equal((await mk(B, "dddddddd-0000-0000-0000-000000000001", 15e6)).status, 201);
    const over = await mk(B, "dddddddd-0000-0000-0000-000000000002", 10e6);
    assert.equal(over.status, 507);
    assert.equal((await over.json()).error, "quota_exceeded");
    const full = await mk(B, "dddddddd-0000-0000-0000-000000000003", 5e6);
    assert.equal(full.status, 507);
    assert.equal((await full.json()).error, "server_full");
  });

  test("limits repeated unsuccessful attempts", async () => {
    let response;
    for (let i = 0; i < 11; i++) response = await unlock(video.url, "f".repeat(64));
    assert.equal(response.status, 429);
    assert.equal((await watch(src, {method:"HEAD"})).status, 200);
  });

  test("revoking stops playback immediately, even with a still-valid media URL", async () => {
    assert.equal(storageObjectExists(srv.persist, `videos/${video.id}.mp4`), true);
    const r = await A.del(`/api/videos/${video.id}`);
    assert.equal(r.status, 200);
    const j = await r.json();
    assert.equal(j.status, "revoked");
    assert.equal(j.title, "");
    assert.ok(j.deletedAt);
    assert.equal((await fetch(src, { headers: { Range: "bytes=0-9" } })).status, 410);
    const page = await fetch(video.url);
    assert.equal(page.status, 410);
    assert.match(await page.text(), /no longer available/);
    assert.equal((await fetch(`${srv.origin}/api/play${new URL(video.url).pathname.slice(2)}`)).status, 410);
    assert.equal(storageObjectExists(srv.persist, `videos/${video.id}.mp4`), false, "stored bytes deleted");
    // Revoking again is harmless; re-sharing the same clientRef needs a new link.
    assert.equal((await A.del(`/api/videos/${video.id}`)).status, 200);
    assert.equal((await A.post("/api/videos", { clientRef: video.clientRef, title: TITLE, sizeBytes: big.length, contentType: "video/mp4" })).status, 409);
  });
});

describe("share server (expiry and cleanup)", () => {
  let srv, api;
  const LINK_TTL_S = 14, PLAY_TTL_S = 5;
  before(async () => {
    srv = await startServer({ registrationCode: null, vars: {
      REGISTRATION_MODE: "open", LINK_TTL_DAYS: String(LINK_TTL_S / 86400), PLAYBACK_URL_TTL_SECONDS: String(PLAY_TTL_S),
      ABANDONED_UPLOAD_HOURS: String(2 / 3600), TOMBSTONE_RETENTION_DAYS: String(3 / 86400),
    } });
    api = await register(srv.origin);
  });
  after(async () => { await srv?.stop(); });

  test("short-lived media URLs expire; the page hands out fresh ones; links expire and are cleaned up", async () => {
    const mp4 = smallMP4();
    const v = await (await api.post("/api/videos", { clientRef: "eeeeeeee-0000-0000-0000-000000000001", title: "exp", ttlSeconds: LINK_TTL_S, sizeBytes: mp4.length, contentType: "video/mp4" })).json();
    assert.equal(v.partCount, 1);
    assert.equal((await uploadAll(api, v, mp4)).status, 200);
    const stale = await api.post("/api/videos", { clientRef: "eeeeeeee-0000-0000-0000-000000000002", title: "never finished", ttlSeconds: LINK_TTL_S, sizeBytes: 9e6, contentType: "video/mp4" });
    const staleV = await stale.json();

    const watch = await viewer(v.url);
    const page = await watch(v.url);
    assert.equal(page.status, 200);
    const oldSrc = signedSrc(await page.text());
    assert.equal((await watch(oldSrc, { headers: { Range: "bytes=0-9" } })).status, 206);

    await new Promise((r) => setTimeout(r, (PLAY_TTL_S + 1.5) * 1000));
    assert.equal((await watch(oldSrc, { headers: { Range: "bytes=0-9" } })).status, 403, "old media URL expired");
    const fresh = await (await watch(`${srv.origin}/api/play${new URL(v.url).pathname.slice(2)}`)).json();
    assert.equal((await watch(fresh.src, { headers: { Range: "bytes=0-9" } })).status, 206, "page can refresh while the link is live");

    await new Promise((r) => setTimeout(r, (LINK_TTL_S - PLAY_TTL_S) * 1000));
    assert.equal((await watch(v.url)).status, 410, "link expired (enforced at request time, before cleanup runs)");
    assert.equal((await watch(fresh.src, { headers: { Range: "bytes=0-9" } })).status, 403);
    assert.equal(storageObjectExists(srv.persist, `videos/${v.id}.mp4`), true, "bytes still there until the sweep");

    assert.equal((await fetch(`${srv.origin}/__scheduled?cron=17+*+*+*+*`)).status, 200);
    await new Promise((r) => setTimeout(r, 500));
    const list = (await (await api.get("/api/videos")).json()).videos;
    assert.equal(list.find((x) => x.id === v.id).status, "expired");
    assert.equal(list.find((x) => x.id === staleV.id).status, "abandoned");
    assert.equal(storageObjectExists(srv.persist, `videos/${v.id}.mp4`), false, "expired bytes deleted by the sweep");

    await new Promise((r) => setTimeout(r, 3500));
    await fetch(`${srv.origin}/__scheduled?cron=17+*+*+*+*`);
    await new Promise((r) => setTimeout(r, 500));
    assert.equal((await (await api.get("/api/videos")).json()).videos.length, 0, "tombstones purged after retention");
  });
});
