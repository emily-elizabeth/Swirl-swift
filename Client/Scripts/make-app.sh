#!/bin/sh
# Builds Swirl in release mode and wraps it in Swirl.app, next to this package.
# Usage: Scripts/make-app.sh   (run from the Client folder)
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

# Ad-hoc signature so Gatekeeper lets it run locally on Apple silicon.
codesign --force --sign - "$APP" >/dev/null 2>&1 || true

echo "Built $(pwd)/$APP"
