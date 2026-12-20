# Contributing

Thanks for helping. Mango Loom is a small project; issues and pull requests are
welcome.

## Ground rules

- **Local first.** Recording, preview, MP4 export and transcription must keep
  working with no network and no account. Nothing may be uploaded without an
  explicit user action, and a failed upload must never delete or change the
  user's recording.
- **No new third-party dependencies** in the app without discussing it in an issue
  first. Apple frameworks only, so far.
- **No telemetry.** Don't add analytics or automatic uploads.
- **Never auto-launch or steal focus.** The app must not activate itself; tests and
  test scripts must not launch the app.

## Setup

Use Xcode 26 or later on a Mac. For server tests, install Node.js 22.12 or
later and FFmpeg. The browser test uses Google Chrome. The tests use local
storage and synthetic clips. You do not need a Cloudflare account.


```bash
swift build && swift test
./build.sh                       # build/Mango Loom.app
cd share-server && npm ci && npm run test:all
```

Screen recording needs the macOS Screen Recording permission, so most capture
code can only be checked by hand. Please describe what you tested manually in
your pull request, and on which macOS version.

## Pull requests

- Keep changes focused. Add or update tests for export, transcription and sharing
  logic (`Tests/MangoLoomTests`, `share-server/test`).
- `swift test` and `npm test` (in `share-server/`) must pass.
- Don't commit recordings, logs, `.dev.vars`, `local.env`, certificates or any
  credentials.
- UI text: plain, short English. Error messages say what happened, that the
  user's recording is safe (if it is), and what to do next.

By contributing you agree that your contribution is licensed under the MIT License
of this project.
