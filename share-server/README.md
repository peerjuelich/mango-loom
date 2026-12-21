# Mango Loom share server

Optional, self-hosted backend for Mango Loom share links. It runs on Cloudflare
Workers with either private R2 and D1 or a personal KV namespace and SQLite-backed Durable Object. Behavior and data retention are described in
[docs/SHARING.md](../docs/SHARING.md).

The runtime has no npm dependencies. `wrangler` is a dev dependency that runs the
Worker locally (Miniflare) and deploys it.

## Local development (no Cloudflare account needed)

```bash
npm ci             # Node.js 22.12 or later
npm run dev        # http://127.0.0.1:8787, open registration, local R2/D1 in .wrangler/
```

`npm run dev` creates `.dev.vars` with random local secrets (gitignored, never
printed) and applies the database migrations locally. In the app, set
**Settings ▸ Sharing ▸ Share server** to `http://127.0.0.1:8787`. Plain http is
allowed only for localhost.

## Tests

```bash
npm test               # end-to-end against a real local Worker (needs ffmpeg)
npm run test:swift     # the app's Swift client, with a dropped connection mid-upload
npm run test:browser   # headless Chrome, incognito: watch, play, seek; revoke stops it
npm run test:all
```

What they cover: invite codes and tokens; validation and limits (size, parts,
quotas, total storage); idempotent create/retry (one link per recording); resume
after a dropped part; MP4-only uploads; password-protected playback with byte ranges;
signed media URL expiry; revocation (immediate, also for already-issued media
URLs); expiry and cleanup by the cron job; other installs cannot see or revoke
your links.

## API (used by the app)

Version 2 requires `proof` and `ttlSeconds` with every create or retry.
The proof is the lowercase hex encoding of 32 bytes derived with PBKDF2-HMAC-SHA256
(600,000 iterations) from the NFC-normalized UTF-8 password and UTF-8 salt
`MangoLoom/v2/<clientRef>`. Treat it as a credential. Apply both SQL migrations
before upgrading an existing server. Unprotected links stop playing after upgrade.

| | |
|---|---|
| `GET /api/config` | Public limits and wording |
| `POST /api/register` `{code?}` | Returns an install token (stored only as SHA-256) |
| `POST /api/videos` | Create, or resume, an upload. Idempotent on `clientRef` |
| `PUT /api/videos/:id/parts/:n` | Upload one part (exact size) |
| `POST /api/videos/:id/complete` | Finish. The server checks it is an MP4 |
| `GET /api/videos`, `GET /api/videos/:id` | Your links |
| `DELETE /api/videos/:id` | Revoke: deletes the file now |
| `GET /v/:slug` | Password prompt or authorized player |
| `POST /v/:slug` | Check a derived proof and set an HttpOnly session cookie |
| `GET /api/play/:slug` | Refresh a signed URL with a valid session |
| `GET /m/:slug?e=&s=` | Signed media URL plus a valid session (range requests) |

## Personal deployment

The personal profile stores immutable video chunks in private Workers KV.
An isolated SQLite-backed Durable Object controls access and stores the
manifest for one library. KV propagation can briefly delay initial playback.
The access check always runs before reading any bytes. Scheduled cleanup runs hourly,
with a 32-day expiration on individual chunks as a backstop for interrupted writes.
Use a dedicated namespace and keep it off public routes.

Run `npm run test:private` for local tests and `MANGO_PRIVATE=1 npm run test:swift`
for the app integration. The default tests exercise R2 and D1.

Copy `wrangler.private.jsonc` to the ignored `wrangler.personal.local.json`
and replace the placeholder with the ID of your private namespace. Use
`npx wrangler deploy -c wrangler.personal.local.json --secrets-file /path/to/secrets.json`
with a private JSON file outside the repository. Generate independent random
hex values for `PLAYBACK_SECRET` (32 bytes) and `LIBRARY_ID` (16 bytes).
Keep the same library ID across deployments. For closed registration, generate
a random 32-byte token encoded as lowercase hex. Set `OWNER_TOKEN_HASH` to
the lowercase SHA-256 hex digest of that token string. Store the token on the
authorized Mac in its restricted ShareStore credentials file under the exact
HTTPS server origin. Enter the server URL in Settings → Sharing. Never commit
the token, secrets file or personal configuration.

## R2 and D1 deployment

Do these steps yourself, with your own Cloudflare account. R2 may require a
payment method on file even when you stay inside the free allowance.

```bash
npx wrangler login
npx wrangler r2 bucket create mango-loom-shares          # private by default; do NOT enable public access
npx wrangler d1 create mango-loom-shares                  # put the returned database_id into wrangler.jsonc
npx wrangler d1 migrations apply mango-loom-shares --remote
openssl rand -hex 32 | npx wrangler secret put PLAYBACK_SECRET
npx wrangler secret put REGISTRATION_CODE                 # the invite code you give to users
npx wrangler deploy
```

Then review `vars` in `wrangler.jsonc` (limits, TTLs, `REGISTRATION_MODE`), put
the Worker on your own domain (Workers custom domain), and enter `https://…` in
the app. Before announcing a server, decide who may register, set an abuse
contact, and read your host's acceptable-use terms. People will be able to share
arbitrary videos through it.
