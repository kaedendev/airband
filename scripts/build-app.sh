#!/usr/bin/env bash
# Builds dist/Airband.app: release binary, embedded Sparkle.framework, the
# Liquid Glass icon (Assets.car + AppIcon.icns),
# and an inside-out code signature (no --deep).
#
# Airband runs in the App Sandbox with no network entitlement. Sparkle fetches
# updates through its sandboxed Downloader.xpc (the only binary with
# network.client) and installs through the unsandboxed Installer.xpc.
#
# Environment:
#   DEVELOPER_DIR   Xcode to build with (default: /Applications/Xcode.app/Contents/Developer)
#   VERSION         CFBundleShortVersionString (default: value in Resources/Info.plist)
#   BUILD_NUMBER    CFBundleVersion (default: value in Resources/Info.plist)
#   SIGN_IDENTITY   codesign identity; "-" for ad-hoc. Default: the Developer ID
#                   identity below if it's in the keychain, otherwise ad-hoc.
set -euo pipefail

cd "$(dirname "$0")/.."

APP_NAME="Airband"
DIST="dist"
APP="${DIST}/${APP_NAME}.app"
ENTITLEMENTS="Resources/Airband.entitlements"
# Sparkle's Downloader/Downloader.entitlements. The SwiftPM xcframework ships
# Downloader.xpc ad-hoc signed with no entitlements, so --preserve-metadata
# would leave it unsandboxed and without network access.
DOWNLOADER_ENTITLEMENTS="Resources/SparkleDownloader.entitlements"
DEFAULT_IDENTITY="Developer ID Application: Kaeden Murphy (28AUT7GBK3)"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export SDKROOT
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
MIN_MACOS="$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" Resources/Info.plist)"
SWIFT="$(xcrun --find swift)"
# SwiftPM's link step stamps an older SDK version into LC_BUILD_VERSION than the
# SDK it compiled against; AppKit keys Liquid Glass behavior off that stamp.
SWIFT_BUILD=("$SWIFT" build -c release --arch arm64
    -Xswiftc -sdk -Xswiftc "$SDKROOT"
    -Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_MACOS" -Xlinker "$SDK_VERSION")

if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    if security find-identity -v -p codesigning | grep -qF "$DEFAULT_IDENTITY"; then
        SIGN_IDENTITY="$DEFAULT_IDENTITY"
    else
        SIGN_IDENTITY="-"
    fi
fi

echo "==> Building ${APP_NAME} (SDK ${SDK_VERSION}: ${SDKROOT})"
"${SWIFT_BUILD[@]}"
BIN_DIR="$("${SWIFT_BUILD[@]}" --show-bin-path)"

echo "==> Checking LC_BUILD_VERSION (Liquid Glass needs sdk >= 26)"
build_version="$(otool -l "${BIN_DIR}/${APP_NAME}" | grep -A4 LC_BUILD_VERSION)"
echo "$build_version"
linked_sdk="$(awk '/ sdk /{print $2}' <<<"$build_version")"
if [[ "$linked_sdk" != "$SDK_VERSION" ]] || (( ${linked_sdk%%.*} < 26 )); then
    echo "error: binary is stamped sdk ${linked_sdk}, expected ${SDK_VERSION} (>= 26)" >&2
    exit 1
fi

echo "==> Assembling ${APP}"
rm -rf "$APP"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources" "${APP}/Contents/Frameworks"
cp "${BIN_DIR}/${APP_NAME}" "${APP}/Contents/MacOS/${APP_NAME}"
cp Resources/Info.plist "${APP}/Contents/Info.plist"
printf "APPL????" > "${APP}/Contents/PkgInfo"
ditto "${BIN_DIR}/Sparkle.framework" "${APP}/Contents/Frameworks/Sparkle.framework"

if ! otool -l "${APP}/Contents/MacOS/${APP_NAME}" | grep -q "@executable_path/../Frameworks"; then
    install_name_tool -add_rpath "@executable_path/../Frameworks" "${APP}/Contents/MacOS/${APP_NAME}"
fi

PLIST="${APP}/Contents/Info.plist"
[[ -n "${VERSION:-}" ]] && /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION}" "$PLIST"
[[ -n "${BUILD_NUMBER:-}" ]] && /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUMBER}" "$PLIST"

echo "==> Copying native language resources"
for localization in Sources/Airband/Resources/*.lproj; do
    ditto "$localization" "${APP}/Contents/Resources/$(basename "$localization")"
done

echo "==> Compiling Resources/AppIcon.icon (Liquid Glass Assets.car + AppIcon.icns fallback)"
# scripts/make-icon.swift regenerates Resources/AppIcon.icon; it's checked in, so builds don't rerun it.
ICON_TMP="$(mktemp -d)"
xcrun actool Resources/AppIcon.icon \
    --compile "${APP}/Contents/Resources" \
    --platform macosx \
    --target-device mac \
    --minimum-deployment-target "$MIN_MACOS" \
    --app-icon AppIcon \
    --output-partial-info-plist "${ICON_TMP}/partial.plist" \
    --errors --warnings --output-format human-readable-text
rm -rf "$ICON_TMP"
for f in Assets.car AppIcon.icns; do
    if [[ ! -s "${APP}/Contents/Resources/${f}" ]]; then
        echo "error: actool didn't produce ${f}" >&2
        exit 1
    fi
done
if ! xcrun assetutil --info "${APP}/Contents/Resources/Assets.car" | grep -q '"AssetType" : "IconImageStack"'; then
    echo "error: Assets.car has no AppIcon icon stack" >&2
    exit 1
fi
if [[ "$(/usr/libexec/PlistBuddy -c "Print :CFBundleIconName" "$PLIST")" != "AppIcon" ]]; then
    echo "error: Info.plist CFBundleIconName must be AppIcon" >&2
    exit 1
fi

echo "==> Signing inside-out with: ${SIGN_IDENTITY}"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    sign=(codesign --force --sign - --timestamp=none)
else
    sign=(codesign --force --sign "$SIGN_IDENTITY" --options runtime --timestamp)
fi

SPARKLE="${APP}/Contents/Frameworks/Sparkle.framework"
"${sign[@]}" "${SPARKLE}/Versions/B/XPCServices/Installer.xpc"
"${sign[@]}" --entitlements "$DOWNLOADER_ENTITLEMENTS" "${SPARKLE}/Versions/B/XPCServices/Downloader.xpc"
"${sign[@]}" "${SPARKLE}/Versions/B/Autoupdate"
"${sign[@]}" "${SPARKLE}/Versions/B/Updater.app"
"${sign[@]}" "$SPARKLE"
"${sign[@]}" --entitlements "$ENTITLEMENTS" "$APP"

codesign --verify --deep --strict --verbose=2 "$APP"

echo "==> Checking sandbox entitlements"
ENT_TMP="$(mktemp)"
trap 'rm -f "$ENT_TMP"' EXIT
entitlement() { # <path> <key>: prints the value, or nothing if absent
    codesign -d --entitlements - --xml "$1" >"$ENT_TMP" 2>/dev/null || true
    [[ -s "$ENT_TMP" ]] || return 0
    /usr/libexec/PlistBuddy -c "Print :$2" "$ENT_TMP" 2>/dev/null || true
}
XPC="${SPARKLE}/Versions/B/XPCServices"
if [[ "$(entitlement "$APP" com.apple.security.app-sandbox)" != "true" ]]; then
    echo "error: ${APP} must be sandboxed" >&2
    exit 1
fi
if [[ -n "$(entitlement "$APP" com.apple.security.network.client)" ]]; then
    echo "error: ${APP} must not have com.apple.security.network.client" >&2
    exit 1
fi
if [[ -n "$(entitlement "$APP" com.apple.security.device.bluetooth)" ]]; then
    echo "error: ${APP} must not have com.apple.security.device.bluetooth" >&2
    exit 1
fi
if [[ "$(entitlement "${XPC}/Downloader.xpc" com.apple.security.app-sandbox)" != "true" ]] \
    || [[ "$(entitlement "${XPC}/Downloader.xpc" com.apple.security.network.client)" != "true" ]]; then
    echo "error: Downloader.xpc must be sandboxed with network.client" >&2
    exit 1
fi
if [[ -n "$(entitlement "${XPC}/Installer.xpc" com.apple.security.app-sandbox)" ]]; then
    echo "error: Installer.xpc must not be sandboxed" >&2
    exit 1
fi
echo "==> Built ${APP}"
