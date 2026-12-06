<img src="Resources/icon-readme.png" alt="Airband" width="96" height="96" />

# Airband

**[Download from Tangled Releases](https://tangled.org/kaeden.codes/airband/tags)** · macOS 26+ (Apple silicon) · AirPods Pro 2+, AirPods 4 & AirPods Max 2

Keep your AirPods sounding great when you use the microphone.

Normally on macOS, the moment any app opens your AirPods microphone (a call, voice chat, or dictation), your music and system audio drop into muffled call mode and the mic takes a beat to wake up. Airband sits in your menu bar and keeps your audio in full-range stereo while the mic stays ready to start almost instantly.

<img src="Resources/screenshot.png" alt="Airband menu bar popover" width="320" />

## How it works

AirPods Pro 2 (and later), AirPods 4, and AirPods Max 2 support Apple's Stereo HFP mode, which carries 48 kHz wideband stereo output alongside microphone input instead of falling back to 16 kHz mono or 24 kHz low-stereo SCO. Airband talks directly to Apple's `BTAudioHALPlugin` via its CoreAudio format selector (`btfo`) to keep supported AirPods in 48 kHz High Stereo. If audio is playing at handoff it switches anyway, and only on Macs where that lands in 24 kHz does it wait for a playback pause instead. With `Instant Mic (<100ms)` enabled, Airband also attaches a silent, zero-stream CoreAudio `IOProc` to the paired AirPods input device so the Bluetooth mic transport stays warm without recording or storing any audio. Across A2DP and Stereo HFP transitions, Airband snapshots your A2DP volume, writes explicit left and right channel levels so `bluetoothd` cannot blast cached HFP volume or skew stereo balance, and automatically releases High Stereo when your Mac sleeps or sits idle.

## Install

Download `Airband.dmg` from the [latest release on Tangled](https://tangled.org/kaeden.codes/airband/tags) and drag Airband to Applications, or install via Homebrew from Tangled:

```sh
brew tap kaeden/tap https://tangled.org/kaeden.codes/homebrew-tap
brew install --cask airband
```

Release builds are Developer ID signed and notarized.

## Menu and behavior

The top row switches Airband on or off and shows the current audio state. Below it, the device row shows the active headset and sample rate, or turns into a picker when more than one Bluetooth headset is connected.

- `Instant Mic (<100ms)` holds a silent, zero-stream CoreAudio input on the AirPods so the microphone starts in under 100 ms. It needs macOS Microphone permission, never records or stores audio, and is optional.
- `Idle Pause` releases High Stereo after a period of inactivity. It defaults to 10 minutes, with `Keep Active While Playing` on so active audio playback defers the pause.
- `Options` has `Auto-enable on Connect`, `Pause on Sleep` (on by default), and `Pause on Screen Lock` (off by default, so locking your screen does not drop High Stereo unless you turn it on). It also holds `Show Rate in Menu Bar`, `Launch at Login`, opt-in update controls, and a `Diagnostics` submenu for device state and the event log.

## Localization

Airband follows your macOS language setting and currently ships with:

- English (`en`)
- Turkish (`tr`)
- Simplified Chinese (`zh-Hans`)

To pick a different language just for Airband, open **System Settings > General > Language & Region > Applications**, add Airband, and relaunch it.

To add another language, copy `Sources/Airband/Resources/en.lproj` to a new `<locale>.lproj` folder, translate `Localizable.strings` and `InfoPlist.strings`, register the locale in `CFBundleLocalizations` in `Resources/Info.plist`, and run `swift test` to verify keys and format placeholders. Please only open a translation pull request for a language you speak natively, and review every string in context before submitting.

## Known limitations

- **Play/Pause stem press:** While Stereo HFP (`tsco`) is active, AirPods firmware remaps a single stem squeeze from media play/pause to call mute/unmute (playing its built-in chime). This happens in AirPods firmware rather than macOS and cannot be disabled over CoreAudio.
- **Slightly lighter bass / sound signature:** While Stereo HFP (`tsco`) is active, AirPods firmware switches from A2DP media tuning to its bidirectional SCO DSP pipeline and macOS disables Spatial Audio (`spmd = 0`), which makes the low end sound slightly thinner than A2DP.
- **Switching while audio is playing:** on some Macs, Apple's Bluetooth audio plugin only upgrades to 48 kHz High Stereo when output audio is idle at the moment Stereo HFP engages. Airband switches once while audio plays; if that lands in 24 kHz, it switches back and waits for a brief pause from then on. A browser tab with a web player (even paused) can keep audio output running; close the tab if the menu stays on `Pause audio for 48 kHz`.
- **Bluetooth HID devices:** While a Bluetooth keyboard, mouse, trackpad, or game controller is connected, macOS blocks Stereo HFP (`shal = 0`), and some of these devices can also force the Bluetooth stack down to 16 kHz mono during SCO. Airband detects this, shows `Blocked by BT HID` with the connected device names in the menu, and switches back to High Stereo on its own once the device disconnects. Device names come from the IORegistry, so this needs no Bluetooth permission.

## Privacy, sandbox, and updates

Airband runs inside the macOS App Sandbox with only the microphone entitlement (`device.audio-input`) on the main app, with no network entitlement and no Bluetooth permission prompt.

Updates are opt-in. `Check for Updates Automatically` and `Install Updates Automatically` under `Options` are both off by default, and Airband makes zero network calls until you click `Check for Updates…` or opt into automatic checks. When you do check for updates, Sparkle 2's sandboxed `Downloader.xpc` service fetches the signed feed (`https://kaeden.codes/apps/airband/appcast.xml`, redirecting to Tangled) on demand, and `Installer.xpc` handles installation. Background update checks never show a window: when one is available, a small dot appears on the menu bar icon and `Update Available (vX.Y.Z) — Install & Restart` appears at the top of the menu. Both the updates and the feed itself are EdDSA-signed.

To benchmark AirPods and Mac battery drain across A2DP and Stereo HFP without adding Bluetooth permissions to the app, run the standalone logger alongside Airband: `swift scripts/battery-logger.swift` (logs profile, sample rate, volume, media playback, mic state, ANC/Transparency/Adaptive mode, AirPods L/R/Case %, and Mac battery % to CSV).

## Building from source

Requires Xcode 27.2.

```sh
swift test
./scripts/build-app.sh
./scripts/make-dmg.sh
```

`build-app.sh` writes `dist/Airband.app`. It signs with the Developer ID identity if that certificate is in your keychain and falls back to ad-hoc signing otherwise; set `SIGN_IDENTITY=-` to force ad-hoc signing. `make-dmg.sh` packages `dist/Airband.app` into `dist/Airband.dmg`.

## Contributing and releases

Issues and pull requests are welcome on [Tangled](https://tangled.org/kaeden.codes/airband) or [GitHub](https://github.com/kaedendev/airband). Tangled is the primary repo (mirrored to GitHub), so GitHub PRs are merged upstream on Tangled and mirrored back with author attribution preserved.

Releases are built, signed, notarized, and published locally from a Mac with `./scripts/release.sh 1.0.0`, which runs `swift test`, signs and notarizes the app and DMG with the local Keychain, pushes the tag and artifact to Tangled, updates the signed Sparkle `appcast.xml` on the `releases` branch, and bumps the cask in [kaeden.codes/homebrew-tap](https://tangled.org/kaeden.codes/homebrew-tap).

## Credits

Inspired by [Superwhisper Pods](https://github.com/superultrainc/pods), which solves the same AirPods mic and playback quality problem on Linux.

## License

MIT. See [LICENSE](LICENSE).
