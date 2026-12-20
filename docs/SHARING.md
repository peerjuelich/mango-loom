# Share links

Sharing is optional. Recording, preview, Save as MP4 and transcription never need
a server. A share link exists only after you click **Create Share Link** on one
recording.

## What happens when you click "Create Share Link"

1. The app writes a **web copy** of that recording: H.264 + AAC MP4, up to 1080p
   and 30 fps, with the moov atom at the front for streaming. If the copy is
   larger than the server's limit, the app retries at 720p. If it is still too
   large, it stops and tells you before anything is uploaded. Your original file
   is not changed.
2. It uploads the copy in parts and shows progress. If the connection drops,
   **Retry** sends only the missing parts to the **same** link. The app saves the
   upload's ID before it contacts the server, so retrying, quitting or crashing
   never creates a second link.
3. When the upload is complete, the server checks that it really is an MP4. The
   app then copies the link and shows how long it will work.

The link looks like `https://<server>/v/<random id>`. **Anyone with the link can
watch.** There is no list or search page, pages are marked `noindex`, and the id
is 128 random bits. Do not post a link anywhere you would not post the video.

## Watching

The page plays the video in the browser's own player, with seeking (HTTP range
requests). Viewers do not need an account or cookies. The page fetches the video
through a **short-lived signed URL**, valid for 10 minutes by default
(`PLAYBACK_URL_TTL_SECONDS`), and gets a fresh one when it expires. The video
storage bucket itself is private.

## Revoking

Use **Revoke…** on the recording in Library or in **Shared Links**. The server:

- marks the link revoked: the page returns **410 Gone**
- deletes the uploaded file from storage
- clears the stored title

Every media request is checked against the database, so a signed media URL that
was issued earlier stops working **immediately**. Viewers do not keep access
until it expires. The automated tests check this, including in a real browser.
Your local recording is not touched.

## What is stored, and when it is deleted

| Data | Where | Deleted |
|---|---|---|
| Your recording (`.mov`) | Your Mac | Only when you delete it |
| Web copy being uploaded | `~/Library/Caches/Mango Loom/Share uploads` | Right after a successful upload |
| Upload state, link and server token | `~/Library/Application Support/Mango Loom/Sharing` (`0600`) | When you delete it |
| Uploaded video file | Share server storage (R2) | On revoke, at expiry (`LINK_TTL_DAYS`, default 30), or within `ABANDONED_UPLOAD_HOURS` (default 24) if the upload was never finished |
| Link record (id, size, dates, status) | Share server database (D1) | Kept as a "revoked/expired" tombstone, so the link shows "no longer available", then removed after `TOMBSTONE_RETENTION_DAYS` (default 30) |
| Title | Server database | Cleared on revoke or expiry |
| Install token | Server database (SHA-256 hash only) | Not deleted automatically |
| Request logs | The host's logging (Workers Logs) | Per the host's retention; slugs are redacted in logs |

Cleanup of expired and abandoned uploads runs every hour (cron `17 * * * *`).
Deletion from R2 is immediate. The hosting provider may keep its own backups or
logs; check their policy.

## Limits (enforced by the server)

All limits are server settings (`share-server/wrangler.jsonc` → `vars`). The app
reads them from `/api/config` and shows them, but the server enforces them.

| Setting | Default | Meaning |
|---|---|---|
| `MAX_UPLOAD_MB` | 250 | Largest single video |
| `LINK_TTL_DAYS` | 30 | Link and file are deleted after this |
| `MAX_VIDEOS_PER_UPLOADER` | 25 | Live links per app install |
| `MAX_STORAGE_MB_PER_UPLOADER` | 1000 | Storage per app install |
| `TOTAL_STORAGE_LIMIT_MB` | 9000 | Whole server; new uploads are refused above this |
| `REGISTRATION_MODE` | `code` | `code` = needs the invite code, `open` = anyone, `closed` = no new installs |

### Recommended free cap

The recommendation is **250 MB per video, 30-day links, 25 links / 1 GB per
install, 9 GB total, invite code required**. Measured with the app's web export
at 1080p30:

- very busy content (a fractal zoom) was about 47 MB/min, so 250 MB holds about
  5 minutes
- fast scrolling was about 10 MB/min (about 25 minutes)
- ordinary app and slide recordings were well under that

The 9 GB total is chosen to stay inside Cloudflare R2's free storage allowance
(10 GB-month at the time of writing; check current pricing). These are defaults
for a small, self-run server. Nobody should advertise "unlimited" hosting.

## Running a server

See [share-server/README.md](../share-server/README.md). Local development and all
tests run on your Mac without a Cloudflare account. A production deployment needs
your own Cloudflare account; it is not deployed by this repository.

## Threat model, briefly

- Links are capability URLs: whoever has one can watch until it is revoked or expires.
- Each install gets a random token. The server stores only its hash. An install
  can list and revoke only its own links.
- Uploads are checked for the declared size, exact part sizes, and an MP4
  signature (`ftyp`, not QuickTime). Other files are deleted and refused.
- Storage credentials never leave the server. The app never talks to storage directly.
- The app refuses plain `http://` servers except `localhost`.
