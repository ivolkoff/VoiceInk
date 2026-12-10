# Local GitHub Releases

Every push to `main` in `ivolkoff/VoiceInk` runs **Fork Release** on the owner's Apple silicon Mac.
The workflow can also be started manually from GitHub Actions on `main`.
Download the latest build from <https://github.com/ivolkoff/VoiceInk/releases/latest>.

Each release includes `VoiceInk-<version>-fork.<run>-arm64.dmg` and `SHA256SUMS`.
The release tag is `fork-v<version>-<run>` and points to the exact workflow commit.
The app version comes from the Xcode project; the GitHub run number becomes the build number.
Published releases keep their verified assets when a workflow is rerun. Incomplete draft releases
can be retried and stay draft until both assets upload. Retrying an older failed run does not
replace a newer release at the latest-download link.

## Build machine

- Dedicated repository-scoped runner named `VoiceInk-Mac`, label `voiceink-mac`.
- Runner directory: `~/actions-runner-voiceink`; managed by its `svc.sh` login service.
- Xcode, command line tools, Homebrew `gh`, and a `VoiceInk Local` signing identity in the login keychain.
- Whisper framework at `~/VoiceInk-Dependencies/whisper.cpp/build-apple/whisper.xcframework`;
  the existing `make setup` prepares it if missing.
- Derived data and Swift packages persist in `~/Library/Caches/VoiceInk-Release/DerivedData`.
- The Mac must be on, awake, logged in, and connected to the internet; otherwise jobs wait.

The runner is only used for pushes/manual runs on this repository's `main`, never pull requests.
The checkout is separate from the working source tree. No app is installed or launched by the workflow.
To check the service: `cd ~/actions-runner-voiceink && ./svc.sh status`.
To stop/start it: `./svc.sh stop` / `./svc.sh start` in that directory.

The launch agent uses `SessionCreate=false`, matching the working t3code runner, so signing can
access the login session's keychain. New runner releases may install a template with
`SessionCreate=true`, which can make signing fail only in the service ([runner issue #3407](https://github.com/actions/runner/issues/3407)).
After reinstalling the service, stop it, set this flag, and start it again:

```sh
cd ~/actions-runner-voiceink
./svc.sh stop
/usr/libexec/PlistBuddy -c 'Set :SessionCreate false' ~/Library/LaunchAgents/actions.runner.ivolkoff-VoiceInk.VoiceInk-Mac.plist
./svc.sh start
```

## Signing and installation

This is the existing `LOCAL_BUILD` configuration, compiled in Release mode for arm64.
`scripts/resign-local.sh` signs it with the same stable `VoiceInk Local` identity used by local builds.
No Apple Developer ID, notarization, certificate upload, or repository signing secret is required.
macOS can ask for first-launch approval in System Settings → Privacy & Security.
Download, open the DMG, and copy the app to Applications; models are downloaded separately.

Verify the downloaded DMG with `shasum -a 256 -c SHA256SUMS` from the directory containing both files.
For a local packaging run without publishing or installing:

```sh
bash scripts/build-release.sh /tmp/voiceink-release
```

## Origin

Adapted from `ivolkoff/t3code`'s `.github/workflows/fork-release.yml`
(blob `0b207fb1a07a420a21d40db2f366ddcd487d4ff9`, inspected 2026-12-10).
Kept the local macOS runner and GitHub Releases approach. Added push-to-main triggering;
replaced Electron packaging with Xcode plus the existing VoiceInk signing script.
Windows builds, npm, upstream releases and auto-updates are not part of this workflow.
