# Maintaining Mango Loom

## Source and releases

[peerjuelich/mango-loom](https://github.com/peerjuelich/mango-loom) holds the
MIT-licensed source. Changes go through pull requests against `main`.
Run the checks in [CONTRIBUTING.md](../CONTRIBUTING.md) and test live capture
on a Mac before releasing. Include a pause, a resume and a second recording
after saving. Check microphone permissions, system audio and the camera bubble.

[peerjuelich/mango-loom-updates](https://github.com/peerjuelich/mango-loom-updates)
hosts the signed DMGs. A source push does not publish an update. The official
release script and signing settings stay on the maintainer's Mac.

## Update checks

On launch and when someone chooses **Check for Updates**, the app requests the
[latest GitHub release](https://api.github.com/repos/peerjuelich/mango-loom-updates/releases/latest).
It reads the build number from a tag such as `v1.17-b44` and looks for a DMG
asset. The legacy `latest.json` file is separate from this check.

For an official release, update the marketing version and increase the build
number in `version.env`. Build and notarize the DMG, verify the signature and
test it before publication. Publish the DMG in the updates repository and
record the corresponding source commit. The updater checks the app signature
and the official Team ID before installing an accepted update.

## Local packaging

Run `./build.sh` for a local app bundle. Set `MANGO_SIGN_IDENTITY=-` to use
ad-hoc signing. The optional `./make-dmg.sh` replaces
`~/Downloads/Mango Loom.dmg` and can submit a build to Apple if a Developer ID
identity and the MangoLoom notarytool profile are configured. Keep credentials,
local configuration, private logs and recordings out of version control.
