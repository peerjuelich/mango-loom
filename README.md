# Mango Loom

[Download the latest Mac release](https://github.com/peerjuelich/mango-loom-updates/releases/latest) · [Report a bug](https://github.com/peerjuelich/mango-loom/issues/new/choose) · [Contribute](CONTRIBUTING.md)

The source on `main` includes changes since the last signed release. Build from
source to try the latest fixes.

A free, open-source screen recorder for macOS. Record your screen with your
microphone and an optional camera bubble, preview the recording, and save it as
an MP4. No account, no server and no time limit. Recordings stay on your Mac.

Sharing is optional. If you set up a share server (you can run your own, see
[`share-server/`](share-server/)), one click uploads a copy of a recording and
copies a link that anyone can watch in a browser.

> Mango Loom is an independent project. It is not affiliated with or endorsed by
> Loom, Inc. or Atlassian.

## What it does today

- **Record**: full screen or a selected area, microphone, optional system audio,
  and an optional camera bubble that is part of the video. Pause, retake the last
  clip, then finish into one file.
- **Notes / presenter overlay**: notes on your screen that never appear in the
  recording.
- **Library**: recordings are saved to `~/Downloads` as `Mango Loom ….mov`. Select
  one to preview it in the app with scrubbing.
- **Save as MP4**: makes an H.264/AAC `.mp4` that plays anywhere. The original
  `.mov` is not changed. This is entirely local.
- **Transcribe**: on-device speech recognition (Apple Speech framework), with SRT
  and text export. Audio is not sent to a server by Mango Loom.
- **Share link** (optional, needs a share server): uploads a web copy (H.264, up to
  1080p, 30 fps) and copies the link. Anyone with the link can watch it until it
  expires or you revoke it. The **Shared Links** pane lists your links and lets
  you revoke them. See [docs/SHARING.md](docs/SHARING.md).
- **Edit later**: records the camera separately so you can move the bubble
  afterwards.

### Local vs. hosted

| | Needs network | Needs account | Where the video goes |
|---|---|---|---|
| Record, preview, Save as MP4 | No | No | Your Mac only |
| Transcribe | No* | No | Your Mac only |
| Create share link | Yes | An invite code, if the server requires one | A copy is uploaded to the share server **you configured** |

\* On-device recognition. macOS may download a speech model the first time you use
a language.

Click **Create Share Link** to upload a recording to the displayed server.
**Retry** resumes an interrupted upload on that server. **Copy Link** only
copies a live URL. Switching servers requires a new sharing action.

With the camera bubble enabled, Mango Loom temporarily records the camera
separately so the face stays in the video during full-screen transitions. It
combines the tracks when you finish. Allow extra disk space and time for this
step. The temporary camera file contains the uncropped camera view and is
removed after processing. If the camera cannot be combined, the screen
recording is still saved. Edit later projects retain both tracks.

If a save fails, Mango Loom keeps unsaved clips in hidden staging folders
under `~/Movies/Mango Loom/`. Restore access to Downloads, free up space if
needed and reopen the app to retry recovery.

**Diagnostics**: the Diagnostics pane shows the app's event log, which you can
save or copy. Builds from source have no "Send log" upload. It only appears in
builds configured with a diagnostics endpoint (`MANGO_DIAG_URL`), and only sends
when you click it.

**Updates**: the built-in updater checks the official release feed (GitHub) and
installs an update only if it is signed by the official developer. See
[docs/MAINTAINERS.md](docs/MAINTAINERS.md).

## Requirements

- macOS 15 or later (deployment target). **Verified so far: macOS 27.0 only.**
  Other versions are untested; reports are welcome.
- To build: Xcode 26 or newer with the macOS 26 SDK or later (tested with Xcode 27.2 and Swift 6.4.2).

## Build from source

```bash
git clone https://github.com/peerjuelich/mango-loom.git
cd mango-loom
./build.sh                 # → build/Mango Loom.app
open "build/Mango Loom.app"
```

`build.sh` signs with a Developer ID or Apple Development identity if your
keychain has one, and ad-hoc otherwise. Ad-hoc builds work, but macOS may ask for
permissions again after each rebuild. To pick an identity, set
`MANGO_SIGN_IDENTITY` (use `-` for ad-hoc) in a `local.env` file (gitignored).

### Permissions

On first use macOS asks for **Screen Recording**, **Microphone** and **Camera**.
Screen Recording is enabled in System Settings ▸ Privacy & Security ▸ Screen
Recording, and you have to quit and reopen the app afterwards. If a permission is
off, the Record pane says so and has a button that opens the right settings page.
Without microphone access, recordings are made without your voice and the app
warns you.

## Tests

```bash
swift test                     # app: MP4 export, transcription, sharing client
cd share-server && npm ci
npm test                       # share server end-to-end (local, no Cloudflare account)
npm run test:swift             # the app's sharing client against the local server
npm run test:browser           # headless Chrome watches, seeks, then the link is revoked
```

The app tests generate their own short test recordings (using macOS `say`). The
server tests need Node.js 22.12+ and `ffmpeg`. The browser test needs Google Chrome.

## Project layout

```
Sources/MangoLoom/          the app (AppKit + SwiftUI, ScreenCaptureKit, AVFoundation)
  Export/                   MP4 export (compatible + web profiles)
  Sharing/                  optional share-link client
Tests/MangoLoomTests/       XCTest
share-server/               optional self-hosted share server (Cloudflare Workers + R2 + D1)
docs/                       sharing, maintainers
packaging/                  icon and DMG background generators, entitlements
```

## Contributing / license

See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md). Licensed
under the [MIT License](LICENSE). Third-party notices are in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
