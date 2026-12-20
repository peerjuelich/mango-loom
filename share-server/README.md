# Mango Loom share server

Optional, self-hosted backend for Mango Loom share links. It runs on Cloudflare
Workers and stores video files in a **private R2 bucket** and link records in
**D1**. Behavior and data retention are described in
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
after a dropped part; MP4-only uploads; anonymous playback with byte ranges;
signed media URL expiry; revocation (immediate, also for already-issued media
URLs); expiry and cleanup by the cron job; other installs cannot see or revoke
your links.

## API (used by the app)

| | |
|---|---|
| `GET /api/config` | Public limits and wording |
| `POST /api/register` `{code?}` | Returns an install token (stored only as SHA-256) |
| `POST /api/videos` | Create, or resume, an upload. Idempotent on `clientRef` |
| `PUT /api/videos/:id/parts/:n` | Upload one part (exact size) |
| `POST /api/videos/:id/complete` | Finish. The server checks it is an MP4 |
| `GET /api/videos`, `GET /api/videos/:id` | Your links |
| `DELETE /api/videos/:id` | Revoke: deletes the file now |
| `GET /v/:slug` | Player page (no account) |
| `GET /m/:slug?e=&s=` | Signed, short-lived media URL (range requests) |

## Deploying your own (not done by this repo)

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
