# Sound Mixer

A small macOS menu bar mixer, similar to EarTrumpet on Windows. It sets the volume of each app separately.

- Lives in the menu bar, with no Dock icon.
- Shows the live sound level of each app inside that app's volume slider.
- Volume goes from 0 to 100, where 100 is the volume the output device is set to.
- Click an app's icon to mute it completely. Click again to unmute.
- Send any app to a different output device with the speaker menu in its row.
- Volume, mute and output choices are saved per app and restored after restarts and updates.
- When you open it from the menu bar, it checks GitHub Releases and offers to update itself.

Requires **macOS 14.4 or later** on Apple Silicon.

## Install

1. Download `SoundMixer-<version>-macos-arm64.dmg` from [Releases](https://github.com/big-gvintik/sound-mixer/releases).
2. Drag **Sound Mixer** into Applications.
3. The app is not notarized, so macOS blocks the first launch. Either right-click the app, choose **Open**, then **Open** again, or run:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/Sound Mixer.app"
   ```
4. The first time you open the mixer, macOS asks for **System Audio Recording** access. Allow it. The app needs it to read and re-route each app's sound, and nothing leaves your Mac.

## How it works

Each app's audio is captured with a Core Audio **process tap** (`CATapDescription`, macOS 14.2+):

- **Volume 100, not muted:** the tap runs only while the popover is open, to drive the level meter. The original audio path is left untouched.
- **Volume below 100, or muted:** the tap mutes the app's original output and plays the captured audio back to the current output device through a private aggregate device, scaled by the slider. The slider uses a squared curve so it feels even.

Helper processes (Chrome helpers, Safari WebContent, and so on) are grouped under the app they belong to. Quitting Sound Mixer removes every tap, so all apps return to normal volume.

## Build from source

You need the Xcode Command Line Tools (`xcode-select --install`).

```bash
scripts/build-app.sh            # -> dist/Sound Mixer.app
VERSION=0.1.0 scripts/package.sh  # -> dist/*.dmg and dist/*.zip
```

To regenerate the icon, run `swift scripts/make-icon.swift`.

## Releases

Pushing a tag like `v0.2.0` runs `.github/workflows/release.yml`. The `.zip` is signed with Ed25519 (`scripts/update-signing.swift`, private key in the `UPDATE_SIGNING_KEY` secret), and the app refuses updates whose signature does not match its embedded public key. It builds the app on an Apple Silicon runner and publishes a GitHub release with a `.dmg` (for people) and a `.zip` (used by the in-app updater).

## Contributing

Commits follow [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `ci:`, `docs:`, …). Every pull request is reviewed automatically by Claude (`.github/workflows/claude-review.yml`, which uses the `CLAUDE_OAUTH_TOKEN` secret).
