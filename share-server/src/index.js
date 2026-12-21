// @ts-check
import { lockedPage, authorized, unlock } from "./private.js";
/**
 * Mango Loom share server.
 *
 * - The app uploads an MP4 in fixed-size parts (resumable; retries never
 *   create a second link because creation is idempotent on the app's
 *   `clientRef`).
 * - Viewers need the link and a separate password.
 *   The page gets a short-lived signed media URL (`/m/<slug>?e=&s=`); every
 *   media request also re-checks the database, so revoking a link stops
 *   playback immediately, and a leaked media URL dies within minutes anyway.
 * - Nothing is listed publicly. The R2 bucket is private (binding only).
 * - Limits (size, count, storage, expiry) are enforced here, server-side.
 *
 * @typedef {{
 *   VIDEOS: R2Bucket, DB: D1Database,
 *   PLAYBACK_SECRET?: string, REGISTRATION_CODE?: string, REGISTRATION_MODE?: string,
 *   MAX_UPLOAD_MB?: string, PART_SIZE_MB?: string, LINK_TTL_DAYS?: string,
 *   MAX_VIDEOS_PER_UPLOADER?: string, MAX_STORAGE_MB_PER_UPLOADER?: string,
 *   TOTAL_STORAGE_LIMIT_MB?: string, PLAYBACK_URL_TTL_SECONDS?: string,
 *   ABANDONED_UPLOAD_HOURS?: string, TOMBSTONE_RETENTION_DAYS?: string,
 * }} Env
 */

const MB = 1_000_000;
const MIN_PART = 5 * 1024 * 1024; // R2 multipart minimum (except the last part)
const MAX_PARTS = 10_000;
const ACTIVE = "('uploading','ready')";
const RESTARTABLE = new Set(["uploading", "abandoned", "rejected"]);

/** @param {Env} env */
function limits(env) {
  const num = (/** @type {string|undefined} */ v, /** @type {number} */ d) => {
    const n = Number(v);
    return Number.isFinite(n) && n > 0 ? n : d;
  };
  const partSize = Math.max(MIN_PART, Math.round(num(env.PART_SIZE_MB, 8) * MB));
  return {
    maxUploadBytes: Math.round(num(env.MAX_UPLOAD_MB, 250) * MB),
    partSize,
    linkTtlMs: Math.round(num(env.LINK_TTL_DAYS, 30) * 86_400_000),
    maxVideos: Math.floor(num(env.MAX_VIDEOS_PER_UPLOADER, 25)),
    maxStoragePerUploader: Math.round(num(env.MAX_STORAGE_MB_PER_UPLOADER, 1000) * MB),
    totalStorage: Math.round(num(env.TOTAL_STORAGE_LIMIT_MB, 9000) * MB),
    playbackTtlS: Math.max(5, Math.floor(num(env.PLAYBACK_URL_TTL_SECONDS, 600))),
    abandonMs: Math.round(num(env.ABANDONED_UPLOAD_HOURS, 24) * 3_600_000),
    tombstoneMs: Math.round(num(env.TOMBSTONE_RETENTION_DAYS, 30) * 86_400_000),
    registration: registrationMode(env),
  };
}

/** @param {Env} env */
function registrationMode(env) {
  if (env.REGISTRATION_MODE === "closed") return "closed";
  if ((env.REGISTRATION_MODE || "code") === "open") return "open";
  return env.REGISTRATION_CODE ? "code" : "closed";
}

export default {
  /** @param {Request} request @param {Env} env @param {ExecutionContext} ctx */
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const started = Date.now();
    let res;
    try {
      res = await route(request, env, url);
    } catch (err) {
      if (err instanceof HttpError) {
        res = jsonError(err.status, err.code, err.message);
      } else {
        console.error(JSON.stringify({ msg: "unhandled", path: safePath(url), error: String(err && /** @type {any} */ (err).stack || err) }));
        res = jsonError(500, "internal", "Something went wrong on the share server.");
      }
    }
    console.log(JSON.stringify({ msg: "request", method: request.method, path: safePath(url), status: res.status, ms: Date.now() - started }));
    return res;
  },

  /** @param {ScheduledController} controller @param {Env} env @param {ExecutionContext} ctx */
  async scheduled(controller, env, ctx) {
    const summary = await sweep(env, Date.now());
    console.log(JSON.stringify({ msg: "sweep", ...summary }));
  },
};

/** Never log slugs or signatures (they are the access secret). */
function safePath(/** @type {URL} */ url) {
  return url.pathname.replace(/^\/(v|m|api\/play)\/[^/]+/, "/$1/<slug>");
}

class HttpError extends Error {
  /** @param {number} status @param {string} code @param {string} message */
  constructor(status, code, message) {
    super(message);
    this.status = status;
    this.code = code;
  }
}

/** @param {Request} request @param {Env} env @param {URL} url */
async function route(request, env, url) {
  const { pathname } = url;
  const m = request.method;
  let match;

  if (pathname === "/robots.txt") return text("User-agent: *\nDisallow: /\n");
  if (pathname === "/" && (m === "GET" || m === "HEAD")) return landing();

  if (pathname === "/api/config" && m === "GET") return Response.json(publicConfig(env), { headers: noStore() });
  if (pathname === "/api/register" && m === "POST") return register(request, env);

  if ((match = pathname.match(/^\/v\/([A-Za-z0-9_-]{16,64})$/)) && (m === "GET" || m === "HEAD")) {
    return playerPage(request, env, url, match[1]);
  }
  if ((match = pathname.match(/^\/v\/([A-Za-z0-9_-]{16,64})$/)) && m === "POST") {
    const found = await videoBySlug(env, match[1]);
    if (!found.v) return mediaError(found.state === "gone" ? 410 : 404, "Recording unavailable.");
    const { proof } = await readJSON(request, 1024);
    return unlock(request, env, url, found.v, proof, msg => hmac(env, msg), secretEquals);
  }
  if ((match = pathname.match(/^\/api\/play\/([A-Za-z0-9_-]{16,64})$/)) && m === "GET") {
    return playbackInfo(request, env, url, match[1]);
  }
  if ((match = pathname.match(/^\/m\/([A-Za-z0-9_-]{16,64})$/)) && (m === "GET" || m === "HEAD")) {
    return media(request, env, url, match[1]);
  }

  if (pathname.startsWith("/api/videos")) {
    const uploader = await authenticate(request, env);
    if (pathname === "/api/videos" && m === "POST") return createVideo(request, env, url, uploader);
    if (pathname === "/api/videos" && m === "GET") return listVideos(env, url, uploader);
    if ((match = pathname.match(/^\/api\/videos\/([a-f0-9]{32})$/))) {
      if (m === "GET") return Response.json(await videoJSON(env, url, await ownVideo(env, uploader, match[1])), { headers: noStore() });
      if (m === "DELETE") return revoke(env, url, uploader, match[1]);
    }
    if ((match = pathname.match(/^\/api\/videos\/([a-f0-9]{32})\/parts\/(\d{1,5})$/)) && m === "PUT") {
      return uploadPart(request, env, uploader, match[1], Number(match[2]));
    }
    if ((match = pathname.match(/^\/api\/videos\/([a-f0-9]{32})\/complete$/)) && m === "POST") {
      return complete(env, url, uploader, match[1]);
    }
  }
  throw new HttpError(404, "not_found", "Not found.");
}

// MARK: - Registration & auth

/** @param {Env} env */
function publicConfig(env) {
  const l = limits(env);
  return {
    service: "mango-loom-share",
    apiVersion: 2,
    privateLinks: true,
    maxUploadBytes: l.maxUploadBytes,
    partSizeBytes: l.partSize,
    linkTtlDays: l.linkTtlMs / 86_400_000,
    maxVideosPerUploader: l.maxVideos,
    maxStorageBytesPerUploader: l.maxStoragePerUploader,
    registration: l.registration,
    visibility: "A link and password are required. Send them separately.",
    retention: `Videos are deleted when revoked or after ${+(l.linkTtlMs / 86_400_000).toFixed(4)} days, whichever comes first.`,
  };
}

/** @param {Request} request @param {Env} env */
async function register(request, env) {
  const mode = registrationMode(env);
  if (mode === "closed") throw new HttpError(403, "registration_closed", "This share server isn't accepting new apps.");
  const body = await readJSON(request, 4096);
  if (mode === "code") {
    const code = typeof body.code === "string" ? body.code : "";
    if (!(await secretEquals(code, env.REGISTRATION_CODE || ""))) {
      throw new HttpError(403, "bad_code", "That invite code isn't valid for this share server.");
    }
  }
  const token = randomHex(32);
  const id = randomHex(16);
  await env.DB.prepare("INSERT INTO uploaders (id, token_hash, created_at) VALUES (?, ?, ?)")
    .bind(id, await sha256Hex(token), Date.now()).run();
  return Response.json({ uploaderId: id, token }, { status: 201, headers: noStore() });
}

/** @param {Request} request @param {Env} env @returns {Promise<string>} uploader id */
async function authenticate(request, env) {
  const h = request.headers.get("Authorization") || "";
  const token = h.startsWith("Bearer ") ? h.slice(7).trim() : "";
  if (!/^[a-f0-9]{64}$/.test(token)) throw new HttpError(401, "unauthorized", "Missing or invalid upload token.");
  // The token is 256 random bits; we store and look up only its SHA-256.
  const row = await env.DB.prepare("SELECT id FROM uploaders WHERE token_hash = ?").bind(await sha256Hex(token)).first();
  if (!row) throw new HttpError(401, "unauthorized", "Missing or invalid upload token.");
  return /** @type {string} */ (row.id);
}

// MARK: - Upload

/** @param {Request} request @param {Env} env @param {URL} url @param {string} uploader */
async function createVideo(request, env, url, uploader) {
  const l = limits(env);
  const body = await readJSON(request, 8192);
  const clientRef = body.clientRef;
  if (typeof clientRef !== "string" || !/^[A-Za-z0-9-]{8,64}$/.test(clientRef)) {
    throw new HttpError(400, "bad_request", "clientRef must be 8–64 letters, digits or dashes.");
  }
  if (body.contentType !== "video/mp4") throw new HttpError(415, "unsupported_type", "Only MP4 videos (video/mp4) can be shared.");
  const size = body.sizeBytes;
  if (!Number.isSafeInteger(size) || size <= 0) throw new HttpError(400, "bad_request", "sizeBytes must be a positive integer.");
  if (size > l.maxUploadBytes) {
    throw new HttpError(413, "too_large", `This video is ${mbText(size)}; the share limit is ${mbText(l.maxUploadBytes)}. Trim it or save it as an MP4 instead.`);
  }
  if (Math.ceil(size / l.partSize) > MAX_PARTS) throw new HttpError(413, "too_large", "This video has too many parts for one upload.");
  const ttl = body.ttlSeconds;
  if (typeof body.proof !== "string" || !/^[a-f0-9]{64}$/.test(body.proof)) {
    throw new HttpError(400, "password_required", "Use the latest app to set a password before sharing.");
  }
  if (!Number.isSafeInteger(ttl) || ttl < 1 || ttl * 1000 > l.linkTtlMs) {
    throw new HttpError(400, "invalid_expiry", "Choose a shorter lifetime for this link.");
  }
  const tag = await hmac(env, "proof:" + clientRef + ":" + body.proof);
  const title = cleanTitle(body.title);
  const duration = Number.isFinite(body.durationSeconds) && body.durationSeconds >= 0 ? Math.min(body.durationSeconds, 86_400) : null;
  const now = Date.now();

  const existing = await env.DB.prepare("SELECT * FROM videos WHERE uploader_id = ? AND client_ref = ?").bind(uploader, clientRef).first();
  if (existing) {
    if (existing.status === "ready" && Number(existing.expires_at) > now) {
      if (!existing.password_tag || !(await secretEquals(tag, String(existing.password_tag))) || ttl !== existing.ttl_seconds) {
        throw new HttpError(409, "already_shared", "A link already exists with different settings. Revoke it in Shared Links first.");
      }
      return Response.json(await videoJSON(env, url, existing), { headers: noStore() });
    }
    if (!RESTARTABLE.has(String(existing.status))) {
      throw new HttpError(409, "link_gone", "This share link was revoked or has expired. Create a new link to share again.");
    }
    // `restart: true` = the app re-encoded the file, so old parts must not be mixed in.
    if (existing.status === "uploading" && now - Number(existing.created_at) < l.abandonMs && body.restart !== true
        && Number(existing.size_bytes) === size && Number(existing.part_size) === l.partSize) {
      // Resume: same file, same link. Tell the app which parts we already have.
      await env.DB.prepare("UPDATE videos SET updated_at = ?, title = ?, password_tag = ?, ttl_seconds = ?, expires_at = ? WHERE id = ? AND status = 'uploading'").bind(now, title, tag, ttl, now + ttl * 1000, existing.id).run();
      return Response.json(await videoJSON(env, url, { ...existing, title, password_tag: tag, ttl_seconds: ttl, expires_at: now + ttl * 1000 }), { headers: noStore() });
    }
    // Different size (re-exported file) or an abandoned/rejected attempt:
    // restart the upload but keep the same id and slug — still one link.
    await checkQuota(env, l, uploader, size, String(existing.id));
    await abortUpload(env, existing);
    const mpu = await env.VIDEOS.createMultipartUpload(String(existing.r2_key), { httpMetadata: { contentType: "video/mp4" } });
    await env.DB.batch([
      env.DB.prepare("DELETE FROM parts WHERE video_id = ?").bind(existing.id),
      env.DB.prepare(`UPDATE videos SET status = 'uploading', upload_id = ?, size_bytes = ?, part_size = ?, title = ?,
                      duration_seconds = ?, updated_at = ?, expires_at = ?, password_tag = ?, ttl_seconds = ?, deleted_at = NULL WHERE id = ? AND status IN ('uploading','abandoned','rejected')`)
        .bind(mpu.uploadId, size, l.partSize, title, duration, now, now + ttl * 1000, tag, ttl, existing.id),
    ]);
    const row = await env.DB.prepare("SELECT * FROM videos WHERE id = ?").bind(existing.id).first();
    return Response.json(await videoJSON(env, url, row), { headers: noStore() });
  }

  await checkQuota(env, l, uploader, size, null);
  const id = randomHex(16);
  const slug = randomSlug();
  const key = `videos/${id}.mp4`;
  const mpu = await env.VIDEOS.createMultipartUpload(key, { httpMetadata: { contentType: "video/mp4" } });
  try {
    await env.DB.prepare(`INSERT INTO videos (id, slug, uploader_id, client_ref, title, size_bytes, part_size, duration_seconds,
                          status, r2_key, upload_id, created_at, updated_at, expires_at, password_tag, ttl_seconds)
                          VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'uploading', ?, ?, ?, ?, ?, ?, ?)`)
      .bind(id, slug, uploader, clientRef, title, size, l.partSize, duration, key, mpu.uploadId, now, now, now + ttl * 1000, tag, ttl).run();
  } catch (err) {
    // Two creates raced for the same clientRef: keep the winner's row.
    await mpu.abort().catch(() => {});
    const winner = await env.DB.prepare("SELECT * FROM videos WHERE uploader_id = ? AND client_ref = ?").bind(uploader, clientRef).first();
    if (!winner) throw err;
    if (winner.password_tag !== tag || winner.ttl_seconds !== ttl) throw new HttpError(409, "conflict", "Sharing settings changed. Retry.");
    return Response.json(await videoJSON(env, url, winner), { headers: noStore() });
  }
  const row = await env.DB.prepare("SELECT * FROM videos WHERE id = ?").bind(id).first();
  return Response.json(await videoJSON(env, url, row), { status: 201, headers: noStore() });
}

/**
 * @param {Env} env @param {ReturnType<typeof limits>} l @param {string} uploader
 * @param {number} size @param {string|null} replacingId
 */
async function checkQuota(env, l, uploader, size, replacingId) {
  const now = Date.now();
  const live = `status IN ${ACTIVE} AND expires_at > ? AND id != ?`;
  const other = replacingId || "";
  const mine = await env.DB.prepare(`SELECT COUNT(*) AS n, COALESCE(SUM(size_bytes), 0) AS bytes FROM videos WHERE uploader_id = ? AND ${live}`)
    .bind(uploader, now, other).first();
  if (Number(mine?.n) >= l.maxVideos) {
    throw new HttpError(429, "too_many_links", `You already have ${l.maxVideos} active share links. Revoke one in Shared Links to share another.`);
  }
  if (Number(mine?.bytes) + size > l.maxStoragePerUploader) {
    throw new HttpError(507, "quota_exceeded", `Your share links would use more than ${mbText(l.maxStoragePerUploader)}. Revoke an older link to make room.`);
  }
  const all = await env.DB.prepare(`SELECT COALESCE(SUM(size_bytes), 0) AS bytes FROM videos WHERE ${live}`).bind(now, other).first();
  if (Number(all?.bytes) + size > l.totalStorage) {
    throw new HttpError(507, "server_full", "The share server is full right now. Your recording is still saved on your Mac — try again later or save it as an MP4.");
  }
}

/** @param {Request} request @param {Env} env @param {string} uploader @param {string} id @param {number} n */
async function uploadPart(request, env, uploader, id, n) {
  const v = await ownVideo(env, uploader, id);
  if (v.status !== "uploading" || !v.upload_id) throw new HttpError(409, "not_uploading", "This video isn't accepting uploads.");
  const size = Number(v.size_bytes), partSize = Number(v.part_size);
  const count = Math.ceil(size / partSize);
  if (n < 1 || n > count) throw new HttpError(400, "bad_part", `Part number must be 1–${count}.`);
  const expected = n < count ? partSize : size - partSize * (count - 1);
  const declared = Number(request.headers.get("Content-Length"));
  if (declared !== expected) throw new HttpError(400, "bad_part_size", `Part ${n} must be exactly ${expected} bytes (got ${declared || "unknown"}).`);
  if (!request.body) throw new HttpError(400, "bad_part_size", "Empty part.");
  const mpu = env.VIDEOS.resumeMultipartUpload(String(v.r2_key), String(v.upload_id));
  let part;
  try {
    part = await mpu.uploadPart(n, request.body);
  } catch (err) {
    console.warn(JSON.stringify({ msg: "part_failed", part: n, error: String(err) }));
    throw new HttpError(400, "part_failed", `Part ${n} didn't arrive completely. Retry it.`);
  }
  await env.DB.batch([
    env.DB.prepare(`INSERT INTO parts (video_id, part_number, etag, size_bytes) VALUES (?, ?, ?, ?)
                    ON CONFLICT (video_id, part_number) DO UPDATE SET etag = excluded.etag, size_bytes = excluded.size_bytes`)
      .bind(id, n, part.etag, expected),
    env.DB.prepare("UPDATE videos SET updated_at = ? WHERE id = ?").bind(Date.now(), id),
  ]);
  return Response.json({ partNumber: n, received: expected }, { headers: noStore() });
}

/** @param {Env} env @param {URL} url @param {string} uploader @param {string} id */
async function complete(env, url, uploader, id) {
  const l = limits(env);
  const v = await ownVideo(env, uploader, id);
  if (!v.password_tag || !v.ttl_seconds) throw new HttpError(409, "password_required", "Retry with a password.");
  if (v.status === "ready") return Response.json(await videoJSON(env, url, v), { headers: noStore() });
  if (v.status !== "uploading" || !v.upload_id) throw new HttpError(409, "not_uploading", "This video isn't being uploaded.");
  const size = Number(v.size_bytes), partSize = Number(v.part_size);
  const count = Math.ceil(size / partSize);
  const { results } = await env.DB.prepare("SELECT part_number, etag, size_bytes FROM parts WHERE video_id = ? ORDER BY part_number").bind(id).all();
  const have = new Map(results.map((r) => [Number(r.part_number), r]));
  const missing = [];
  for (let i = 1; i <= count; i++) if (!have.has(i)) missing.push(i);
  if (missing.length) {
    return Response.json({ error: "missing_parts", message: `Upload incomplete: ${missing.length} part(s) missing.`, missingParts: missing.slice(0, 1000) },
      { status: 409, headers: noStore() });
  }
  const mpu = env.VIDEOS.resumeMultipartUpload(String(v.r2_key), String(v.upload_id));
  await mpu.complete(results.map((r) => ({ partNumber: Number(r.part_number), etag: String(r.etag) })));

  // Validate what was actually stored: exact size and an MP4 (not QuickTime) header.
  const head = await env.VIDEOS.get(String(v.r2_key), { range: { offset: 0, length: 12 } });
  const bytes = head ? new Uint8Array(await head.arrayBuffer()) : new Uint8Array();
  const isFtyp = bytes.length === 12 && String.fromCharCode(...bytes.slice(4, 8)) === "ftyp";
  const brand = isFtyp ? String.fromCharCode(...bytes.slice(8, 12)) : "";
  const now = Date.now();
  if (!head || head.size !== size || !isFtyp || brand === "qt  ") {
    await env.VIDEOS.delete(String(v.r2_key));
    await env.DB.batch([
      env.DB.prepare("DELETE FROM parts WHERE video_id = ?").bind(id),
      env.DB.prepare("UPDATE videos SET status = 'rejected', upload_id = NULL, deleted_at = ?, updated_at = ? WHERE id = ?").bind(now, now, id),
    ]);
    throw new HttpError(422, "not_mp4", "The uploaded file isn't a valid MP4, so it was deleted. Your recording on your Mac is unchanged.");
  }
  await env.DB.batch([
    env.DB.prepare("DELETE FROM parts WHERE video_id = ?").bind(id),
    env.DB.prepare("UPDATE videos SET status = 'ready', upload_id = NULL, ready_at = ?, updated_at = ?, expires_at = ? WHERE id = ? AND status = 'uploading' AND password_tag = ?")
      .bind(now, now, now + Math.min(l.linkTtlMs, Number(v.ttl_seconds) * 1000), id, v.password_tag),
  ]);
  const row = await env.DB.prepare("SELECT * FROM videos WHERE id = ?").bind(id).first();
  return Response.json(await videoJSON(env, url, row), { headers: noStore() });
}

// MARK: - Management

/** @param {Env} env @param {URL} url @param {string} uploader */
async function listVideos(env, url, uploader) {
  const { results } = await env.DB.prepare("SELECT * FROM videos WHERE uploader_id = ? ORDER BY created_at DESC LIMIT 200").bind(uploader).all();
  const videos = [];
  for (const r of results) videos.push(await videoJSON(env, url, r));
  return Response.json({ videos }, { headers: noStore() });
}

/** @param {Env} env @param {URL} url @param {string} uploader @param {string} id */
async function revoke(env, url, uploader, id) {
  const v = await ownVideo(env, uploader, id);
  if (v.status === "revoked" && v.deleted_at) return Response.json(await videoJSON(env, url, v), { headers: noStore() });
  // Disable playback first. A storage outage must never keep a revoked link live.
  await env.DB.prepare("UPDATE videos SET status = 'revoked', password_tag = NULL, title = '', updated_at = ? WHERE id = ?")
    .bind(Date.now(), id).run();
  await abortUpload(env, v);
  await env.VIDEOS.delete(String(v.r2_key));
  const now = Date.now();
  await env.DB.batch([
    env.DB.prepare("DELETE FROM parts WHERE video_id = ?").bind(id),
    env.DB.prepare("UPDATE videos SET status = 'revoked', title = '', password_tag = NULL, upload_id = NULL, deleted_at = ?, updated_at = ? WHERE id = ?").bind(now, now, id),
  ]);
  console.log(JSON.stringify({ msg: "revoked", video: id }));
  const row = await env.DB.prepare("SELECT * FROM videos WHERE id = ?").bind(id).first();
  return Response.json(await videoJSON(env, url, row), { headers: noStore() });
}

/** @param {Env} env @param {string} uploader @param {string} id */
async function ownVideo(env, uploader, id) {
  const v = await env.DB.prepare("SELECT * FROM videos WHERE id = ? AND uploader_id = ?").bind(id, uploader).first();
  // Same answer for "doesn't exist" and "belongs to someone else".
  if (!v) throw new HttpError(404, "not_found", "No such video.");
  return v;
}

/** @param {Env} env @param {Record<string, unknown>} v */
async function abortUpload(env, v) {
  if ((v.status === "uploading" || v.status === "revoked") && v.upload_id) {
    try { await env.VIDEOS.resumeMultipartUpload(String(v.r2_key), String(v.upload_id)).abort(); } catch { /* already gone */ }
  }
}

/** @param {Env} env @param {URL} url @param {Record<string, unknown> | null} v */
async function videoJSON(env, url, v) {
  if (!v) throw new HttpError(404, "not_found", "No such video.");
  const now = Date.now();
  let status = String(v.status);
  if (status === "ready" && Number(v.expires_at) <= now) status = "expired";
  const size = Number(v.size_bytes), partSize = Number(v.part_size);
  /** @type {Record<string, unknown>} */
  const out = {
    id: v.id,
    clientRef: v.client_ref,
    passwordProtected: Boolean(v.password_tag),
    ttlSeconds: v.ttl_seconds,
    url: `${url.origin}/v/${v.slug}`,
    title: v.title,
    status,
    sizeBytes: size,
    durationSeconds: v.duration_seconds,
    partSizeBytes: partSize,
    partCount: Math.ceil(size / partSize),
    createdAt: iso(v.created_at),
    readyAt: v.ready_at ? iso(v.ready_at) : null,
    expiresAt: iso(v.expires_at),
    deletedAt: v.deleted_at ? iso(v.deleted_at) : null,
  };
  if (status === "uploading") {
    const { results } = await env.DB.prepare("SELECT part_number FROM parts WHERE video_id = ? ORDER BY part_number").bind(v.id).all();
    out.receivedParts = results.map((r) => Number(r.part_number));
  }
  return out;
}

// MARK: - Watching

/** @param {Env} env @param {string} slug */
async function videoBySlug(env, slug) {
  const v = await env.DB.prepare("SELECT id, slug, client_ref, password_tag, title, status, r2_key, size_bytes, duration_seconds, expires_at FROM videos WHERE slug = ?")
    .bind(slug).first();
  if (!v || !["ready", "revoked", "expired"].includes(String(v.status))) return { state: "missing" };
  if (!v.password_tag || v.status !== "ready" || Number(v.expires_at) <= Date.now()) return { state: "gone" };
  return { state: "ready", v };
}

/** @param {Env} env @param {URL} url @param {string} slug */
async function playerPage(request, env, url, slug) {
  const found = await videoBySlug(env, slug);
  if (found.state !== "ready" || !found.v) {
    const gone = found.state === "gone";
    return htmlPage(gone ? 410 : 404, gone ? "Video no longer available" : "Video not found",
      `<main class="msg"><h1>${gone ? "This video is no longer available" : "Video not found"}</h1>
       <p>${gone ? "The person who shared it revoked the link, or it expired." : "Check that you copied the whole link."}</p></main>`, "");
  }
  const v = found.v;
  if (!(await authorized(request, url, v, msg => hmac(env, msg), secretEquals))) {
    return lockedPage(htmlPage, randomSlug(), v.client_ref);
  }
  const l = limits(env);
  const src = await signedMediaURL(env, url, slug, l.playbackTtlS);
  const expires = new Date(Number(v.expires_at));
  const expText = expires.toLocaleString("en-US", { hour: "numeric", minute: "2-digit", year: "numeric", month: "long", day: "numeric", timeZone: "UTC" });
  const title = String(v.title || "Untitled recording");
  const nonce = randomSlug();
  const body = `<main>
  <video id="v" controls playsinline preload="metadata" src="${esc(src)}"></video>
  <h1>${esc(title)}</h1>
  <p class="meta">Password protected · Expires ${esc(expText)} (UTC)</p>
  <p class="meta small">Shared with Mango Loom, a free and open-source screen recorder.</p>
  <p id="err" class="err" hidden></p>
</main>
<script nonce="${nonce}">
(() => {
  const v = document.getElementById("v"), err = document.getElementById("err");
  const expiresAt = ${Number(v.expires_at)};
  function checkExpiry() {
    const remaining = expiresAt - Date.now();
    if (remaining > 0) { setTimeout(checkExpiry, Math.min(remaining, 60000)); return; }
    v.pause(); v.removeAttribute("src"); v.load(); v.hidden = true;
    err.textContent = "This link has expired."; err.hidden = false;
  }
  checkExpiry();
  let refreshing = false;
  // Media URLs are short-lived. If one has expired (paused tab, long video),
  // fetch a fresh one and continue from the same spot.
  v.addEventListener("error", async () => {
    if (refreshing) return;
    refreshing = true;
    const t = v.currentTime, wasPlaying = !v.paused;
    try {
      const r = await fetch("/api/play/${slug}", { cache: "no-store" });
      if (!r.ok) {
        if (r.status === 403) { location.reload(); return; }
        err.textContent = r.status === 410 ? "This video is no longer available." : "The video couldn't be loaded.";
        err.hidden = false; v.hidden = true; return;
      }
      const j = await r.json();
      v.src = j.src;
      v.addEventListener("loadedmetadata", () => { v.currentTime = t; if (wasPlaying) v.play().catch(() => {}); }, { once: true });
    } catch { err.textContent = "Network error — check your connection and reload."; err.hidden = false; }
    finally { setTimeout(() => { refreshing = false; }, 3000); }
  });
})();
</script>`;
  return htmlPage(200, title, body, nonce);
}

/** @param {Env} env @param {URL} url @param {string} slug */
async function playbackInfo(request, env, url, slug) {
  const found = await videoBySlug(env, slug);
  if (found.state === "missing") throw new HttpError(404, "not_found", "Video not found.");
  if (found.state === "gone") throw new HttpError(410, "gone", "This video is no longer available.");
  if (!found.v || !(await authorized(request, url, found.v, msg => hmac(env, msg), secretEquals))) {
    throw new HttpError(403, "locked", "Enter the recording password.");
  }
  const l = limits(env);
  return Response.json({ src: await signedMediaURL(env, url, slug, l.playbackTtlS) }, { headers: noStore() });
}

/** @param {Request} request @param {Env} env @param {URL} url @param {string} slug */
async function media(request, env, url, slug) {
  const e = Number(url.searchParams.get("e"));
  const s = url.searchParams.get("s") || "";
  const nowS = Math.floor(Date.now() / 1000);
  const l = limits(env);
  if (!Number.isSafeInteger(e) || e < nowS || e > nowS + l.playbackTtlS + 60) {
    return mediaError(403, "This playback link has expired. Reload the page.");
  }
  if (!(await secretEquals(s, await hmac(env, `${slug}.${e}`)))) return mediaError(403, "Invalid playback link.");
  // Re-check on every request: revocation and expiry take effect immediately.
  const found = await videoBySlug(env, slug);
  if (found.state === "missing") return mediaError(404, "Not found.");
  if (found.state === "gone" || !found.v) return mediaError(410, "This video is no longer available.");
  if (!(await authorized(request, url, found.v, msg => hmac(env, msg), secretEquals))) return mediaError(403, "Recording locked.");
  const key = String(found.v.r2_key);

  const baseHeaders = {
    "Content-Type": "video/mp4",
    "Accept-Ranges": "bytes",
    "Cache-Control": "private, no-store",
    "X-Robots-Tag": "noindex, nofollow, noarchive",
    "X-Content-Type-Options": "nosniff",
    "Cross-Origin-Resource-Policy": "same-origin",
    "Referrer-Policy": "no-referrer",
  };

  const size = Number(found.v.size_bytes);
  const range = parseRange(request.headers.get("Range"), size);
  if (range === "invalid") {
    return new Response(null, { status: 416, headers: { ...baseHeaders, "Content-Range": `bytes */${size}` } });
  }
  if (request.method === "HEAD") {
    const obj = await env.VIDEOS.head(key);
    if (!obj) return mediaError(410, "This video is no longer available.");
    const len = range ? range.length : obj.size;
    return new Response(null, {
      status: range ? 206 : 200,
      headers: { ...baseHeaders, "Content-Length": String(len), ETag: obj.httpEtag,
        ...(range ? { "Content-Range": `bytes ${range.offset}-${range.offset + range.length - 1}/${obj.size}` } : {}) },
    });
  }
  const obj = await env.VIDEOS.get(key, range ? { range } : {});
  if (!obj || !("body" in obj)) return mediaError(410, "This video is no longer available.");
  if (range) {
    return new Response(obj.body, {
      status: 206,
      headers: { ...baseHeaders, "Content-Length": String(range.length), ETag: obj.httpEtag,
        "Content-Range": `bytes ${range.offset}-${range.offset + range.length - 1}/${obj.size}` },
    });
  }
  return new Response(obj.body, { status: 200, headers: { ...baseHeaders, "Content-Length": String(obj.size), ETag: obj.httpEtag } });
}

/**
 * Single byte range only (what browsers send for video). Multi-range requests
 * get the whole file (allowed by RFC 9110).
 * @param {string|null} header @param {number} size
 * @returns {{offset:number,length:number} | null | "invalid"}
 */
export function parseRange(header, size) {
  if (!header) return null;
  const m = header.trim().match(/^bytes=(\d*)-(\d*)$/);
  if (!m) return null;
  const [, a, b] = m;
  if (a === "" && b === "") return "invalid";
  let start, end;
  if (a === "") {
    const suffix = Number(b);
    if (suffix === 0) return "invalid";
    start = Math.max(0, size - suffix);
    end = size - 1;
  } else {
    start = Number(a);
    end = b === "" ? size - 1 : Math.min(Number(b), size - 1);
  }
  if (!Number.isSafeInteger(start) || start >= size || end < start) return "invalid";
  return { offset: start, length: end - start + 1 };
}

/** @param {Env} env @param {URL} url @param {string} slug @param {number} ttl */
async function signedMediaURL(env, url, slug, ttl) {
  const e = Math.floor(Date.now() / 1000) + ttl;
  return `${url.origin}/m/${slug}?e=${e}&s=${await hmac(env, `${slug}.${e}`)}`;
}

// MARK: - Cleanup (cron)

/** Exported for tests via /__scheduled. @param {Env} env @param {number} now */
export async function sweep(env, now) {
  const l = limits(env);
  let expired = 0, abandoned = 0, purged = 0;

  const pending = await env.DB.prepare("SELECT * FROM videos WHERE status = 'revoked' AND deleted_at IS NULL LIMIT 25").all();
  for (const v of pending.results) {
    if (v.upload_id) await abortUpload(env, v);
    await env.VIDEOS.delete(String(v.r2_key));
    await env.DB.prepare("UPDATE videos SET deleted_at = ?, upload_id = NULL WHERE id = ?").bind(now, v.id).run();
  }
  const due = await env.DB.prepare("SELECT id, r2_key FROM videos WHERE status = 'ready' AND expires_at <= ? LIMIT 200").bind(now).all();
  for (const v of due.results) {
    await env.VIDEOS.delete(String(v.r2_key));
    await env.DB.prepare("UPDATE videos SET status = 'expired', title = '', password_tag = NULL, deleted_at = ?, updated_at = ? WHERE id = ?").bind(now, now, v.id).run();
    expired++;
  }

  const stale = await env.DB.prepare("SELECT * FROM videos WHERE status = 'uploading' AND updated_at <= ? LIMIT 200").bind(now - l.abandonMs).all();
  for (const v of stale.results) {
    await abortUpload(env, v);
    await env.VIDEOS.delete(String(v.r2_key));
    await env.DB.batch([
      env.DB.prepare("DELETE FROM parts WHERE video_id = ?").bind(v.id),
      env.DB.prepare("UPDATE videos SET status = 'abandoned', title = '', password_tag = NULL, upload_id = NULL, deleted_at = ?, updated_at = ? WHERE id = ?").bind(now, now, v.id),
    ]);
    abandoned++;
  }

  const r = await env.DB.prepare(`DELETE FROM videos WHERE status IN ('revoked','expired','abandoned','rejected')
                                  AND COALESCE(deleted_at, updated_at) <= ?`).bind(now - l.tombstoneMs).run();
  purged = r.meta.changes || 0;
  await env.DB.prepare("DELETE FROM parts WHERE video_id NOT IN (SELECT id FROM videos WHERE status = 'uploading')").run();
  return { expired, abandoned, purged };
}

// MARK: - Helpers

/** @param {Request} request @param {number} max */
async function readJSON(request, max) {
  const len = Number(request.headers.get("Content-Length") || 0);
  if (len > max) throw new HttpError(413, "too_large", "Request body too large.");
  const raw = await request.text();
  if (raw.length > max) throw new HttpError(413, "too_large", "Request body too large.");
  try {
    const v = raw ? JSON.parse(raw) : {};
    if (!v || typeof v !== "object" || Array.isArray(v)) throw new Error("not an object");
    return v;
  } catch {
    throw new HttpError(400, "bad_json", "Request body must be a JSON object.");
  }
}

function cleanTitle(/** @type {unknown} */ t) {
  const s = typeof t === "string" ? t : "";
  // eslint-disable-next-line no-control-regex
  return s.replace(/[\u0000-\u001f\u007f]/g, " ").replace(/\s+/g, " ").trim().slice(0, 200) || "Untitled recording";
}

function mbText(/** @type {number} */ b) { return b >= 1e9 ? `${(b / 1e9).toFixed(1)} GB` : `${Math.round(b / MB)} MB`; }
function iso(/** @type {unknown} */ ms) { return new Date(Number(ms)).toISOString(); }

function randomHex(/** @type {number} */ bytes) {
  const a = crypto.getRandomValues(new Uint8Array(bytes));
  return Array.from(a, (b) => b.toString(16).padStart(2, "0")).join("");
}
function randomSlug() { return b64url(crypto.getRandomValues(new Uint8Array(16))); } // 128 bits

function b64url(/** @type {Uint8Array} */ bytes) {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

async function sha256Hex(/** @type {string} */ s) {
  const d = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)));
  return Array.from(d, (b) => b.toString(16).padStart(2, "0")).join("");
}

/** Constant-time compare: hash both to a fixed size first. */
async function secretEquals(/** @type {string} */ a, /** @type {string} */ b) {
  if (!b) return false;
  const enc = new TextEncoder();
  const [ha, hb] = await Promise.all([crypto.subtle.digest("SHA-256", enc.encode(a)), crypto.subtle.digest("SHA-256", enc.encode(b))]);
  return crypto.subtle.timingSafeEqual(ha, hb);
}

/** @param {Env} env @param {string} msg */
async function hmac(env, msg) {
  if (!env.PLAYBACK_SECRET || env.PLAYBACK_SECRET.length < 32) {
    throw new HttpError(500, "misconfigured", "Share server is missing PLAYBACK_SECRET.");
  }
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(env.PLAYBACK_SECRET), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return b64url(new Uint8Array(await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(msg))));
}

function noStore() { return { "Cache-Control": "no-store" }; }

/** @param {number} status @param {string} code @param {string} message */
function jsonError(status, code, message) {
  return Response.json({ error: code, message }, { status, headers: noStore() });
}

/** @param {number} status @param {string} message */
function mediaError(status, message) {
  return new Response(message, { status, headers: { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store", "X-Robots-Tag": "noindex" } });
}

function text(/** @type {string} */ body) {
  return new Response(body, { headers: { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "public, max-age=3600" } });
}

function landing() {
  return htmlPage(200, "Mango Loom share server",
    `<main class="msg"><h1>Mango Loom share server</h1><p>You need a link and a password to watch a private recording.</p></main>`, "");
}

function esc(/** @type {string} */ s) {
  return s.replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c] || c);
}

/** @param {number} status @param {string} title @param {string} body @param {string} nonce */
function htmlPage(status, title, body, nonce) {
  const styleNonce = nonce || randomSlug();
  const html = `<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex, nofollow, noarchive">
<meta name="referrer" content="no-referrer">
<title>${esc(title)}</title>
<style nonce="${styleNonce}">
:root { color-scheme: light dark; --fg:#1d1d1f; --muted:#6e6e73; --bg:#f5f5f7; }
@media (prefers-color-scheme: dark) { :root { --fg:#f5f5f7; --muted:#a1a1a6; --bg:#111; } }
* { box-sizing: border-box; }
body { margin:0; font:16px/1.45 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; color:var(--fg); background:var(--bg); }
main { max-width: 1100px; margin: 0 auto; padding: 24px 16px 48px; }
video { width:100%; max-height: 78vh; background:#000; border-radius:10px; display:block; }
h1 { font-size: 1.35rem; margin: 18px 0 4px; overflow-wrap:anywhere; }
.meta { color: var(--muted); margin: 2px 0; }
.small { font-size: .85rem; }
.lock { text-align:left; max-width:400px; margin:auto; padding:30px; border:1px solid #8884; border-radius:20px; background:color-mix(in srgb,var(--fg) 3%,var(--bg)); }
.brand { color:#be5406; font-weight:700; }
@media (prefers-color-scheme:dark) { .brand { color:#ffab62; } }
.lock p,.lock label { font-size:0.92rem; }
.lock label { font-weight:600; }
.lock input,.lock button { display:block; width:100%; padding:12px; font:inherit; border-radius:10px; margin-top:8px; border:1px solid #8888; }
.lock button { cursor:pointer; margin-top:16px; background:#ff9b42; color:#23160a; border:0; font-weight:650; }
.err { color:#c0392b; font-weight:600; }
.msg { max-width: 560px; padding-top: 18vh; text-align:center; }
</style></head><body>
${body}
</body></html>`;
  const csp = [
    "default-src 'none'",
    "media-src 'self'",
    `script-src 'nonce-${nonce || "none"}'`,
    `style-src 'nonce-${styleNonce}'`,
    "connect-src 'self'",
    "img-src 'self' data:",
    "base-uri 'none'",
    "form-action 'none'",
    "frame-ancestors 'none'",
  ].join("; ");
  return new Response(html, {
    status,
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-store",
      "Content-Security-Policy": csp,
      "X-Robots-Tag": "noindex, nofollow, noarchive",
      "Referrer-Policy": "no-referrer",
      "X-Content-Type-Options": "nosniff",
      "X-Frame-Options": "DENY",
    },
  });
}
