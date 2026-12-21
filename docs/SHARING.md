# Private recording links

In **Library**, select a recording and choose **Create Private Link**.
Enter a unique password of at least 12 characters, confirm it, then choose
one hour, one day (default), three days, seven days or 30 days.
Click **Upload & Copy Link**. Only the URL goes on the clipboard.
Send the password separately. If you lose it, revoke the link and create a new one.

Anyone who receives **both** the link and password can watch. This includes
people a recipient forwards both to. Viewers can save what they see.
Expiring or revoking a link blocks new requests. It cannot erase downloaded
files or buffered video. GitHub hosts code and app releases only.

## Uploading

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

The lifetime starts after the upload completes. Retry prompts again because
the app does not save the viewer password. Old servers without private-link
support are refused before the app uploads any media. A server upgraded
to v2 blocks playback of old, unprotected links. Revoke and reshare them.

## Watching

Opening a link reveals a password form. The recording title and video remain
hidden until the browser unlocks the link. The Mac and browser derive a
per-upload key using PBKDF2-HMAC-SHA256 with 600,000 iterations. The server
receives the derived proof over HTTPS and stores a keyed verifier. Protect
the proof like a password. A browser session is scoped to a single video
and lasts at most four hours or until the link expires, whichever comes first.
The server allows ten unlock attempts per recording per minute.

Every media request requires an authorized session and a signed URL. The
player refreshes the URL during long sessions. Storage has no public route.
The host can access the content. The file has no end-to-end encryption.

## Revoking

Use **Revoke…** on the recording in Library or in **Shared Links**. The server:

- marks the link revoked: the page returns **410 Gone**
- requests deletion of the uploaded copy
- clears the stored title

Every new media request checks the database, including requests using a previously issued signed URL. The automated tests check this, including in a real browser.
Your local recording is not touched.

## What is stored, and when it is deleted

| Data | Where | Deleted |
|---|---|---|
| Your recording (`.mov`) | Your Mac | Only when you delete it |
| Web copy being uploaded | `~/Library/Caches/Mango Loom/Share uploads` | Right after a successful upload |
| Upload state, link and server token | `~/Library/Application Support/Mango Loom/Sharing` (`0600`) | When you delete it |
| Uploaded video file | Private R2 bucket or KV namespace | On revoke, at expiry (`LINK_TTL_DAYS`, default 30), or within `ABANDONED_UPLOAD_HOURS` (default 24) if the upload was never finished |
| Link record (id, size, dates, status) | Private D1 or SQLite database | Kept as a "revoked/expired" tombstone, so the link shows "no longer available", then removed after `TOMBSTONE_RETENTION_DAYS` (default 30) |
| Title | Server database | Cleared on revoke or expiry |
| Install token | Server database (SHA-256 hash only) | Not deleted automatically |
| Request logs | The host's logging (Workers Logs) | Per the host's retention; slugs are redacted in logs |

Cleanup of expired and abandoned uploads runs every hour (cron `17 * * * *`).
Expiry blocks access at the selected time. Cleanup can take longer. The host
may retain backups or logs according to its policy.

## Limits (enforced by the server)

The server enforces limits. The personal KV profile caps uploads at 250 MB and total storage at 500 MB. The table shows the R2 profile in `share-server/wrangler.jsonc`. The app reads limits from `/api/config`.

| Setting | Default | Meaning |
|---|---|---|
| `MAX_UPLOAD_MB` | 250 | Largest single video |
| `LINK_TTL_DAYS` | 30 | Link and file are deleted after this |
| `MAX_VIDEOS_PER_UPLOADER` | 25 | Live links per app install |
| `MAX_STORAGE_MB_PER_UPLOADER` | 1000 | Storage per app install |
| `TOTAL_STORAGE_LIMIT_MB` | 9000 | Whole server; new uploads are refused above this |
| `REGISTRATION_MODE` | `code` | `code` = needs the invite code, `open` = anyone, `closed` = no new installs |

### R2 deployment example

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

- A forwarded URL alone does not authorize playback. Keep the password separate.
- Each install gets a random token. The server stores only its hash. An install
  can list and revoke only its own links.
- Uploads are checked for the declared size, exact part sizes, and an MP4
  signature (`ftyp`, not QuickTime). Other files are deleted and refused.
- Storage credentials never leave the server. The app never talks to storage directly.
- The app refuses plain `http://` servers except `localhost`.
