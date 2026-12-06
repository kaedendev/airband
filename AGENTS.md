# Airband

macOS menu bar app (AppKit `NSStatusItem` + `NSMenu`, SwiftPM, no Xcode project) that keeps AirPods in 48 kHz Stereo HFP while the mic is in use.

## Commands

- Test: `swift test`. Run it before every commit; CI runs the same thing.
- App bundle: `./scripts/build-app.sh` writes `dist/Airband.app`. `SIGN_IDENTITY=-` forces ad-hoc signing.
- DMG: `./scripts/make-dmg.sh` (after build-app).
- Release: `./scripts/release.sh <version>` builds, tests, signs/notarizes from the local Keychain, pushes the tag and DMG artifact to Tangled (`org.tangled.repo.artifact`), and updates the signed `appcast.xml` on Tangled's `releases` branch.

## Invariants

- Bundle ID `codes.kaeden.airband`, `SUFeedURL` and `SUPublicEDKey` in `Resources/Info.plist` are permanent. Installed copies trust only that feed and key; changing either strands every user on their current version.
- `SURequireSignedFeed` is on, so `appcast.xml` must come from `generate_appcast` with the EdDSA key. `scripts/release.sh` fails if the feed isn't signed. Don't hand-edit an appcast.
- The binary must be stamped with the real SDK (`otool -l` shows `sdk 27.2`, `minos 26.0`); a lower SDK stamp drops the app into pre-Liquid-Glass compatibility mode. `build-app.sh` checks this and fails otherwise.
- Sign inside-out (Sparkle XPC services, Autoupdate, Updater.app, framework, then the app). Never `codesign --deep` to sign.
- App Sandbox: `Resources/Airband.entitlements` is strictly `app-sandbox`, `device.audio-input`, and `temporary-exception.mach-lookup.global-name` for Sparkle's `codes.kaeden.airband-spks` / `-spki`. Never add `network.client` or `device.bluetooth` to the app. Sparkle fetches through `Downloader.xpc` (`SUEnableDownloaderService`), signed with `Resources/SparkleDownloader.entitlements` (sandbox + `network.client`; the SwiftPM xcframework ships it with no entitlements, so `--preserve-metadata` isn't enough), and installs through `Installer.xpc` (`SUEnableInstallerLauncherService`), signed without entitlements so it stays unsandboxed. `build-app.sh` fails if any of this drifts.
- Updates are opt-in: `SUEnableAutomaticChecks` and `SUAutomaticallyUpdate` are false, and `QuietUserDriver` answers Sparkle's permission request with `automaticUpdateChecks: false`. `Updater.checksAutomatically` off also turns off automatic installs; `installsAutomatically` on also turns on checks.
- Anything that works only outside the sandbox is off limits: no subprocesses like `system_profiler` (its Bluetooth reporter fails in the sandbox). CoreAudio, `SMAppService`, `IOPSCopyPowerSources` and IORegistry reads all work sandboxed.
- Sparkle must never show UI. All update state goes through `QuietUserDriver` → `Updater.status` → the menu bar dot and menu rows in `StatusBarMenuController`. Don't use `SPUStandardUpdaterController` or `SPUStandardUserDriver`.
- No CoreAudio call runs on the main thread, reads included. btfo writes and InputKeeper start/stop go through `HighStereoTransitionEngine` on `hardwareQueue`; device scans and listener registration run on `discoveryQueue`. Blocking main makes the menu switch stutter.
- Order of a High Stereo transition (`HighStereoTransitionEngine`): btfo=1 may go out while output IO is running (Spotify and Electron helpers keep it running even when paused, and some Macs land in 48 kHz anyway), but if that busy attempt lands in 24 kHz Low Stereo, release once and wait for a playback pause from then on; start InputKeeper only after `avcp` reads `tsco`, and again whenever the input device shows up later (after a reconnect it appears after the output device; without a held input, every app that stops recording makes BTAudioHALPlugin rebuild eSCO and playback drops out); on release, stop InputKeeper and wait for input IO to stop before btfo=0 (otherwise it's ignored), then wait for `tacl` before any later btfo=1. Releases are never cancelled.
- UserDefaults keys are prefixed `Airband.`; dispatch queue labels are `codes.kaeden.airband.*`.

## Layout

- `Sources/Airband/Audio/`: device discovery (`BluetoothAudioHardware`), mode control (`AirbandController`), volume/balance protection (`StereoHFPVolumeController`, `SystemAudioVolume`), mic prewarm (`InputKeeper`).
- `Sources/Airband/Support/`: `EventLog.swift`, `Localization.swift` (`L10n` looks up `Bundle.main` first in the `.app` bundle, falling back to `Bundle.module` in SwiftPM/tests; `.lproj` tables live in `Sources/Airband/Resources/` and are copied into `Contents/Resources/` by `build-app.sh`), and `BluetoothDeviceInfo.swift` (`IORegistryBluetoothHIDLister` reads `IOServiceMatching("IOHIDDevice")` for Bluetooth `Transport` + Generic Desktop pointer/mouse/joystick/gamepad/keyboard/keypad or Digitizer usage page; pure filtering in `BluetoothHID.connectedDeviceNames(from:)` — works inside App Sandbox with zero Bluetooth TCC prompt and zero subprocesses).
- `scripts/battery-logger.swift`: standalone CLI tool kept outside the sandboxed app so `Airband.app` needs no Bluetooth entitlement. Polls AirPods L/R/Case % (`system_profiler SPBluetoothDataType -json`), Mac battery (`IOPSCopyPowerSourcesInfo`), and live CoreAudio state (`avcp`, sample rate, `shsp`/`shal`/`shen`, media playing, mic active, volume %, `'lstm'` listening mode) into CSV.
- Stereo HFP flags: `shsp` is capability, `shal` is 0 while a Bluetooth keyboard/mouse/controller blocks Stereo HFP, and `shen` only says whether the current HFP codec is stereo (AirPods Pro read 0 in A2DP, AirPods Max 2 read 1), so `canUseStereoHFP` ignores `shen`. AirPods Max are recognized by `kAudioDevicePropertyModelUID` product ID (`202d` = Max 2) or name, only to pick the `airpodsmax` menu symbol; support itself is never gated by model.
- `Sources/Airband/UI/StatusBarMenuController.swift`: the whole menu and the menu bar icon, including the update dot (`MenuBarIcon`).
- `Sources/Airband/Updates/Updater.swift`: Sparkle wrapper. Tests drive `QuietUserDriver`'s `handle…` methods directly, not the `SPUUserDriver` methods, because Sparkle's state and item types can't be built in tests.
- `Resources/AppIcon.icon`: layered Icon Composer icon (Aurora background + glass waveform). `swift scripts/make-icon.swift` regenerates it; `build-app.sh` compiles it with `actool` into `Assets.car` + `AppIcon.icns`. Preview with `ictool Resources/AppIcon.icon --export-image --platform macOS --rendition Default --design-generation 27 ...`.
- `Tests/AirbandTests/`: `AirbandTests.swift` covers volume/balance against `MockBluetoothAudioHardware`; `HighStereoTransitionTests.swift` drives `AirbandController` against `ScriptedHeadsetHardware`, a fake that mimics BTAudioHALPlugin's ignored-write and 24 kHz behaviors; `UpdaterTests.swift` covers update status transitions and the opt-in defaults; `BluetoothHIDTests.swift` covers `shal` blocking/recovery (with `FakeHIDLister`) and HID record filtering.

## Hosting

Primary repo and releases: Tangled (`tangled.org/kaeden.codes/airband`, knot `knot.kaeden.codes`, repo DID `did:plc:zezgnuosvfetf5p2h3nkgg4f`). Push there. `.tangled/workflows/mirror.yml` mirrors branches and tags to `github.com/kaedendev/airband` for GitHub Issues/PRs and `.github/workflows/ci.yml` (`swift test`, no secrets). Pushing straight to GitHub forks history away from Tangled; don't. Accept GitHub PRs by fetching `pull/<N>/head` locally, preserving author or `Co-authored-by:` metadata, and pushing to Tangled.

No signing or notarization secrets live on GitHub. Releases are cut locally with `./scripts/release.sh` using the maintainer's login keychain (`Developer ID Application: Kaeden Murphy (28AUT7GBK3)`, Sparkle EdDSA key under account `codes.kaeden.airband`, `notarytool` keychain profile `airband-notary`, and ATProto app password under `airband-tangled-app-password`). Signed `appcast.xml` is published on Tangled's `releases` branch, which `https://kaeden.codes/apps/airband/appcast.xml` redirects to. The Tangled mirror only needs `GITHUB_MIRROR_SSH_KEY` in Tangled pipeline secrets.
