<img src="Resources/icon-readme.png" alt="Airband" width="96" height="96" />

# Airband

**[Download from Tangled Releases](https://tangled.org/kaeden.codes/airband/tags)** · macOS 15+ (Apple silicon) · AirPods Pro 2+, AirPods 4 & AirPods Max 2

Keep your AirPods sounding great when you use the microphone.

Normally on macOS, the moment any app opens your AirPods microphone (a call, voice chat, or dictation), your music and system audio drop into narrow mono call mode and the mic takes over a second to wake up. Airband sits in your menu bar and keeps your AirPods in full-range 48 kHz High Stereo while keeping the mic ready to start almost instantly.

<img src="Resources/diagram-audio-range.svg" alt="Without Airband Call Audio (narrow mono) versus With Airband High Stereo (full range stereo)" width="680" />

## Install

Download `Airband.dmg` from the [latest release on Tangled](https://tangled.org/kaeden.codes/airband/tags) and drag Airband to Applications, or install with Homebrew:

```sh
brew tap kaeden/tap https://tangled.org/kaeden.codes/homebrew-tap
brew install --cask airband
```

Release builds are Developer ID signed and notarized.

## Instant Mic

On standard macOS, opening the AirPods mic switches Bluetooth profiles on demand, adding roughly 1.2 seconds of delay that clips the start of dictation and makes voice chat feel sluggish.

<img src="Resources/diagram-instant-mic.svg" alt="Mic startup latency graph: Standard macOS ~1,200 ms versus Airband Instant Mic under 100 ms" width="680" />

With **Instant Mic** enabled, Airband keeps the Bluetooth mic transport warm while High Stereo is active so dictation and calls start in under 100 ms, with zero recording and no macOS orange microphone indicator. Instant Mic is optional and requires macOS Microphone permission.

## Battery & modes

Staying permanently in High Stereo uses more idle radio power than Normal Audio, while Instant Mic adds virtually no extra drain on top of High Stereo. In a controlled idle benchmark on AirPods Pro 3 with ANC:

<img src="Resources/diagram-battery.svg" alt="Idle battery drain on AirPods Pro 3 with ANC: Normal Audio 9.7%/hr, High Stereo 14.0%/hr, High Stereo plus Instant Mic 13.6%/hr" width="680" />

Those numbers compare holding High Stereo continuously against Normal Audio. In everyday use, Airband does not keep your AirPods pinned in High Stereo all day: by default it automatically returns to Normal Audio whenever you step away or your Mac sleeps, and **Battery Saver** returns to Normal Audio after you finish using the mic. Actual runtime varies by AirPods model, ANC mode, and playback.

Pick a preset under **Mode** in the menu bar:

- **Balanced (default):** Ready at your desk (`<100 ms` mic), drops back to Normal Audio after 10 minutes away or on sleep.
- **Always Ready:** Holds High Stereo continuously while your Mac is awake, with no cold start.
- **Battery Saver:** Drops back to Normal Audio 15 minutes after mic use, keeping near-baseline battery life if you only use the mic occasionally. First mic wake after a break takes ~1 s, then `<100 ms` while active.

## In the menu bar

<img src="Resources/screenshot.png" alt="Airband menu bar popover" width="320" />

Toggle Airband on or off from the top row, check the connected headset and live sample rate (or switch headsets when more than one is connected), and pick a preset or custom **Idle Pause** timer under **Mode**. **Options** holds auto-enable, sleep/lock pause rules, **Launch at Login** (off by default), **Setup Guide…**, updates, and **Diagnostics**.

## Known limitations

- **Play/Pause stem press:** While High Stereo is active, AirPods firmware remaps a single stem squeeze from play/pause to call mute/unmute.
- **Sound signature & Spatial Audio:** While High Stereo is active, AirPods use their bidirectional audio pipeline and macOS turns off Spatial Audio, so sound tuning differs slightly from Normal Audio.
- **Switching while audio is playing:** On some Macs, macOS only upgrades to 48 kHz High Stereo when output audio is idle. Airband tries switching once while audio plays; if that lands in 24 kHz, it switches back and waits for a brief pause from then on. (A paused browser media tab can keep audio output open.)
- **Bluetooth keyboards, mice, and controllers:** macOS blocks High Stereo while a Bluetooth input accessory is connected. Airband shows which accessory is blocking in the menu and Setup Guide, and re-enables automatically once it disconnects or is plugged in.

## Privacy & updates

Airband runs inside the macOS App Sandbox with no network entitlement on the main app, no audio recording, and no Bluetooth permission prompt.

**Diagnostics → Copy Event Log** includes device names and error messages. Airband also writes a redacted copy to the local macOS unified log so you can troubleshoot after a restart. **Clear Event Log** clears Airband’s in-memory history. macOS manages how long it keeps the redacted copy.

Updates are opt-in and off by default: Airband makes zero network requests until you click **Check for Updates…** or turn on automatic checks under **Options**. All update feeds and packages are EdDSA-signed.

## More docs

- **[How it works](docs/how-it-works.md):** CoreAudio & `BTAudioHALPlugin` internals, volume/balance protection, Sparkle XPC sandbox design, and how to run `battery-logger.swift`.
- **[Contributing](CONTRIBUTING.md):** Building from source, adding translations (currently English, German, Turkish, and Simplified Chinese), and release workflow.

## Credits & license

Inspired by [Superwhisper Pods](https://github.com/superultrainc/pods), which solves the same AirPods mic and playback quality problem on Linux.

MIT. See [LICENSE](LICENSE).
