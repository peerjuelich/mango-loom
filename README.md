# Mango Loom

[Download the latest Mac release](https://github.com/peerjuelich/mango-loom-updates/releases/latest) · [Report a bug](https://github.com/peerjuelich/mango-loom/issues/new/choose) · [Contribute](CONTRIBUTING.md)

The source on `main` includes changes since the last signed release. Build from
source to try the latest fixes.

A free, open-source screen recorder for macOS. Record your screen with your
microphone and an optional camera bubble, preview the recording, and save it as
an MP4. No account, no server and no time limit. Recordings stay on your Mac.

Sharing is optional. If you set up a share server (you can run your own, see
[`share-server/`](share-server/)), choose a password and expiry for each recording.
The app copies the watch link. Send the password separately.

> Mango Loom is an independent project. It is not affiliated with or endorsed by
> Loom, Inc. or Atlassian.

## Recording

Choose **Start recording** for the full screen at High quality. Use the two
menus to choose a different area or quality. Mango Loom remembers the quality.
System audio is on by default. You can change the default in **Settings**.

Drag the medium circular camera bubble where you want it. Open **•••** to
change the camera, microphone, area, system audio, size, shape or mirroring.
Changing devices or area briefly pauses capture. Press Esc to cancel an area
selection. Quality stays fixed for the take. With the camera off, the controls
stay near the top right of the main display.

**Show notes** opens a private panel under the webcam at the top center of the
main display. Your script stays on this Mac when you hide the panel or quit.
Use **Edit** to change or clear it.

### Meeting mode

Select **Meeting** and click **Record meeting** when your call starts. Click
**Stop & save** at the end. This works independently of the meeting app and
records your screen without a camera bubble. Let participants know before
recording. Use headphones to reduce echo and mute unrelated apps.

The original movie keeps two audio tracks. **You** comes from your microphone.
**Call** includes everything playing on your Mac, including other apps and
notifications. When distinct voices are detected on either track, Mango Loom numbers them. Both tracks can
contain speech at the same time.

After saving, Mango Loom transcribes each track independently. Check progress
in **Library**. A timestamped `.transcript.txt` file appears beside the movie.
Choose **Name speakers…** in Library or Transcribe to replace **You** and
**Call** for that recording. Changes apply to the saved transcript and future
text and SRT exports. If the text file has been edited outside the app, Mango
Loom saves a separate copy. MP4 and shared copies mix both sides for playback.
Use the original meeting movie to keep the speakers separate.

### Automatic transcription

Drop a file into **Transcribe** or click **Transcribe** in Library. Automatic
mode compares timed speech recognition results across languages and can
switch during a sentence. Audio stays on your Mac. It considers installed
Apple speech models, plus supported Mac preferred languages and English on
macOS 26 or later. The first run may download models. More models take
longer, and short phrases, noise and accents can lead to incorrect switches.

If a language is missing, choose it for a single **Re-transcribe** pass to
request its model on macOS 26 or later. New recordings always start in
Automatic. **Names & jargon** and **Auto-corrections** apply to meetings too.

For temporary drops from Voice Memos, Mango Loom keeps a private audio
copy for playback and retries until you reset Transcribe or quit. Saving
speaker names puts the transcript in Downloads. Use **Show in Finder** to
locate it. Dropping the same audio again restores its saved labels. Keep the
original memo if you want to transcribe it again later.

The packaged app compares detected speech with the transcript. On macOS
26 or later it retries missed passages locally. If a gap remains, look for
**[Unclear speech]** and play the line to check the audio. Very brief replies,
overlapping voices and words recognized incorrectly can still be missed.

### Listen and name speakers

Transcribe a speakerphone recording or a file with several voices. The packaged
app looks for distinct voices on each audio source and labels returning voices
within this recording. Click Play beside a line, or open **Name speakers…**
to hear short examples before assigning names. Meeting previews isolate the
selected track. On a shared microphone the preview plays the original mix.
Echo, brief interjections and overlapping voices can confuse grouping. Speaker
numbers are estimates. You can give several rows the same name and still
edit them separately later.

### Remember voices on this Mac

In **Name speakers…**, listen to a clear sample, enter a name, select
**Remember** for that row and save. Only enroll people who agree. A profile
stores the name and up to four numerical voice references in the local
Keychain. Profiles do not contain playable clips or sync via iCloud. The
original recording and any saved transcript remain separate.

New transcripts, including automatic meeting transcripts, use those names
when one profile matches clearly. Use **Add sample** on a matched row
to confirm a different recording of that person. With two or more saved
samples, at least two must agree. Similar scores for different people block
automatic naming. Brief or ambiguous voices keep their source or speaker labels. Check automatic guesses before sharing a transcript.
Changing a label by itself affects only that recording.

If a checked sample sounds different from a saved voice, Mango Loom keeps
the name on this recording and skips that sample. Other compatible samples
still save. The review lists each checked row and lets you replay it. If
several rows for a new name disagree, listen and choose one clear example.
You can keep the transcript labels without adding any voice samples.

**Settings → Voice
profiles** lets you pause matching or forget a profile. Forgetting doesn’t
rewrite existing transcripts. Re-transcribe an older file if the available
preview is too short for enrollment.

The first run of build.sh downloads about 21 MB of pinned Core ML assets,
checks SHA-256 and bundles them for offline use. Set MANGO_MODEL_CACHE to a
previously prepared cache directory for offline builds. Plain SwiftPM builds
and builds with MANGO_SKIP_VOICE_MODELS=1 retain track labels and playback
without voice grouping. See [third-party notices](THIRD_PARTY_NOTICES.md).

### Library and sharing

- **Library** previews recordings saved in `~/Downloads` as `Mango Loom ….mov`.
  Pause, retake a clip or continue recording before saving one file.
- **Save as MP4** creates a local H.264/AAC copy and preserves the original.
- **Transcribe** uses on-device Apple speech recognition with SRT and text export.
- **Create Private Link** uploads a web copy (H.264, up to 1080p, 30 fps)
  to your configured server. Anyone with both the link and password can
  watch until expiry or revocation in **Shared Links**. GitHub hosts the app
  source and releases. Recordings stay out of GitHub. See [sharing](docs/SHARING.md).

### Local vs. hosted

| | Needs network | Needs account | Where the video goes |
|---|---|---|---|
| Record, preview, Save as MP4 | No | No | Your Mac only |
| Transcribe | No* | No | Your Mac only |
| Create share link | Yes | An invite code, if the server requires one | A copy is uploaded to the share server **you configured** |

\* On-device recognition. macOS may download a speech model the first time you use
a language.

Click **Upload & Copy Link** to upload a recording to the displayed server.
**Retry** asks for a password again and resumes an interrupted upload on that server. **Copy Link** only
copies a live URL. Switching servers requires a new sharing action.

With the camera bubble enabled, Mango Loom temporarily records the camera
separately so the face stays in the video during full-screen transitions. It
combines the tracks when you finish. Allow extra disk space and time for this
step. The temporary camera file contains the uncropped camera view and is
removed after processing. If the camera cannot be combined, the screen
recording is still saved.

If a save fails, Mango Loom keeps unsaved clips in hidden staging folders
under `~/Movies/Mango Loom/`. Restore access to Downloads, free up space if
needed and reopen the app to retry recovery.

In **Settings → Report**, choose the first and last minutes of the incident.
Mango Loom saves matching log entries in Downloads. Review the report for
filenames and device names before sharing it. Nothing is uploaded.

The built-in updater checks the official GitHub release feed and installs
an update only if it is signed by the official developer.
See [docs/MAINTAINERS.md](docs/MAINTAINERS.md).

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
Screen recordings can continue without your voice if microphone access is off.
Meeting mode requires microphone access.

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
share-server/               optional Cloudflare Worker for password-protected video links
docs/                       sharing, maintainers
packaging/                  icon and DMG background generators, entitlements
```

## Contributing / license

See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md). Licensed
under the [MIT License](LICENSE). Third-party notices are in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
