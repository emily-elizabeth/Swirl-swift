#!/bin/sh
# Builds Swirl in release mode and wraps it in Swirl.app, next to this package.
# Usage: Scripts/make-app.sh   (run from the Client folder)
#
# To sign and notarize it for other Macs:
#   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#   NOTARY_PROFILE=swirl-notary Scripts/make-app.sh
set -e

cd "$(dirname "$0")/.."
swift build -c release --product Swirl

APP="Swirl.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/Swirl" "$APP/Contents/MacOS/Swirl"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Swirl</string>
    <key>CFBundleDisplayName</key>
    <string>Swirl</string>
    <key>CFBundleIdentifier</key>
    <string>nf.free.emily-elizabeth.swirl</string>
    <key>CFBundleExecutable</key>
    <string>Swirl</string>
    <key>CFBundleIconFile</key>
    <string>Swirl</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.social-networking</string>
</dict>
</plist>
PLIST

# The app icon, from the PNGs in swirl_icon/ at the top of the repository.
# Each size is also used as the @2x of the size half as big.
ICONS="../swirl_icon"
if [ -d "$ICONS" ] && command -v iconutil >/dev/null 2>&1; then
    WORK=$(mktemp -d)
    mkdir "$WORK/Swirl.iconset"
    for spec in 16:16x16 32:16x16@2x 32:32x32 64:32x32@2x 128:128x128 \
                256:128x128@2x 256:256x256 512:256x256@2x 512:512x512; do
        cp "$ICONS/spiral-galaxy-${spec%%:*}.png" "$WORK/Swirl.iconset/icon_${spec#*:}.png"
    done
    iconutil -c icns "$WORK/Swirl.iconset" -o "$APP/Contents/Resources/Swirl.icns"
    rm -rf "$WORK"
else
    echo "No icon: $ICONS or iconutil is missing" >&2
fi

# Signing. With SIGN_IDENTITY set to a Developer ID Application certificate
# in your keychain, the app is signed for handing out: with the hardened
# runtime and a secure timestamp, which notarization requires. Without it, an
# ad-hoc signature, which is enough to run it on this Mac. CODESIGN_IDENTITY
# works as well.
SIGN_IDENTITY="${SIGN_IDENTITY:-$CODESIGN_IDENTITY}"
if [ -n "$SIGN_IDENTITY" ]; then
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP"
    codesign --verify --strict --verbose=2 "$APP"
else
    codesign --force --sign - "$APP" >/dev/null 2>&1 || true
fi

# Notarization, with NOTARY_PROFILE set to the name of credentials saved once
# with `xcrun notarytool store-credentials`. Submits the app, waits for Apple,
# staples the ticket to it, and leaves Swirl.zip with the stapled app inside.
if [ -n "$NOTARY_PROFILE" ]; then
    if [ -z "$SIGN_IDENTITY" ]; then
        echo "Notarizing needs SIGN_IDENTITY as well" >&2
        exit 1
    fi
    ZIP="Swirl.zip"
    rm -f "$ZIP"
    ditto -c -k --keepParent "$APP" "$ZIP"
    # notarytool can finish without an error when Apple rejects the app, so
    # the status is checked here.
    RESULT=$(xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1) || true
    echo "$RESULT"
    if ! echo "$RESULT" | grep -q "status: Accepted"; then
        echo "Not notarized. For Apple's reasons: xcrun notarytool log <id> --keychain-profile \"$NOTARY_PROFILE\"" >&2
        exit 1
    fi
    xcrun stapler staple "$APP"
    rm -f "$ZIP"
    ditto -c -k --keepParent "$APP" "$ZIP"
    echo "Notarized $(pwd)/$ZIP"
fi

echo "Built $(pwd)/$APP"
