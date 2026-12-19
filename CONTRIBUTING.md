# Contributing to Airband

Issues and pull requests are welcome on [Tangled](https://tangled.org/kaeden.codes/airband) or [GitHub](https://github.com/kaedendev/airband). Tangled is the primary repository and mirrors branches and tags to GitHub; GitHub PRs are merged upstream on Tangled with original author attribution preserved and mirrored back.

## Building from source

Requires Xcode 27.2 on Apple silicon.

```sh
swift test
./scripts/build-app.sh
./scripts/make-dmg.sh
```

- `swift test` runs the unit, transition, HID, updater, and localization test suites. Run it before opening a PR.
- `./scripts/build-app.sh` builds `dist/Airband.app`. It signs with the Developer ID certificate if present in your keychain and falls back to ad-hoc signing otherwise; pass `SIGN_IDENTITY=-` to force ad-hoc signing.
- `./scripts/make-dmg.sh` packages `dist/Airband.app` into `dist/Airband.dmg`.

## Adding or updating translations

Airband follows the macOS language setting and ships with English (`en`), German (`de`), Turkish (`tr`), and Simplified Chinese (`zh-Hans`).

To test a specific language locally without changing your system language, open **System Settings > General > Language & Region > Applications**, add Airband, pick the language, and relaunch it.

To add a new locale:

1. Copy `Sources/Airband/Resources/en.lproj` to `Sources/Airband/Resources/<locale>.lproj`.
2. Translate every value in `Localizable.strings` and `InfoPlist.strings`, keeping format placeholders (`%@`, `%d`, `%u`) intact.
3. Add `<locale>` to `CFBundleLocalizations` in `Resources/Info.plist`.
4. Run `plutil -lint Sources/Airband/Resources/*.lproj/*.strings` and `swift test` to verify key parity and format specifiers.

Please only open a translation pull request for a language you speak natively, and review every string in context in the app before submitting.

## Cutting a release (maintainers)

Releases are built, signed, notarized, and published locally from a Mac with the signing Keychain configured:

```sh
./scripts/release.sh <version>
```

`release.sh` runs `swift test`, builds and signs `dist/Airband.app` and `dist/Airband.dmg`, submits for Apple notarization, pushes the tag and DMG artifact to Tangled, updates the EdDSA-signed Sparkle `appcast.xml` on Tangled's `releases` branch, and bumps the cask in [kaeden.codes/homebrew-tap](https://tangled.org/kaeden.codes/homebrew-tap).
