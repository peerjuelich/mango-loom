# Third-party notices

## The macOS app

The app has **no third-party code**. It uses only Apple system frameworks
(AppKit, SwiftUI, AVFoundation, AVKit, ScreenCaptureKit, Speech,
VideoToolbox/CoreMedia), which come with macOS and are not redistributed.

The app icon and the DMG background are drawn by this repository's own code
(`packaging/icongen.swift`, `packaging/bggen.swift`). The optional bundled voice models are
listed below.

## On-device speaker models

The Segmentation, FBank and Embedding models are the Core ML conversions by
[Fluid Inference](https://huggingface.co/FluidInference/speaker-diarization-coreml/tree/7eab74f3463c736418d0eb10296261ae581146c9)
of [pyannote Community-1](https://huggingface.co/pyannote/speaker-diarization-community-1)
and WeSpeaker, distributed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).
Credit to pyannote, WeSpeaker, BUT Speech@FIT and Fluid Inference. Fluid Inference
converted and modified the models for Core ML. Mango Loom redistributes those
three converted models unchanged. The original notices, citations, provenance
and license are included in Resources/SpeakerModels in the app bundle.

## The share server (`share-server/`)

The deployed Worker has **no runtime dependencies**. Development tooling is
installed with `npm install` and is not part of the deployed code:

| Package | License |
|---|---|
| wrangler | MIT OR Apache-2.0 |
| miniflare | MIT |
| workerd | Apache-2.0 |
| esbuild | MIT |

(and their transitive dependencies; see `share-server/package-lock.json`).

## Test-only tools (not distributed)

- `ffmpeg` is used by the server tests to generate synthetic test videos. It is
  installed separately by the developer and is not included.
- Google Chrome (headless) is used by the browser playback test. Not included.
- macOS `say` / `afconvert` generate the spoken test audio for the app tests.
